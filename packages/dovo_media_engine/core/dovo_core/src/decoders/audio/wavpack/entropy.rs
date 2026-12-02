//! Adaptive median Golomb-Rice entropy decoding and base-2 fixed-point log/exp tables.

use super::bits::{MAX_UNARY_ONES, read_escaped_count, read_unary_ones};
use crate::decoders::audio::bits::LsbBits;
use super::{HYBRID_BALANCE, HYBRID_BITRATE, HYBRID_FLAG};

/// 8-bit fractional base-2 logarithm table (0.8 fixed-point).
const LOG2_FRAC: [u8; 256] = [
    0x00, 0x01, 0x03, 0x04, 0x06, 0x07, 0x09, 0x0a, 0x0b, 0x0d, 0x0e, 0x10, 0x11, 0x12, 0x14, 0x15,
    0x16, 0x18, 0x19, 0x1a, 0x1c, 0x1d, 0x1e, 0x20, 0x21, 0x22, 0x24, 0x25, 0x26, 0x28, 0x29, 0x2a,
    0x2c, 0x2d, 0x2e, 0x2f, 0x31, 0x32, 0x33, 0x34, 0x36, 0x37, 0x38, 0x39, 0x3b, 0x3c, 0x3d, 0x3e,
    0x3f, 0x41, 0x42, 0x43, 0x44, 0x45, 0x47, 0x48, 0x49, 0x4a, 0x4b, 0x4d, 0x4e, 0x4f, 0x50, 0x51,
    0x52, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x5c, 0x5d, 0x5e, 0x5f, 0x60, 0x61, 0x62, 0x63,
    0x64, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x6b, 0x6c, 0x6d, 0x6e, 0x6f, 0x70, 0x71, 0x72, 0x74, 0x75,
    0x76, 0x77, 0x78, 0x79, 0x7a, 0x7b, 0x7c, 0x7d, 0x7e, 0x7f, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85,
    0x86, 0x87, 0x88, 0x89, 0x8a, 0x8b, 0x8c, 0x8d, 0x8e, 0x8f, 0x90, 0x91, 0x92, 0x93, 0x94, 0x95,
    0x96, 0x97, 0x98, 0x99, 0x9a, 0x9b, 0x9b, 0x9c, 0x9d, 0x9e, 0x9f, 0xa0, 0xa1, 0xa2, 0xa3, 0xa4,
    0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xa9, 0xaa, 0xab, 0xac, 0xad, 0xae, 0xaf, 0xb0, 0xb1, 0xb2, 0xb2,
    0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xb9, 0xba, 0xbb, 0xbc, 0xbd, 0xbe, 0xbf, 0xc0, 0xc0,
    0xc1, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xcb, 0xcb, 0xcc, 0xcd, 0xce,
    0xcf, 0xd0, 0xd0, 0xd1, 0xd2, 0xd3, 0xd4, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd8, 0xd9, 0xda, 0xdb,
    0xdc, 0xdc, 0xdd, 0xde, 0xdf, 0xe0, 0xe0, 0xe1, 0xe2, 0xe3, 0xe4, 0xe4, 0xe5, 0xe6, 0xe7, 0xe7,
    0xe8, 0xe9, 0xea, 0xea, 0xeb, 0xec, 0xed, 0xee, 0xee, 0xef, 0xf0, 0xf1, 0xf1, 0xf2, 0xf3, 0xf4,
    0xf4, 0xf5, 0xf6, 0xf7, 0xf7, 0xf8, 0xf9, 0xf9, 0xfa, 0xfb, 0xfc, 0xfc, 0xfd, 0xfe, 0xff, 0xff,
];

