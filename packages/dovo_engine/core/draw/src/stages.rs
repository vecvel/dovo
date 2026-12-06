//! Time spent in each drawing stage, for the speed bench. Only with the `stage-times` feature;
//! without it a timer is an empty value and compiles to nothing. Times add up over all threads.

/// Paths flattened to lines (fills and clips).
pub const FLATTEN: usize = 0;
/// Strokes turned into outlines.
pub const STROKE: usize = 1;
/// Coverage worked out for fills (rasterizing, without composing).
pub const COVERAGE: usize = 2;
/// Coverage composited onto the band.
pub const COMPOSE: usize = 3;
/// Clips: their coverage and its product with the clip before.
pub const CLIP: usize = 4;
/// Groups and soft masks set up and composited.
pub const GROUP: usize = 5;
/// The band made 8-bit.
pub const CONVERT: usize = 6;

/// The stages' names, in their order.
pub const NAMES: [&str; 7] = ["flatten", "stroke", "coverage", "compose", "clip", "group", "convert"];

#[cfg(feature = "stage-times")]
mod imp {
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::Instant;

    static NANOS: [AtomicU64; 7] = [const { AtomicU64::new(0) }; 7];

    pub struct Timer(usize, Instant);

    impl Drop for Timer {
        fn drop(&mut self) {
            NANOS[self.0].fetch_add(self.1.elapsed().as_nanos() as u64, Ordering::Relaxed);
        }
    }

    #[inline]
    pub fn start(stage: usize) -> Timer {
        Timer(stage, Instant::now())
    }

    pub fn take() -> Vec<(&'static str, f64)> {
        let mut s: Vec<f64> = NANOS.iter().map(|n| n.swap(0, Ordering::Relaxed) as f64 * 1e-9).collect();
        // Composing runs inside the rasterizer's rows: coverage is what is left.
        s[super::COVERAGE] = (s[super::COVERAGE] - s[super::COMPOSE]).max(0.0);
        super::NAMES.iter().copied().zip(s).collect()
    }
}

#[cfg(not(feature = "stage-times"))]
mod imp {
    pub struct Timer;

    #[inline(always)]
    pub fn start(_stage: usize) -> Timer {
        Timer
    }

    pub fn take() -> Vec<(&'static str, f64)> {
        Vec::new()
    }
}

pub(crate) use imp::start;

/// Seconds spent in each stage since the last call (empty without the `stage-times` feature).
pub fn take() -> Vec<(&'static str, f64)> {
    imp::take()
}
