fn main() {
    // VPNHUB_TYPECHECK=1 lets `cargo check --target x86_64-pc-windows-msvc` run on a Mac,
    // which has no Windows resource compiler. Real builds always run tauri_build.
    if std::env::var("VPNHUB_TYPECHECK").is_ok() && !cfg!(windows) {
        println!("cargo:rustc-check-cfg=cfg(desktop)");
        println!("cargo:rustc-check-cfg=cfg(vpnhub_typecheck)");
        println!("cargo:rustc-cfg=desktop");
        println!("cargo:rustc-check-cfg=cfg(mobile)");
        println!("cargo:rustc-check-cfg=cfg(dev)");
        println!("cargo:rustc-cfg=vpnhub_typecheck");
        return;
    }
    println!("cargo:rustc-check-cfg=cfg(vpnhub_typecheck)");
    tauri_build::build()
}
