//! Per-user download cache. Untrusted even after a previous verification.
//! The elevated Worker may only read it; it never creates, repairs, or
//! deletes user-controlled cache objects. Installation uses protected staging.
use super::*;
use std::{
    ffi::{c_void, OsString},
    fs::{File, OpenOptions},
    io::{Seek, SeekFrom},
    os::windows::{ffi::{OsStrExt, OsStringExt}, fs::OpenOptionsExt, io::AsRawHandle},
    path::{Component, Path, PathBuf, Prefix},
};
use winapi::um::{
    fileapi::{GetFileInformationByHandle, SetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION, FILE_DISPOSITION_INFO},
    minwinbase::FileDispositionInfo,
    winnt::{DELETE, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT,
        FILE_READ_ATTRIBUTES, FILE_SHARE_READ, FILE_SHARE_WRITE, GENERIC_READ, GENERIC_WRITE},
    winbase::FILE_FLAG_OPEN_REPARSE_POINT,
};

const DIR: &str = "MRDesk-UpdateCache";
const LOCK: &str = "download.lock";
const BACKUP_SEMANTICS: u32 = 0x02000000;

#[link(name = "shell32")]
extern "system" {
    fn SHGetFolderPathW(hwnd: *mut c_void, csidl: i32, token: *mut c_void,
        flags: u32, path: *mut u16) -> i32;
}
#[link(name = "kernel32")]
extern "system" {
    fn GetDriveTypeW(root: *const u16) -> u32;
    fn GetVolumeInformationW(root: *const u16, name: *mut u16, name_size: u32,
        serial: *mut u32, component: *mut u32, flags: *mut u32,
        fs: *mut u16, fs_size: u32) -> i32;
}

fn metadata(file: &File, directory: bool) -> ResultType<()> {
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    if unsafe { GetFileInformationByHandle(file.as_raw_handle().cast(), &mut info) } == 0
        || info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
        || (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0) != directory
        || (!directory && info.nNumberOfLinks != 1) {
        return Err(anyhow!("invalid cache object"));
    }
    Ok(())
}

fn local_profile() -> ResultType<PathBuf> {
    let mut value = [0u16; 260];
    // CSIDL_LOCAL_APPDATA | CSIDL_FLAG_DONT_VERIFY. No caller path, no
    // environment variable, no folder creation or network verification.
    if unsafe { SHGetFolderPathW(std::ptr::null_mut(), 0x001c | 0x4000,
        std::ptr::null_mut(), 0, value.as_mut_ptr()) } < 0 {
        return Err(anyhow!("local profile unavailable"));
    }
    let end = value.iter().position(|&c| c == 0).filter(|&n| n > 0)
        .ok_or_else(|| anyhow!("invalid profile path"))?;
    Ok(PathBuf::from(OsString::from_wide(&value[..end])))
}

fn pin_directory(path: &Path) -> ResultType<File> {
    let file = OpenOptions::new().read(true)
        // Attribute-only opens do not enforce delete sharing. Include
        // FILE_LIST_DIRECTORY to pin the directory until the guard drops.
        .access_mode(FILE_READ_ATTRIBUTES | 0x0001)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | BACKUP_SEMANTICS)
        .open(path)?;
    metadata(&file, true)?;
    Ok(file)
}

pub(super) struct Directory {
    path: PathBuf,
    // Each ancestor is pinned without delete sharing. Never traverse a
    // reparse point or UNC path with administrative privileges.
    _parents: Vec<File>,
}

