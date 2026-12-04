//! Fixed tables for the Monkey's Audio decoder: range-coder cumulative symbol
//! frequencies, initial predictor weights, and per-level adaptive filter plans.

/// Cumulative frequencies of overflow symbols for streams 3.90 through 3.98 (out of 65536).
pub static CUMULATIVE_BEFORE_398: [u32; 22] = [
    0, 14824, 28224, 39348, 47855, 53994, 58171, 60926, 62682, 63786, 64463, 64878,
    65126, 65276, 65365, 65419, 65450, 65469, 65480, 65487, 65491, 65493,
];

/// Cumulative frequencies of overflow symbols for streams from 3.98 onward (out of 65536).
pub static CUMULATIVE_FROM_398: [u32; 22] = [
    0, 19578, 36160, 48417, 56323, 60899, 63265, 64435, 64971, 65232, 65351, 65416,
    65447, 65466, 65476, 65482, 65485, 65488, 65490, 65491, 65492, 65493,
];

/// Initial weights of the 3.93+ predictor's first stage.
pub const WEIGHTS_FROM_393: [i32; 4] = [360, 317, -109, 98];

/// Initial weights of the pre-3.93 predictor's first stage.
pub const WEIGHTS_BEFORE_393: [i32; 3] = [64, 115, 64];

/// Initial weights of the pre-3.93 predictor's second stage.
pub const SECOND_WEIGHTS_BEFORE_393: [i32; 2] = [740, 0];

/// Initial weight of the pre-3.93 fast level's single tap.
pub const FAST_WEIGHT: i32 = 375;

/// Order and right-shift of one adaptive filter stage.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FilterStageSpec {
    pub order: usize,
    pub shift: u32,
}

/// Adaptive filter stages for each compression level (1000 fast .. 5000 insane), in decode order.
pub static FILTER_STAGES: [&[FilterStageSpec]; 5] = [
    &[],
    &[FilterStageSpec { order: 16, shift: 11 }],
    &[FilterStageSpec { order: 64, shift: 11 }],
    &[
        FilterStageSpec { order: 32, shift: 10 },
        FilterStageSpec { order: 256, shift: 13 },
    ],
    &[
        FilterStageSpec { order: 16, shift: 11 },
        FilterStageSpec { order: 256, shift: 13 },
        FilterStageSpec { order: 1280, shift: 15 },
    ],
];
