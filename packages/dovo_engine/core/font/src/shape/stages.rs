//! Time spent in each shaping stage, for the speed bench. Only with the `stage-times` feature;
//! without it `start` and `stop` compile to nothing.
//!
//! Times are per thread and read the CPU's virtual counter on 64-bit ARM (a few nanoseconds a
//! read), so timing every lookup run barely moves the total.

/// Characters to glyphs: mapping, normalization, masks, glyph classes.
pub(super) const CHARS: usize = 0;
/// The script model's setup and pauses.
pub(super) const MODEL: usize = 1;
/// Lookups skipped because none of their start glyphs is in the run.
pub(super) const SKIPPED: usize = 2;
/// GSUB lookups by type: `GSUB + type` (1 to 8; 0 for a lookup without subtables).
pub(super) const GSUB: usize = 3;
/// Apple `morx`.
pub(super) const MORX: usize = 12;
/// Advances from `hmtx` (and `HVAR`).
pub(super) const ADVANCES: usize = 13;
/// GPOS lookups by type: `GPOS + type` (1 to 9; 0 for a lookup without subtables).
pub(super) const GPOS: usize = 14;
/// Apple `kerx`, `kern` and `trak`.
pub(super) const AAT_KERN: usize = 24;
/// Zeroing marks, attachments, fallback marks, the model's finish and the output.
pub(super) const FINISH: usize = 25;

#[cfg(feature = "stage-times")]
const COUNT: usize = 26;

#[cfg(feature = "stage-times")]
const NAMES: [&str; COUNT] = [
    "chars",
    "model",
    "skipped",
    "gsub-empty",
    "gsub-single",
    "gsub-multiple",
    "gsub-alternate",
    "gsub-ligature",
    "gsub-context",
    "gsub-chained",
    "gsub-extension",
    "gsub-reverse",
    "morx",
    "advances",
    "gpos-empty",
    "gpos-single",
    "gpos-pair",
    "gpos-cursive",
    "gpos-mark-base",
    "gpos-mark-ligature",
    "gpos-mark-mark",
    "gpos-context",
    "gpos-chained",
    "gpos-extension",
    "aat-kern",
    "finish",
];

#[cfg(feature = "stage-times")]
mod imp {
    use super::COUNT;
    use std::cell::Cell;

    thread_local!(static TICKS: [Cell<u64>; COUNT] = const { [const { Cell::new(0) }; COUNT] });

    pub type Mark = u64;

    #[inline(always)]
    pub fn now() -> u64 {
        #[cfg(target_arch = "aarch64")]
        {
            let t: u64;
            // SAFETY: reads the virtual counter, which user code may always read on 64-bit ARM.
            unsafe { std::arch::asm!("isb", "mrs {t}, cntvct_el0", t = out(reg) t, options(nomem, nostack)) };
            t
        }
        #[cfg(not(target_arch = "aarch64"))]
        {
            use std::sync::OnceLock;
            use std::time::Instant;
            static EPOCH: OnceLock<Instant> = OnceLock::new();
            EPOCH.get_or_init(Instant::now).elapsed().as_nanos() as u64
        }
    }

    /// Counter ticks per second.
    pub fn frequency() -> u64 {
        #[cfg(target_arch = "aarch64")]
        {
            let f: u64;
            // SAFETY: reads the counter's frequency register, readable from user code.
            unsafe { std::arch::asm!("mrs {f}, cntfrq_el0", f = out(reg) f, options(nomem, nostack)) };
            f
        }
        #[cfg(not(target_arch = "aarch64"))]
        {
            1_000_000_000
        }
    }

    #[inline(always)]
    pub fn add(stage: usize, ticks: u64) {
        TICKS.with(|t| t[stage].set(t[stage].get() + ticks));
    }

    pub fn take() -> [u64; COUNT] {
        TICKS.with(|t| std::array::from_fn(|i| t[i].replace(0)))
    }
}

#[cfg(feature = "stage-times")]
pub(super) type Mark = imp::Mark;
/// Without the feature a mark is nothing.
#[cfg(not(feature = "stage-times"))]
#[derive(Clone, Copy)]
pub(super) struct Mark;

/// Starts timing a stage.
#[inline(always)]
pub(super) fn start() -> Mark {
    #[cfg(feature = "stage-times")]
    return imp::now();
    #[cfg(not(feature = "stage-times"))]
    Mark
}

/// Adds the time since `mark` to `stage`.
#[inline(always)]
#[allow(unused_variables)]
pub(super) fn stop(stage: usize, mark: Mark) {
    #[cfg(feature = "stage-times")]
    imp::add(stage, imp::now().wrapping_sub(mark));
}

/// The time this thread spent in each stage since the last call, in milliseconds, by stage name
/// (stages that took no time left out).
#[cfg(feature = "stage-times")]
pub fn take_stage_times() -> Vec<(&'static str, f64)> {
    let ms = 1e3 / imp::frequency() as f64;
    imp::take().iter().zip(NAMES).filter(|(t, _)| **t > 0).map(|(t, n)| (n, *t as f64 * ms)).collect()
}

/// The stage of a lookup run: its table and the type of its first subtable.
#[inline(always)]
pub(super) fn lookup_stage(gsub: bool, kind: Option<u16>) -> usize {
    let kind = kind.map_or(0, |k| k as usize);
    if gsub { GSUB + kind.min(8) } else { GPOS + kind.min(9) }
}
