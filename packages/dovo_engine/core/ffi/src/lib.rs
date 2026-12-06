//! The C interface (include/dovo_core.h), the one library every platform layer links. Every entry
//! point runs the core under a fault guard: a trap ends the reader or decoder it happened in, is
//! counted, and never unwinds into the caller.

use std::ffi::c_char;
use std::ptr;
use std::sync::Once;

use dovo_base::faults;

pub mod av;
#[cfg(feature = "draw-bench")]
pub mod draw_bench;
pub mod image;

// MARK: - Faults

static QUIET: Once = Once::new();

/// Faults are recorded, never printed (nothing is logged).
fn install_fault_hook() {
    // Unit tests keep the default hook, so their own failures still print.
    if cfg!(test) {
        return;
    }
    QUIET.call_once(|| std::panic::set_hook(Box::new(faults::record)));
}

/// Runs `f` under the fault guard: its value, or the description of the fault that ended it
/// (never empty). Each call answers for its own work only, whatever other threads meet meanwhile.
pub(crate) fn guarded<T>(f: impl FnOnce() -> T) -> Result<T, String> {
    install_fault_hook();
    faults::guarded(f)
}

/// `f`'s value, or `fallback` when it faults.
fn guard<T>(fallback: T, f: impl FnOnce() -> T) -> T {
    guarded(f).unwrap_or(fallback)
}

#[unsafe(no_mangle)]
pub extern "C" fn dovo_core_version() -> *const c_char {
    guard(ptr::null(), || concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr() as *const c_char)
}

#[unsafe(no_mangle)]
pub extern "C" fn dovo_core_faults() -> u64 {
    guard(0, faults::count)
}

/// Copies `text` NUL-terminated into `out` (at most `cap` bytes): the length copied.
///
/// # Safety
/// `out` must be NULL or hold `cap` writable bytes.
unsafe fn copy_text(text: &str, out: *mut c_char, cap: usize) -> usize {
    if text.is_empty() || out.is_null() || cap == 0 {
        return 0;
    }
    let n = text.len().min(cap - 1);
    unsafe {
        ptr::copy_nonoverlapping(text.as_ptr(), out as *mut u8, n);
        *out.add(n) = 0;
    }
    n
}

/// Writes `value` through `out` unless it is NULL.
///
/// # Safety
/// `out` must be NULL or valid for a write.
unsafe fn put<T>(out: *mut T, value: T) {
    if !out.is_null() {
        unsafe { out.write(value) };
    }
}

/// # Safety
/// `out` must hold `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn dovo_core_last_fault(out: *mut c_char, cap: usize) -> usize {
    guard(0, || {
        let last = faults::last();
        unsafe { copy_text(&last, out, cap) }
    })
}