/// 8-bit fractional base-2 exponential table (0.8 fixed-point).
const EXP2_FRAC: [u8; 256] = [
    0x00, 0x01, 0x01, 0x02, 0x03, 0x03, 0x04, 0x05, 0x06, 0x06, 0x07, 0x08, 0x08, 0x09, 0x0a, 0x0b,
    0x0b, 0x0c, 0x0d, 0x0e, 0x0e, 0x0f, 0x10, 0x10, 0x11, 0x12, 0x13, 0x13, 0x14, 0x15, 0x16, 0x16,
    0x17, 0x18, 0x19, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1d, 0x1e, 0x1f, 0x20, 0x20, 0x21, 0x22, 0x23,
    0x24, 0x24, 0x25, 0x26, 0x27, 0x28, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2c, 0x2d, 0x2e, 0x2f, 0x30,
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x3a, 0x3b, 0x3c, 0x3d,
    0x3e, 0x3f, 0x40, 0x41, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x48, 0x49, 0x4a, 0x4b,
    0x4c, 0x4d, 0x4e, 0x4f, 0x50, 0x51, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a,
    0x5b, 0x5c, 0x5d, 0x5e, 0x5e, 0x5f, 0x60, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
    0x6a, 0x6b, 0x6c, 0x6d, 0x6e, 0x6f, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79,
    0x7a, 0x7b, 0x7c, 0x7d, 0x7e, 0x7f, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x87, 0x88, 0x89, 0x8a,
    0x8b, 0x8c, 0x8d, 0x8e, 0x8f, 0x90, 0x91, 0x92, 0x93, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0x9b,
    0x9c, 0x9d, 0x9f, 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa8, 0xa9, 0xaa, 0xab, 0xac, 0xad,
    0xaf, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xbc, 0xbd, 0xbe, 0xbf, 0xc0,
    0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc8, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf, 0xd0, 0xd2, 0xd3, 0xd4,
    0xd6, 0xd7, 0xd8, 0xd9, 0xdb, 0xdc, 0xdd, 0xde, 0xe0, 0xe1, 0xe2, 0xe4, 0xe5, 0xe6, 0xe8, 0xe9,
    0xea, 0xec, 0xed, 0xee, 0xf0, 0xf1, 0xf2, 0xf4, 0xf5, 0xf6, 0xf8, 0xf9, 0xfa, 0xfc, 0xfd, 0xff,
];

/// Converts a signed 8.8 fixed-point base-2 log value back to a 32-bit signed integer.
#[inline]
pub fn exp2s(log: i32) -> i32 {
    if log < 0 {
        let neg = log.wrapping_neg();
        let mag = exp2s_pos(neg as u32);
        (0u32.wrapping_sub(mag)) as i32
    } else {
        exp2s_pos(log as u32) as i32
    }
}

#[inline]
fn exp2s_pos(log: u32) -> u32 {
    let val = (EXP2_FRAC[(log & 0xff) as usize] as u32) | 0x100;
    let shift = log >> 8;
    if shift <= 9 {
        val >> (9 - shift)
    } else {
        val << ((shift - 9) & 0x1f)
    }
}

/// Computes the 8.8 fixed-point base-2 logarithm of an unsigned 32-bit value.
#[inline]
pub fn log2_u32(value: u32) -> u32 {
    let a = value.wrapping_add(value >> 9);
    if a == 0 {
        return 0;
    }
    let dbits = 32 - a.leading_zeros();
    let idx = if dbits < 9 {
        (a << (9 - dbits)) & 0xff
    } else {
        (a >> (dbits - 9)) & 0xff
    };
    (dbits << 8) + LOG2_FRAC[idx as usize] as u32
}

/// Restores a packed 8-bit decorrelation weight back to fixed-point (`-1024..=1024`).
#[inline]
pub fn restore_weight(raw: i8) -> i32 {
    let mut r = (raw as i32) * 8;
    if r > 0 {
        r += (r + 64) >> 7;
    }
    r
}

/// Per-channel adaptive entropy state.
#[derive(Clone, Copy, Default)]
pub struct ChannelEntropy {
    pub median: [u32; 3],
    pub slow_level: u32,
    pub error_limit: u32,
}

impl ChannelEntropy {
    #[inline(always)]
    fn med(&self, idx: usize) -> u32 {
        (self.median[idx] >> 4) + 1
    }

    #[inline(always)]
    fn inc_med0(&mut self) {
        let step = ((self.median[0] as u64 + 128) / 128) * 5;
        self.median[0] = self.median[0].wrapping_add(step as u32);
    }

    #[inline(always)]
    fn dec_med0(&mut self) {
        let step = ((self.median[0] as u64 + 126) / 128) * 2;
        self.median[0] = self.median[0].wrapping_sub(step as u32);
    }

    #[inline(always)]
    fn inc_med1(&mut self) {
        let step = ((self.median[1] as u64 + 64) / 64) * 5;
        self.median[1] = self.median[1].wrapping_add(step as u32);
    }

    #[inline(always)]
    fn dec_med1(&mut self) {
        let step = ((self.median[1] as u64 + 62) / 64) * 2;
        self.median[1] = self.median[1].wrapping_sub(step as u32);
    }

