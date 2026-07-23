//! Standalone emitter: compiles with plain `rustc` (stage.rs is pure std),
//! writes the same autorun archive stage.rs appends at staging time.
//! Used by the e2e harness to build a byte-identical staging partition.
include!("../src-tauri/src/stage.rs");

fn main() {
    let out = std::env::args().nth(1).unwrap_or_else(|| "autorun.cpio".into());
    std::fs::write(&out, build_autorun_archive()).expect("write autorun archive");
    eprintln!("wrote {out}");
}
