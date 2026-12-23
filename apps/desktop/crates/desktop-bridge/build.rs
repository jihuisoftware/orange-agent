fn main() {
    let crate_dir = std::path::PathBuf::from(
        std::env::var_os("CARGO_MANIFEST_DIR").expect("Cargo manifest directory"),
    );
    let root = crate_dir
        .parent()
        .and_then(std::path::Path::parent)
        .expect("desktop workspace");
    let lock = root.join("config/runtime.lock.json");
    let workspace = root
        .parent()
        .and_then(std::path::Path::parent)
        .expect("shared workspace");
    let catalog = workspace.join("server/config/local-model.lock.json");
    assert!(
        catalog.is_file() && !catalog.is_symlink(),
        "invalid model catalog"
    );
    println!("cargo:rerun-if-changed={}", lock.display());
    println!("cargo:rerun-if-changed={}", catalog.display());
    println!(
        "cargo:rustc-env=ORANGE_DESKTOP_MODEL_CATALOG={}",
        catalog.display()
    );

    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        // Flutter packages this dylib under the framework install name below.
        // Using it at link time also keeps the Mach-O UUID independent of the build directory.
        // Native Assets can temporarily relocate the debug library under a longer path.
        println!("cargo:rustc-cdylib-link-arg=-Wl,-headerpad_max_install_names");
        println!(
            "cargo:rustc-cdylib-link-arg=-Wl,-install_name,@rpath/orange_desktop_bridge.framework/orange_desktop_bridge"
        );
    }
}
