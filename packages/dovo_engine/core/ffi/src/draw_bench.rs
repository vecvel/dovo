//! The drawing bench on the device (apple/Bench/DrawBench.swift): a scene in the text
//! `dovo_draw::script` reads, drawn as the Mac's `drawtool bench` draws it. Built only with the
//! `draw-bench` feature (scripts/engine_bench/run.sh --draw); never in the app.

use std::collections::HashMap;
use std::ffi::{CStr, c_char};
use std::path::Path as FsPath;

use dovo_draw::script::Script;
use dovo_draw::{Canvas, Path, Transform};

use crate::guard;

/// A scene, its 8-bit page and the canvas for drawing it whole.
pub struct DovoDrawBench {
    script: Script,
    rgba: Vec<u8>,
    canvas: Option<Canvas>,
}

/// Opens the scene at `path` (UTF-8); fonts are read beside it. NULL when it can't be read.
///
/// # Safety
/// `path` is NULL or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_draw_bench_open(path: *const c_char) -> *mut DovoDrawBench {
    if path.is_null() {
        return std::ptr::null_mut();
    }
    // SAFETY: the caller passes a NUL-terminated string.
    let Ok(path) = unsafe { CStr::from_ptr(path) }.to_str() else { return std::ptr::null_mut() };
    guard(std::ptr::null_mut(), || {
        let Ok(text) = std::fs::read_to_string(path) else { return std::ptr::null_mut() };
        let dir = FsPath::new(path).parent().unwrap_or(FsPath::new(".")).to_path_buf();
        let mut fonts: HashMap<String, Vec<u8>> = HashMap::new();
        let mut glyph = |file: &str, id: u16| -> Option<Path> {
            if !fonts.contains_key(file) {
                fonts.insert(file.to_string(), std::fs::read(dir.join(file)).ok()?);
            }
            let font = dovo_font::Font::parse(fonts.get(file)?, 0).ok()?;
            let mut path = Path::new();
            font.outline(id, &[], &mut path).ok()?;
            let em = 1.0 / font.units_per_em() as f64;
            Some(path.transformed(&Transform::new(em, 0.0, 0.0, em, 0.0, 0.0)))
        };
        match Script::parse(&text, &mut glyph) {
            Ok(script) => {
                let rgba = vec![0; script.width * script.height * 4];
                Box::into_raw(Box::new(DovoDrawBench { script, rgba, canvas: None }))
            }
            Err(_) => std::ptr::null_mut(),
        }
    })
}

/// Draws the scene `repeats` times into the 8-bit page: whole on one thread (`threads` 0) or in
/// bands of 64 rows on `threads` threads. The milliseconds one drawing takes (their mean), and the
/// page's hash (FNV-1a) in `hash` when not NULL; -1 on failure.
///
/// # Safety
/// `bench` is NULL or from `dovo_draw_bench_open`; `hash` is NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_draw_bench_run(bench: *mut DovoDrawBench, threads: u32, repeats: u32, hash: *mut u64) -> f64 {
    // SAFETY: the caller passes a live bench or NULL.
    let Some(b) = (unsafe { bench.as_mut() }) else { return -1.0 };
    let ms = guard(-1.0, || {
        let start = std::time::Instant::now();
        for _ in 0..repeats.max(1) {
            if threads == 0 {
                let (w, h) = (b.script.width, b.script.height);
                let c = b.canvas.get_or_insert_with(|| Canvas::new(w, 0, h));
                c.reset(0, h);
                b.script.draw(c);
                c.to_rgba8(&mut b.rgba);
            } else {
                b.script.render_rgba8(64, threads as usize, &mut b.rgba);
            }
        }
        start.elapsed().as_secs_f64() * 1e3 / repeats.max(1) as f64
    });
    if !hash.is_null() {
        let h = b.rgba.iter().fold(0xcbf29ce484222325u64, |h, &v| (h ^ v as u64).wrapping_mul(0x100000001b3));
        // SAFETY: the caller passes a writable pointer.
        unsafe { *hash = h };
    }
    ms
}

/// Releases a bench.
///
/// # Safety
/// `bench` is NULL or from `dovo_draw_bench_open`, released once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_draw_bench_free(bench: *mut DovoDrawBench) {
    if !bench.is_null() {
        // SAFETY: from Box::into_raw in dovo_draw_bench_open.
        drop(unsafe { Box::from_raw(bench) });
    }
}

/// Kept by the linker for the app's bench build (only addresses, never called through).
#[allow(dead_code)]
struct Keep([*const (); 3]);
// SAFETY: function addresses only.
unsafe impl Sync for Keep {}
#[used]
static KEEP: Keep = Keep([dovo_draw_bench_open as *const (), dovo_draw_bench_run as *const (), dovo_draw_bench_free as *const ()]);
