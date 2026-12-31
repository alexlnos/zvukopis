fn main() {
    let crate_dir = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    let output = std::path::Path::new(&crate_dir).join("include/zvuk_core.h");
    if std::env::var("ZVUK_GENERATE_HEADER").is_ok_and(|parent| parent == "1") {
        cbindgen::generate(&crate_dir)
            .expect("generate C header")
            .write_to_file(output);
    }
    println!("cargo:rerun-if-env-changed=ZVUK_GENERATE_HEADER");
    println!("cargo:rerun-if-changed=src/lib.rs");
    println!("cargo:rerun-if-changed=cbindgen.toml");
}
