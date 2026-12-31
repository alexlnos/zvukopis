fn main() {
    for name in ["CUDA_PATH", "CUDA_HOME"] {
        println!("cargo:rerun-if-env-changed={name}");
    }
    if std::env::var_os("CARGO_FEATURE_CUDA").is_none() {
        return;
    }
    // transcribe.cpp 0.6.0 omits CUDA's transitive libraries from its static
    // link manifest. Keep this boundary in one place until the upstream fix is
    // available; CPU and Vulkan builds do not acquire a CUDA dependency.
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    for variable in ["CUDA_PATH", "CUDA_HOME"] {
        if let Some(root) = std::env::var_os(variable).map(std::path::PathBuf::from) {
            let directory = if target_os == "windows" {
                root.join("lib").join("x64")
            } else {
                root.join("lib64")
            };
            println!("cargo:rustc-link-search=native={}", directory.display());
        }
    }
    for library in ["cudart", "cublas", "cublasLt", "cuda"] {
        println!("cargo:rustc-link-lib=dylib={library}");
    }
}
