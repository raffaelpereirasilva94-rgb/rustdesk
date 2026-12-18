// Local stable candidate compilation authorized; packaging, signing and distribution remain separate.
const STABLE_UPDATE_BUILD_AUTHORIZED: bool = true;

fn stable_update_build_requested() -> bool {
    std::env::var("MRDESK_UPDATE_HOMOLOGATION").as_deref() == Ok("0")
        && std::env::var("MRDESK_UPDATE_SESSION_GATE").as_deref() == Ok("1")
        && std::env::var("MRDESK_RELEASE_PROFILE").as_deref() == Ok("technician")
}

#[cfg(windows)]
fn build_windows() {
    let file = "src/platform/windows.cc";
    let file2 = "src/platform/windows_delete_test_cert.cc";
    let mut build = cc::Build::new();
    if !cfg!(feature = "flutter") {
        build.cpp(true).std("c++17").define("RUSTDESK_SCITER", None);
        println!("cargo:rerun-if-changed=flutter/windows/runner/service_control.h");
    }
    build.file(file).file(file2).compile("windows");
    let stable_native_profile = stable_update_build_requested();
    if cfg!(feature = "flutter") {
        let auth = "src/mrdesk_update/authenticode.cc";
        let gate = "src/mrdesk_update/session_lock.cc";
        let staging = "src/mrdesk_update/staging.cc";
        let elevation = "src/mrdesk_update/elevation.cc";
        let network = "src/mrdesk_update/network_cost.cc";
        let mut updater = cc::Build::new();
        if stable_native_profile {
            updater.define("MRDESK_NATIVE_UPDATE_STABLE", None);
        }
        updater.cpp(true).file(auth).file(gate).file(staging).file(elevation).file(network).compile("mrdesk_authenticode");
        println!("cargo:rerun-if-changed=src/mrdesk_update/update_deployment.h");
        println!("cargo:rerun-if-changed={}", network);
        println!("cargo:rustc-link-lib=ole32");
        println!("cargo:rerun-if-changed={}", elevation);
        println!("cargo:rerun-if-changed={}", staging);
        println!("cargo:rerun-if-changed=src/mrdesk_update/install_state.h");
        println!("cargo:rustc-link-lib=shell32");
        println!("cargo:rustc-link-lib=advapi32");
        println!("cargo:rerun-if-changed={}", gate);
        println!("cargo:rustc-link-lib=wintrust");
        println!("cargo:rustc-link-lib=crypt32");
        println!("cargo:rerun-if-changed={}", auth);
    }
    if cfg!(feature = "mrdesk-update-worker") {
        assert_eq!(std::env::var("CARGO_CFG_TARGET_ARCH").as_deref(), Ok("x86_64"));
        let features = std::env::var("CARGO_CFG_TARGET_FEATURE").unwrap_or_default();
        assert!(features.split(',').any(|f| f == "crt-static"),
            "MRDesk worker requires a static CRT");
        let sources = ["update_worker.cc", "elevation.cc", "session_lock.cc",
            "authenticode.cc", "staging.cc", "worker_ui.cc"];
        let mut worker = cc::Build::new();
        worker.cpp(true).std("c++17").static_crt(true)
            .define("MRDESK_WORKER_RUST_BRIDGE", None).cargo_metadata(false);
        if stable_native_profile {
            worker.define("MRDESK_NATIVE_UPDATE_STABLE", None);
        }
        println!("cargo:rerun-if-changed=src/mrdesk_update/update_deployment.h");
        for source in sources {
            let path = format!("src/mrdesk_update/{source}");
            worker.file(&path);
            println!("cargo:rerun-if-changed={path}");
        }
        worker.compile("mrdesk_worker_native");
        println!("cargo:rustc-link-search=native={}", std::env::var("OUT_DIR").unwrap());
        println!("cargo:rerun-if-changed=src/mrdesk_update/install_state.h");
        println!("cargo:rerun-if-changed=src/mrdesk_update/worker_ui.h");
        println!("cargo:rustc-link-arg-bin=mrdesk-update-worker=/DEPENDENTLOADFLAG:0x800");
        println!("cargo:rustc-link-arg-bin=mrdesk-update-worker=/DYNAMICBASE");
        println!("cargo:rustc-link-arg-bin=mrdesk-update-worker=/NXCOMPAT");
    }
    println!("cargo:rustc-link-lib=WtsApi32");
    println!("cargo:rerun-if-changed={}", file);
    println!("cargo:rerun-if-changed={}", file2);
}

#[cfg(target_os = "macos")]
fn build_mac() {
    let file = "src/platform/macos.mm";
    let mut b = cc::Build::new();
    if let Ok(os_version::OsVersion::MacOS(v)) = os_version::detect() {
        let v = v.version;
        if v.contains("10.14") {
            b.flag("-DNO_InputMonitoringAuthStatus=1");
        }
    }
    b.flag("-std=c++17").file(file).compile("macos");
    println!("cargo:rerun-if-changed={}", file);
}

#[cfg(all(windows, feature = "inline"))]
fn build_manifest() {
    use std::io::Write;
    if std::env::var("PROFILE").unwrap() == "release" {
        let mut res = winres::WindowsResource::new();
        res.set_icon("res/icon.ico")
            .set_language(winapi::um::winnt::MAKELANGID(
                winapi::um::winnt::LANG_ENGLISH,
                winapi::um::winnt::SUBLANG_ENGLISH_US,
            ))
            .set_manifest_file("res/manifest.xml");
        match res.compile() {
            Err(e) => {
                write!(std::io::stderr(), "{}", e).unwrap();
                std::process::exit(1);
            }
            Ok(_) => {}
        }
    }
}