    #[inline(always)]
    fn inc_med2(&mut self) {
        let step = ((self.median[2] as u64 + 32) / 32) * 5;
        self.median[2] = self.median[2].wrapping_add(step as u32);
    }

    #[inline(always)]
    fn dec_med2(&mut self) {
        let step = ((self.median[2] as u64 + 30) / 32) * 2;
        self.median[2] = self.median[2].wrapping_sub(step as u32);
    }
}

/// Block-level entropy decoder state.
#[derive(Clone, Copy, Default)]
pub struct EntropyState {
    pub ch: [ChannelEntropy; 2],
    pub bitrate_acc: [u32; 2],
    pub bitrate_delta: [u32; 2],
    pub holding_one: u32,
    pub holding_zero: bool,
    pub zeros_acc: u32,
}

impl EntropyState {
    /// Parses `ID_ENTROPY_VARS` metadata (6 bytes for mono data, 12 bytes for stereo).
    pub fn parse_vars(&mut self, data: &[u8], mono_data: bool) -> bool {
        let expected = if mono_data { 6 } else { 12 };
        if data.len() != expected {
            return false;
        }
        for i in 0..3 {
            let v = u16::from_le_bytes([data[i * 2], data[i * 2 + 1]]) as i32;
            self.ch[0].median[i] = exp2s(v) as u32;
        }
        if !mono_data {
            for i in 0..3 {
                let v = u16::from_le_bytes([data[6 + i * 2], data[6 + i * 2 + 1]]) as i32;
                self.ch[1].median[i] = exp2s(v) as u32;
            }
        }
        true
    }

    /// Parses `ID_HYBRID_PROFILE` metadata.
    pub fn parse_hybrid_profile(&mut self, data: &[u8], flags: u32, mono_data: bool) -> bool {
        let mut pos = 0usize;
        let step = if mono_data { 2 } else { 4 };

        if (flags & HYBRID_BITRATE) != 0 {
            if pos + step > data.len() {
                return false;
            }
            self.ch[0].slow_level =
                exp2s(u16::from_le_bytes([data[pos], data[pos + 1]]) as i32) as u32;
            pos += 2;
            if !mono_data {
                self.ch[1].slow_level =
                    exp2s(u16::from_le_bytes([data[pos], data[pos + 1]]) as i32) as u32;
                pos += 2;
            }
        }

        if pos + step > data.len() {
            return false;
        }
        self.bitrate_acc[0] = (u16::from_le_bytes([data[pos], data[pos + 1]]) as u32) << 16;
        pos += 2;
        if !mono_data {
            self.bitrate_acc[1] = (u16::from_le_bytes([data[pos], data[pos + 1]]) as u32) << 16;
            pos += 2;
        }

        if pos < data.len() {
            if pos + step != data.len() {
                return false;
            }
            self.bitrate_delta[0] =
                exp2s(i16::from_le_bytes([data[pos], data[pos + 1]]) as i32) as u32;
            pos += 2;
            if !mono_data {
                self.bitrate_delta[1] =
                    exp2s(i16::from_le_bytes([data[pos], data[pos + 1]]) as i32) as u32;
            }
        } else {
            self.bitrate_delta = [0, 0];
        }
        true
    }

