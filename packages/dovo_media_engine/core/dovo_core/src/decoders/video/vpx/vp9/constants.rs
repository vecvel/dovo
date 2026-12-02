//! Symbolic constants, small lookup tables, and decode trees of the VP9 bitstream specification
//! (sections 3, 6, 9.3, 10.2).

// Block sizes.
pub const BLOCK_4X4: usize = 0;
pub const BLOCK_4X8: usize = 1;
pub const BLOCK_8X4: usize = 2;
pub const BLOCK_8X8: usize = 3;
pub const BLOCK_8X16: usize = 4;
pub const BLOCK_16X8: usize = 5;
pub const BLOCK_16X16: usize = 6;
pub const BLOCK_16X32: usize = 7;
pub const BLOCK_32X16: usize = 8;
pub const BLOCK_32X32: usize = 9;
pub const BLOCK_32X64: usize = 10;
pub const BLOCK_64X32: usize = 11;
pub const BLOCK_64X64: usize = 12;
pub const BLOCK_INVALID: usize = 14;

// Partition types.
pub const PARTITION_NONE: usize = 0;
pub const PARTITION_HORZ: usize = 1;
pub const PARTITION_VERT: usize = 2;
pub const PARTITION_SPLIT: usize = 3;

// Prediction modes.
pub const DC_PRED: u8 = 0;
pub const V_PRED: u8 = 1;
pub const H_PRED: u8 = 2;
pub const D45_PRED: u8 = 3;
pub const D135_PRED: u8 = 4;
pub const D117_PRED: u8 = 5;
pub const D153_PRED: u8 = 6;
pub const D207_PRED: u8 = 7;
pub const D63_PRED: u8 = 8;
pub const TM_PRED: u8 = 9;
pub const NEAREST_MV: u8 = 10;
pub const NEAR_MV: u8 = 11;
pub const ZERO_MV: u8 = 12;
pub const NEW_MV: u8 = 13;

// Reference frames.
pub const NONE: i8 = -1;
pub const INTRA_FRAME: i8 = 0;
pub const LAST_FRAME: i8 = 1;
pub const GOLDEN_FRAME: i8 = 2;
pub const ALTREF_FRAME: i8 = 3;

// Transform sizes, modes, and types.
pub const TX_4X4: usize = 0;
pub const TX_8X8: usize = 1;
pub const TX_16X16: usize = 2;
pub const TX_32X32: usize = 3;
pub const TX_MODE_SELECT: usize = 4;
pub const DCT_DCT: usize = 0;
pub const ADST_DCT: usize = 1;
pub const DCT_ADST: usize = 2;
pub const ADST_ADST: usize = 3;

// Interpolation filters.
pub const EIGHT_TAP: usize = 0;
pub const EIGHT_TAP_SMOOTH: usize = 1;
pub const EIGHT_TAP_SHARP: usize = 2;
pub const BILINEAR: usize = 3;
pub const SWITCHABLE: usize = 4;

// Reference modes.
pub const SINGLE_REFERENCE: usize = 0;
pub const COMPOUND_REFERENCE: usize = 1;
pub const REFERENCE_MODE_SELECT: usize = 2;

// Segmentation features.
pub const SEG_LVL_ALT_Q: usize = 0;
pub const SEG_LVL_ALT_L: usize = 1;
pub const SEG_LVL_REF_FRAME: usize = 2;
pub const SEG_LVL_SKIP: usize = 3;

// Block size lookups (10.2).
pub static B_WIDTH_LOG2: [usize; 13] = [0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4];
pub static B_HEIGHT_LOG2: [usize; 13] = [0, 1, 0, 1, 2, 1, 2, 3, 2, 3, 4, 3, 4];
pub static NUM_4X4_WIDE: [usize; 13] = [1, 1, 2, 2, 2, 4, 4, 4, 8, 8, 8, 16, 16];
pub static NUM_4X4_HIGH: [usize; 13] = [1, 2, 1, 2, 4, 2, 4, 8, 4, 8, 16, 8, 16];
pub static MI_WIDTH_LOG2: [usize; 13] = [0, 0, 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3];
pub static NUM_8X8_WIDE: [usize; 13] = [1, 1, 1, 1, 1, 2, 2, 2, 4, 4, 4, 8, 8];
pub static NUM_8X8_HIGH: [usize; 13] = [1, 1, 1, 1, 2, 1, 2, 4, 2, 4, 8, 4, 8];
pub static SIZE_GROUP: [usize; 13] = [0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3];
pub static MAX_TX_SIZE: [usize; 13] = [0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3];
pub static TX_MODE_TO_BIGGEST_TX_SIZE: [usize; 5] = [0, 1, 2, 3, 3];