// bionic only exports getifaddrs()/freeifaddrs() from API 24, while the jniLibs
// are built against the API 21 sysroot (flutter/ndk_*.sh). webrtc-util calls
// them, so without this the android link fails on undefined symbols.
fn build_android_ifaddrs() {
    let file = "src/platform/android_ifaddrs.c";
    cc::Build::new().file(file).compile("android_ifaddrs");
    println!("cargo:rerun-if-changed={}", file);
}

fn install_android_deps() {
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap();
    if target_os != "android" {
        return;
    }
    let mut target_arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap();
    if target_arch == "x86_64" {
        target_arch = "x64".to_owned();
    } else if target_arch == "x86" {
        target_arch = "x86".to_owned();
    } else if target_arch == "aarch64" {
        target_arch = "arm64".to_owned();
    } else {
        target_arch = "arm".to_owned();
    }
    let target = format!("{}-android", target_arch);
    let vcpkg_root = std::env::var("VCPKG_ROOT").unwrap();
    let mut path: std::path::PathBuf = vcpkg_root.into();
    if let Ok(vcpkg_root) = std::env::var("VCPKG_INSTALLED_ROOT") {
        path = vcpkg_root.into();
    } else {
        path.push("installed");
    }
    path.push(target);
    println!(
        "cargo:rustc-link-search={}",
        path.join("lib").to_str().unwrap()
    );
    println!("cargo:rustc-link-lib=ndk_compat");
    println!("cargo:rustc-link-lib=c++");
    println!("cargo:rustc-link-lib=OpenSLES");
}

fn main() {
    for key in ["MRDESK_RELEASE_PROFILE", "MRDESK_ID_SERVER", "MRDESK_RELAY_SERVER", "MRDESK_SERVER_KEY", "MRDESK_UPDATE_PUBLIC_KEY", "MRDESK_UPDATE_HOMOLOGATION", "MRDESK_UPDATE_SESSION_GATE"] {
        println!("cargo:rerun-if-env-changed={}", key);
    }
    if let Ok(mode) = std::env::var("MRDESK_UPDATE_HOMOLOGATION") {
        assert!(mode == "0" || mode == "1", "Invalid MRDesk homologation flag");
    }
    if let Ok(flag) = std::env::var("MRDESK_UPDATE_SESSION_GATE") {
        assert!(flag == "0" || flag == "1", "Invalid MRDesk session gate flag");
        if flag == "1" {
            assert_eq!(std::env::var("MRDESK_RELEASE_PROFILE").as_deref(), Ok("technician"));
            let stable = stable_update_build_requested();
            assert!(std::env::var("MRDESK_UPDATE_HOMOLOGATION").as_deref() == Ok("1") || stable,
                "MRDesk Session Gate requires an explicit update channel");
            assert!(!stable || STABLE_UPDATE_BUILD_AUTHORIZED,
                "MRDesk production update build is not authorized");
        }
    }
    if let Ok(profile) = std::env::var("MRDESK_RELEASE_PROFILE") {
        assert!(matches!(profile.as_str(), "technician" | "client"), "Invalid MRDesk release profile");
        assert_eq!(std::env::var("CARGO_CFG_TARGET_OS").as_deref(), Ok("windows"));
        if profile == "technician" {
            // Public key only, pinned to the offline key ceremony. Fail closed
            // on an absent or mistyped CI value; rotation requires review.
            let expected_update_key = if stable_update_build_requested() {
                "EsymPK3Z4nzyWRfBaD+mBND2caqAN8j0YswRVp8OaRc="
            } else {
                "NcRbruV6U2gDmb+aghJ2iT28gduJ6AQWbNw2uWU3h58="
            };
            assert!(std::env::var("MRDESK_UPDATE_PUBLIC_KEY").as_deref() ==
                Ok(expected_update_key),
                "MRDesk update public key missing or does not match approved signing key");
        }
        for (key, port) in [("MRDESK_ID_SERVER", ":21116"), ("MRDESK_RELAY_SERVER", ":21117")] {
            let value = std::env::var(key).expect("MRDesk release server required");
            assert!(value.ends_with(port) && value.len() > port.len()
                && value.bytes().all(|b| b.is_ascii_alphanumeric() || b".:-".contains(&b)),
                "Invalid MRDesk release server");
        }
        let key = std::env::var("MRDESK_SERVER_KEY").expect("MRDesk public key required");
        assert!(key.len() == 44 && key.ends_with('=')
            && key[..43].bytes().all(|b| b.is_ascii_alphanumeric() || b"+/".contains(&b)),
            "Invalid MRDesk public key");
    }
    hbb_common::gen_version();
    install_android_deps();
    #[cfg(all(windows, feature = "inline"))]
    build_manifest();
    #[cfg(windows)]
    build_windows();
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap();
    if target_os == "macos" {
        #[cfg(target_os = "macos")]
        build_mac();
        println!("cargo:rustc-link-lib=framework=ApplicationServices");
    }
    if target_os == "android" {
        build_android_ifaddrs();
    }
    println!("cargo:rerun-if-changed=build.rs");
}