impl Directory {
    pub(super) fn open(create: bool) -> ResultType<Self> {
        let profile = local_profile()?;
        let mut components = profile.components();
        let Some(Component::Prefix(prefix)) = components.next() else {
            return Err(anyhow!("invalid profile drive"));
        };
        if !matches!(prefix.kind(), Prefix::Disk(_))
            || !matches!(components.next(), Some(Component::RootDir)) {
            return Err(anyhow!("nonlocal profile"));
        }
        let mut path = PathBuf::from(prefix.as_os_str());
        path.push(r"\");
        let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
        let mut fs = [0u16; 32];
        if unsafe { GetDriveTypeW(wide.as_ptr()) } != 3 ||
            unsafe { GetVolumeInformationW(wide.as_ptr(), std::ptr::null_mut(), 0,
                std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut(),
                fs.as_mut_ptr(), fs.len() as u32) } == 0 ||
            fs[..5] != [78, 84, 70, 83, 0] {
            return Err(anyhow!("cache requires a fixed NTFS drive"));
        }
        let mut parents = vec![pin_directory(&path)?];
        for component in components {
            let Component::Normal(name) = component else {
                return Err(anyhow!("invalid profile component"));
            };
            // Reject stream names and ambiguous Win32 trailing characters.
            let name_str = name.to_string_lossy();
            if name_str.contains(':') || name_str.ends_with('.') || name_str.ends_with(' ') {
                return Err(anyhow!("invalid profile directory name"));
            }
            path.push(name);
            parents.push(pin_directory(&path)?);
        }
        path.push(DIR);
        if create {
            match std::fs::create_dir(&path) {
                Ok(()) => (),
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => (),
                Err(err) => return Err(err.into()),
            }
        }
        parents.push(pin_directory(&path)?);
        Ok(Self { path, _parents: parents })
    }

    pub(super) fn package_path(&self) -> PathBuf { self.path.join(MSI_NAME) }

    // Across ordinary UI processes for the same profile. Keep this handle
    // throughout verification, download, and cache publication.
    pub(super) fn lock(&self) -> ResultType<File> {
        let file = OpenOptions::new().read(true).write(true).create(true)
            .truncate(false).share_mode(0)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(self.path.join(LOCK))?;
        metadata(&file, false)?;
        Ok(file)
    }

    pub(super) fn read(&self) -> ResultType<Option<File>> {
        match OpenOptions::new().read(true).share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(self.package_path()) {
            Ok(file) => { metadata(&file, false)?; Ok(Some(file)) }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(err) => Err(err.into()),
        }
    }

    // Ordinary user only, under the per-profile lock. Delete only the
    // exact opened regular object; never follow links or recurse.
    pub(super) fn discard(&self) -> ResultType<()> {
        let file = OpenOptions::new().access_mode(DELETE | FILE_READ_ATTRIBUTES)
            .share_mode(0).custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .open(self.package_path())?;
        metadata(&file, false)?;
        delete_handle(&file)
    }

    pub(super) fn store(&self, source: &mut File, manifest: &Manifest,
        mut check: impl FnMut() -> ResultType<()>) -> ResultType<()> {
        check()?;
        source.seek(SeekFrom::Start(0))?;
        let mut target = OpenOptions::new().read(true).write(true).create_new(true)
            .access_mode(GENERIC_READ | GENERIC_WRITE | DELETE)
            .share_mode(0).custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .open(self.package_path())?;
        metadata(&target, false)?;
        let result = (|| -> ResultType<()> {
            super::file_verify::copy_verified(source, &mut target, manifest.size,
                &manifest.sha256, |_, _| check())?;
            target.sync_all()?;
            check()
        })();
        if result.is_err() { let _ = delete_handle(&target); }
        result
    }
}

fn delete_handle(file: &File) -> ResultType<()> {
    let mut disposition = FILE_DISPOSITION_INFO { DeleteFile: 1 };
    if unsafe { SetFileInformationByHandle(file.as_raw_handle().cast(), FileDispositionInfo,
        (&mut disposition as *mut FILE_DISPOSITION_INFO).cast(),
        std::mem::size_of::<FILE_DISPOSITION_INFO>() as u32) } == 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fixed_cache_lock_is_exclusive_and_hardlinks_are_rejected() {
        let path = std::env::temp_dir().join(format!("mrdesk-cache-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&path).unwrap();
        let guard = pin_directory(&path).unwrap();
        let cache = Directory { path: path.clone(), _parents: vec![guard] };
        let lock = cache.lock().unwrap();
        assert!(cache.lock().is_err());
        drop(lock);
        drop(cache.lock().unwrap());
        assert!(cache.read().unwrap().is_none());
        let source = path.join("fixture.bin");
        std::fs::write(&source, b"fixture").unwrap();
        std::fs::hard_link(&source, cache.package_path()).unwrap();
        assert!(cache.read().is_err());
        assert!(cache.discard().is_err());
        std::fs::remove_file(cache.package_path()).unwrap();
        std::fs::remove_file(source).unwrap();
        std::fs::remove_file(path.join(LOCK)).unwrap();
        drop(cache);
        std::fs::remove_dir(path).unwrap();
    }
}