#[rustfmt::skip]
pub static SUBSIZE: [usize; 52] = [
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,
    14, 14, 14, 2, 14, 14, 5, 14, 14, 8, 14, 14, 11,
    14, 14, 14, 1, 14, 14, 4, 14, 14, 7, 14, 14, 10,
    14, 14, 14, 0, 14, 14, 3, 14, 14, 6, 14, 14, 9,
];

#[rustfmt::skip]
pub static SS_SIZE: [usize; 52] = [
    0, 14, 14, 14,
    1, 0, 14, 14,
    2, 14, 0, 14,
    3, 2, 1, 0,
    4, 3, 14, 1,
    5, 14, 3, 2,
    6, 5, 4, 3,
    7, 6, 14, 4,
    8, 14, 6, 5,
    9, 8, 7, 6,
    10, 9, 14, 7,
    11, 14, 9, 8,
    12, 11, 10, 9,
];

pub static MODE_TO_TX_TYPE: [usize; 14] = [0, 1, 2, 0, 3, 1, 2, 2, 1, 3, 0, 0, 0, 0];
pub static COEFBAND_4X4: [u8; 16] = [0, 1, 1, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 5, 5, 5];
pub static ENERGY_CLASS: [u8; 12] = [0, 1, 2, 3, 3, 4, 4, 5, 5, 5, 5, 5];

pub static CAT3_PROBS: [u8; 3] = [173, 148, 140];
pub static CAT4_PROBS: [u8; 4] = [176, 155, 140, 135];
pub static CAT5_PROBS: [u8; 5] = [180, 157, 141, 134, 130];
pub static CAT6_PROBS: [u8; 14] = [254, 254, 254, 252, 249, 243, 230, 196, 177, 153, 140, 133, 130, 129];

pub static SEGMENTATION_FEATURE_BITS: [usize; 4] = [8, 6, 2, 0];
pub static SEGMENTATION_FEATURE_SIGNED: [bool; 4] = [true, true, false, false];
pub static LITERAL_TO_TYPE: [usize; 4] = [EIGHT_TAP_SMOOTH, EIGHT_TAP, EIGHT_TAP_SHARP, BILINEAR];

pub static MODE_2_COUNTER: [usize; 14] = [9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 0, 0, 3, 1];
pub static COUNTER_TO_CONTEXT: [usize; 19] = [2, 3, 4, 1, 3, 9, 0, 9, 9, 5, 5, 9, 5, 9, 9, 9, 9, 9, 6];
pub static IDX_N_COLUMN_TO_SUBBLOCK: [usize; 8] = [1, 2, 1, 3, 3, 2, 3, 3];

// Trees (9.3.1).
pub static PARTITION_TREE: [i8; 6] = [0, 2, -1, 4, -2, -3];
pub static INTRA_MODE_TREE: [i8; 18] = [
    -(DC_PRED as i8), 2, -(TM_PRED as i8), 4, -(V_PRED as i8), 6, 8, 12, -(H_PRED as i8), 10,
    -(D135_PRED as i8), -(D117_PRED as i8), -(D45_PRED as i8), 14, -(D63_PRED as i8), 16,
    -(D153_PRED as i8), -(D207_PRED as i8),
];
pub static SEGMENT_TREE: [i8; 14] = [2, 4, 6, 8, 10, 12, 0, -1, -2, -3, -4, -5, -6, -7];
pub static TX_SIZE_32_TREE: [i8; 6] = [0, 2, -1, 4, -2, -3];
pub static TX_SIZE_16_TREE: [i8; 4] = [0, 2, -1, -2];
pub static TX_SIZE_8_TREE: [i8; 2] = [0, -1];
pub static INTER_MODE_TREE: [i8; 6] = [-2, 2, 0, 4, -1, -3];
pub static INTERP_FILTER_TREE: [i8; 4] = [0, 2, -1, -2];
pub static MV_JOINT_TREE: [i8; 6] = [0, 2, -1, 4, -2, -3];
pub static MV_CLASS_TREE: [i8; 20] = [
    0, 2, -1, 4, 6, 8, -2, -3, 10, 12, -4, -5, -6, 14, 16, 18, -7, -8, -9, -10,
];
pub static MV_FR_TREE: [i8; 6] = [0, 2, -1, 4, -2, -3];
pub static BINARY_TREE: [i8; 2] = [0, -1];
pub static SMALL_TOKEN_TREE: [i8; 6] = [0, 0, 0, 4, -1, -2];
