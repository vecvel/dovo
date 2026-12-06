// Builds the audio and video C SIMD kernels (../../kernels/av) into the core library: the Rust
// decoders call them through FFI, and on Apple the Swift decoders still waiting to move reach them
// from the same library. DOVO_KERNEL_CFLAGS adds compiler flags (the harness's address-sanitizer
// build).
use std::path::PathBuf;

fn main() {
    let kernels = PathBuf::from(std::env::var_os("CARGO_MANIFEST_DIR").expect("run by cargo")).join("../../kernels/av");
    let mut build = cc::Build::new();
    build.include(&kernels).opt_level(3).flag("-std=c11").flag("-ffp-contract=off").warnings(true).warnings_into_errors(true);
    let target = std::env::var("TARGET").unwrap_or_default();
    if target.starts_with("armv7") {
        build.flag("-mfpu=neon");
    }
    if let Ok(extra) = std::env::var("DOVO_KERNEL_CFLAGS") {
        for flag in extra.split_whitespace() {
            build.flag(flag);
        }
    }
    println!("cargo:rerun-if-env-changed=DOVO_KERNEL_CFLAGS");
    // The folder too, so an added kernel file is built.
    println!("cargo:rerun-if-changed={}", kernels.display());
    let mut sources: Vec<PathBuf> = std::fs::read_dir(&kernels)
        .expect("kernels folder")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|e| e == "c" || e == "h" || e == "inc"))
        .collect();
    sources.sort();
    for path in &sources {
        println!("cargo:rerun-if-changed={}", path.display());
        if path.extension().is_some_and(|e| e == "c") {
            build.file(path);
        }
    }
    build.compile("dovo_kernels_av");
}