    /// Updates hybrid `error_limit` for channel 0 (and channel 1 when stereo).
    #[inline]
    fn update_error_limit(&mut self, flags: u32, mono_data: bool) {
        self.bitrate_acc[0] = self.bitrate_acc[0].wrapping_add(self.bitrate_delta[0]);
        let mut bitrate0 = (self.bitrate_acc[0] >> 16) as i32;

        if mono_data {
            if (flags & HYBRID_BITRATE) != 0 {
                let slow0 = (self.ch[0].slow_level.wrapping_add(128) >> 8) as i32;
                self.ch[0].error_limit = if slow0 - bitrate0 > -0x100 {
                    exp2s(slow0 - bitrate0 + 0x100) as u32
                } else {
                    0
                };
            } else {
                self.ch[0].error_limit = exp2s(bitrate0) as u32;
            }
        } else {
            self.bitrate_acc[1] = self.bitrate_acc[1].wrapping_add(self.bitrate_delta[1]);
            let mut bitrate1 = (self.bitrate_acc[1] >> 16) as i32;

            if (flags & HYBRID_BITRATE) != 0 {
                let slow0 = (self.ch[0].slow_level.wrapping_add(128) >> 8) as i32;
                let slow1 = (self.ch[1].slow_level.wrapping_add(128) >> 8) as i32;

                if (flags & HYBRID_BALANCE) != 0 {
                    let balance = (slow1 - slow0 + bitrate1 + 1) >> 1;
                    if balance > bitrate0 {
                        bitrate1 = bitrate0 * 2;
                        bitrate0 = 0;
                    } else if -balance > bitrate0 {
                        bitrate0 *= 2;
                        bitrate1 = 0;
                    } else {
                        bitrate1 = bitrate0 + balance;
                        bitrate0 -= balance;
                    }
                }

                self.ch[0].error_limit = if slow0 - bitrate0 > -0x100 {
                    exp2s(slow0 - bitrate0 + 0x100) as u32
                } else {
                    0
                };
                self.ch[1].error_limit = if slow1 - bitrate1 > -0x100 {
                    exp2s(slow1 - bitrate1 + 0x100) as u32
                } else {
                    0
                };
            } else {
                self.ch[0].error_limit = exp2s(bitrate0) as u32;
                self.ch[1].error_limit = exp2s(bitrate1) as u32;
            }
        }
    }

    /// Reads one unary `ones_count` with `MAX_UNARY_ONES` escaping.
    #[inline(always)]
    fn read_ones_count(bs: &mut LsbBits<'_>) -> Option<u32> {
        let ones = read_unary_ones(bs, MAX_UNARY_ONES + 1)?;
        if ones == MAX_UNARY_ONES {
            let extra = read_escaped_count(bs)?;
            Some(MAX_UNARY_ONES.wrapping_add(extra))
        } else {
            Some(ones)
        }
    }

    /// Decodes a single residual sample (handles both lossless and hybrid-lossy modes).
    #[inline]
    fn decode_one(
        &mut self,
        bs: &mut LsbBits<'_>,
        chan: usize,
        flags: u32,
        mono_data: bool,
    ) -> Option<i32> {
        // Zero-run check when both channel medians have collapsed below 2.
        if self.ch[0].median[0] < 2
            && !self.holding_zero
            && self.holding_one == 0
            && self.ch[1].median[0] < 2
        {
            if self.zeros_acc > 0 {
                self.zeros_acc -= 1;
                if self.zeros_acc > 0 {
                    let sl = self.ch[chan].slow_level;
                    self.ch[chan].slow_level = sl.wrapping_sub(sl.wrapping_add(128) >> 8);
                    return Some(0);
                }
            } else {
                let run = read_escaped_count(bs)?;
                self.zeros_acc = run;
                if self.zeros_acc > 0 {
                    let sl = self.ch[chan].slow_level;
                    self.ch[chan].slow_level = sl.wrapping_sub(sl.wrapping_add(128) >> 8);
                    self.ch[0].median = [0; 3];
                    self.ch[1].median = [0; 3];
                    return Some(0);
                }
            }
        }

        let ones_count = if self.holding_zero {
            self.holding_zero = false;
            0
        } else {
            let raw_ones = Self::read_ones_count(bs)?;
            let prev_one = self.holding_one;
            self.holding_one = raw_ones & 1;
            self.holding_zero = self.holding_one == 0;
            (raw_ones >> 1).wrapping_add(prev_one)
        };

        if (flags & HYBRID_FLAG) != 0 && chan == 0 {
            self.update_error_limit(flags, mono_data);
        }

        let c = &mut self.ch[chan];
        let (mut low, mut high) = if ones_count == 0 {
            let h = c.med(0) - 1;
            c.dec_med0();
            (0u32, h)
        } else {
            let mut l = c.med(0);
            c.inc_med0();
            if ones_count == 1 {
                let h = l.wrapping_add(c.med(1) - 1);
                c.dec_med1();
                (l, h)
            } else {
                l = l.wrapping_add(c.med(1));
                c.inc_med1();
                if ones_count == 2 {
                    let h = l.wrapping_add(c.med(2) - 1);
                    c.dec_med2();
                    (l, h)
                } else {
                    l = l.wrapping_add((ones_count - 2).wrapping_mul(c.med(2)));
                    let h = l.wrapping_add(c.med(2) - 1);
                    c.inc_med2();
                    (l, h)
                }
            }
        };

        low &= 0x7fff_ffff;
        high &= 0x7fff_ffff;
        if low > high {
            high = low;
        }

        let mid = if c.error_limit == 0 {
            bs.truncated_binary(u64::from(high - low) + 1).wrapping_add(low)
        } else {
            let mut m = (high + low + 1) >> 1;
            while high - low > c.error_limit {
                if bs.read(1) != 0 {
                    low = m;
                } else {
                    high = m - 1;
                }
                m = (high + low + 1) >> 1;
            }
            m
        };

        let sign = bs.read(1);
        if (flags & HYBRID_BITRATE) != 0 {
            c.slow_level = c.slow_level.wrapping_sub(c.slow_level.wrapping_add(128) >> 8);
            c.slow_level = c.slow_level.wrapping_add(log2_u32(mid));
        }

        Some(if sign != 0 { !(mid as i32) } else { mid as i32 })
    }

