fn main() {
    #[cfg(windows)]
    {
        use std::io::Write;
        let mut res = winres::WindowsResource::new();
        println!("cargo:rerun-if-env-changed=MRDESK_CLIENT_PACKAGER");
        if std::env::var("MRDESK_CLIENT_PACKAGER").as_deref() == Ok("1") {
            res.set_icon("../../flutter/windows/runner/resources/app_icon.ico");
            res.set("ProductName", "MRDesk");
            res.set("OriginalFilename", "MRDesk-Cliente.exe");
            res.set("InternalName", "MRDesk-Cliente");
            res.set("FileDescription", "MRDesk - Cliente");
            res.set("CompanyName", "MR Automacao Comercial");
        } else {
            res.set_icon("../../res/icon.ico");
        }
        res.set_language(winapi::um::winnt::MAKELANGID(
                winapi::um::winnt::LANG_ENGLISH,
                winapi::um::winnt::SUBLANG_ENGLISH_US,
            ))
            .set_manifest_file("../../res/manifest.xml");
        match res.compile() {
            Err(e) => {
                write!(std::io::stderr(), "{}", e).unwrap();
                std::process::exit(1);
            }
            Ok(_) => {}
        }
    }
}