    /// Decodes `out.len()` lossless samples (interleaved stereo when `!mono_data`).
    pub fn decode_lossless(
        &mut self,
        bs: &mut LsbBits<'_>,
        out: &mut [i32],
        mono_data: bool,
    ) -> bool {
        let total = out.len();
        let mut idx = 0usize;

        while idx < total {
            let chan = if mono_data { 0 } else { idx & 1 };

            if self.holding_zero {
                self.holding_zero = false;
                let c = &mut self.ch[chan];
                let val = bs.truncated_binary(u64::from(c.med(0) - 1) + 1);
                c.dec_med0();
                let sign = bs.read(1);
                out[idx] = if sign != 0 { !(val as i32) } else { val as i32 };
                idx += 1;
                if idx == total {
                    break;
                }
            }

            let chan = if mono_data { 0 } else { idx & 1 };

            if self.ch[0].median[0] < 2 && self.holding_one == 0 && self.ch[1].median[0] < 2 {
                if self.zeros_acc > 0 {
                    self.zeros_acc -= 1;
                    if self.zeros_acc > 0 {
                        out[idx] = 0;
                        idx += 1;
                        continue;
                    }
                } else {
                    let Some(run) = read_escaped_count(bs) else {
                        return false;
                    };
                    self.zeros_acc = run;
                    if self.zeros_acc > 0 {
                        self.ch[0].median = [0; 3];
                        self.ch[1].median = [0; 3];
                        out[idx] = 0;
                        idx += 1;
                        continue;
                    }
                }
            }

            let Some(raw_ones) = Self::read_ones_count(bs) else {
                return false;
            };
            let prev_one = self.holding_one;
            self.holding_one = raw_ones & 1;
            self.holding_zero = self.holding_one == 0;
            let ones_count = (raw_ones >> 1).wrapping_add(prev_one);

            let c = &mut self.ch[chan];
            let (mut low, mut high) = if ones_count == 0 {
                let h = c.med(0) - 1;
                c.dec_med0();
                (0u32, h)
            } else {
                let mut l = c.med(0);
                c.inc_med0();
                if ones_count == 1 {
                    let h = l.wrapping_add(c.med(1) - 1);
                    c.dec_med1();
                    (l, h)
                } else {
                    l = l.wrapping_add(c.med(1));
                    c.inc_med1();
                    if ones_count == 2 {
                        let h = l.wrapping_add(c.med(2) - 1);
                        c.dec_med2();
                        (l, h)
                    } else {
                        l = l.wrapping_add((ones_count - 2).wrapping_mul(c.med(2)));
                        let h = l.wrapping_add(c.med(2) - 1);
                        c.inc_med2();
                        (l, h)
                    }
                }
            };

            low &= 0x7fff_ffff;
            high &= 0x7fff_ffff;
            if low > high {
                high = low;
            }
            let val = low.wrapping_add(bs.truncated_binary(u64::from(high - low) + 1));
            let sign = bs.read(1);
            out[idx] = if sign != 0 { !(val as i32) } else { val as i32 };
            idx += 1;
        }
        true
    }

    /// Decodes `out.len()` hybrid-lossy samples (interleaved stereo when `!mono_data`).
    pub fn decode_hybrid(
        &mut self,
        bs: &mut LsbBits<'_>,
        out: &mut [i32],
        flags: u32,
        mono_data: bool,
    ) -> bool {
        for (idx, slot) in out.iter_mut().enumerate() {
            let chan = if mono_data { 0 } else { idx & 1 };
            let Some(v) = self.decode_one(bs, chan, flags, mono_data) else {
                return false;
            };
            *slot = v;
        }
        true
    }
}
