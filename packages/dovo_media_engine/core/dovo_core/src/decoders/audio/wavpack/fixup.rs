//! Post-decorrelation sample reconstruction: extended 32-bit integers, IEEE-754 float32,
//! hybrid clipping, post-decode shifts, and float normalization.

use super::bits::WvBits;
use super::{BYTES_STORED_MASK, FLOAT_DATA, HYBRID_FLAG, INT32_DATA, SHIFT_LSB, SHIFT_MASK};

pub const FLOAT_SHIFT_ONES: u8 = 0x01;
pub const FLOAT_SHIFT_SAME: u8 = 0x02;
pub const FLOAT_SHIFT_SENT: u8 = 0x04;
pub const FLOAT_ZEROS_SENT: u8 = 0x08;
pub const FLOAT_NEG_ZEROS: u8 = 0x10;

/// Metadata from `ID_INT32_INFO`.
#[derive(Clone, Copy, Default)]
pub struct Int32Info {
    pub sent_bits: u8,
    pub zeros: u8,
    pub ones: u8,
    pub dups: u8,
}

impl Int32Info {
    pub fn parse(data: &[u8]) -> Option<Self> {
        if data.len() != 4 {
            return None;
        }
        Some(Self {
            sent_bits: data[0],
            zeros: data[1],
            ones: data[2],
            dups: data[3],
        })
    }
}

/// Metadata from `ID_FLOAT_INFO`.
#[derive(Clone, Copy, Default)]
pub struct FloatInfo {
    pub flags: u8,
    pub shift: u8,
    pub max_exp: u8,
    pub norm_exp: u8,
}

impl FloatInfo {
    pub fn parse(data: &[u8]) -> Option<Self> {
        if data.len() != 4 {
            return None;
        }
        Some(Self {
            flags: data[0],
            shift: data[1],
            max_exp: data[2],
            norm_exp: data[3],
        })
    }
}

/// Extended bitstream (`ID_WVX_BITSTREAM` or `ID_WVX_NEW_BITSTREAM`) state.
pub struct WvxStream<'a> {
    pub bits: WvBits<'a>,
    pub expected_crc: u32,
    pub int32_max_width: u32,
    pub float_min_shifted_zeros: u32,
    pub float_max_shifted_ones: u32,
}

impl<'a> WvxStream<'a> {
    pub fn parse(data: &'a [u8], is_new: bool, is_float: bool) -> Option<Self> {
        if data.len() <= 4 || (data.len() & 1) != 0 {
            return None;
        }
        let expected_crc = u32::from_le_bytes([data[0], data[1], data[2], data[3]]);
        let mut bits = WvBits::new(&data[4..]);
        let mut int32_max_width = 0u32;
        let mut float_min_shifted_zeros = 0u32;
        let mut float_max_shifted_ones = 0u32;

        if is_new {
            if is_float {
                float_min_shifted_zeros = bits.read_bits(5) & 0x1f;
                float_max_shifted_ones = bits.read_bits(5) & 0x1f;
            } else {
                int32_max_width = bits.read_bits(5) & 0x1f;
            }
        }
        Some(Self {
            bits,
            expected_crc,
            int32_max_width,
            float_min_shifted_zeros,
            float_max_shifted_ones,
        })
    }
}

/// Applies `INT32_INFO`, `WVX_BITSTREAM`, hybrid clipping, and post-decode shifts to integer PCM.
/// Returns `false` if an extended bitstream CRC mismatch occurs.
pub fn fixup_int_samples(
    samples: &mut [i32],
    flags: u32,
    int32_info: Option<Int32Info>,
    mut wvx: Option<WvxStream<'_>>,
) -> bool {
    let lossy = (flags & HYBRID_FLAG) != 0;
    let mut shift = ((flags & SHIFT_MASK) >> SHIFT_LSB) as u32;

    if (flags & INT32_DATA) != 0 {
        let info = int32_info.unwrap_or_default();
        let sent_bits = (info.sent_bits & 0x1f) as u32;
        let mut zeros = (info.zeros & 0x1f) as u32;
        let mut ones = (info.ones & 0x1f) as u32;
        let mut dups = (info.dups & 0x1f) as u32;

        if let Some(ref mut ext) = wvx {
            let max_width = ext.int32_max_width;
            let mut crc_x = 0xffff_ffffu32;

            for s in samples.iter_mut() {
                if sent_bits > 0 {
                    if max_width > 0 {
                        let pvalue = if *s < 0 { !*s } else { *s } as u32;
                        let width = (32 - pvalue.leading_zeros()) + sent_bits;
                        let mut bits_to_read = sent_bits;
                        if width <= max_width {
                            let data = ext.bits.read_bits(bits_to_read);
                            *s = ((*s as u32).wrapping_shl(bits_to_read) | data) as i32;
                        } else if width - max_width < bits_to_read {
                            bits_to_read -= width - max_width;
                            let data = ext.bits.read_bits(bits_to_read);
                            let combined = (*s as u32).wrapping_shl(bits_to_read) | data;
                            *s = combined.wrapping_shl(sent_bits - bits_to_read) as i32;
                        } else {
                            *s = (*s as u32).wrapping_shl(sent_bits) as i32;
                        }
                    } else {
                        let data = ext.bits.read_bits(sent_bits);
                        *s = ((*s as u32).wrapping_shl(sent_bits) | data) as i32;
                    }
                }

                if zeros > 0 {
                    *s = (*s as u32).wrapping_shl(zeros) as i32;
                } else if ones > 0 {
                    *s = ((*s).wrapping_add(1) as u32).wrapping_shl(ones).wrapping_sub(1) as i32;
                } else if dups > 0 {
                    let lsb = *s & 1;
                    *s = ((*s).wrapping_add(lsb) as u32)
                        .wrapping_shl(dups)
                        .wrapping_sub(lsb as u32) as i32;
                }

                let v = *s as u32;
                crc_x = crc_x
                    .wrapping_mul(9)
                    .wrapping_add((v & 0xffff).wrapping_mul(3))
                    .wrapping_add((v >> 16) & 0xffff);
            }

            if crc_x != ext.expected_crc {
                return false;
            }
        } else if sent_bits == 0 && (zeros + ones + dups) > 0 {
            while lossy && (flags & BYTES_STORED_MASK) == 3 && shift < 8 {
                if zeros > 0 {
                    zeros -= 1;
                } else if ones > 0 {
                    ones -= 1;
                } else if dups > 0 {
                    dups -= 1;
                } else {
                    break;
                }
                shift += 1;
            }

            for s in samples.iter_mut() {
                if zeros > 0 {
                    *s = (*s as u32).wrapping_shl(zeros) as i32;
                } else if ones > 0 {
                    *s = ((*s).wrapping_add(1) as u32).wrapping_shl(ones).wrapping_sub(1) as i32;
                } else if dups > 0 {
                    let lsb = *s & 1;
                    *s = ((*s).wrapping_add(lsb) as u32)
                        .wrapping_shl(dups)
                        .wrapping_sub(lsb as u32) as i32;
                }
            }
        } else {
            shift = shift.wrapping_add(zeros + sent_bits + ones + dups);
        }
    }

    shift &= 0x1f;

    if lossy {
        let (min_val, max_val): (i32, i32) = match flags & BYTES_STORED_MASK {
            0 => (-128 >> shift, 127 >> shift),
            1 => (-32_768 >> shift, 32_767 >> shift),
            2 => (-8_388_608 >> shift, 8_388_607 >> shift),
            _ => (i32::MIN >> shift, i32::MAX >> shift),
        };
        let min_shifted = (min_val as u32).wrapping_shl(shift) as i32;
        let max_shifted = (max_val as u32).wrapping_shl(shift) as i32;

        for s in samples.iter_mut() {
            if *s < min_val {
                *s = min_shifted;
            } else if *s > max_val {
                *s = max_shifted;
            } else {
                *s = (*s as u32).wrapping_shl(shift) as i32;
            }
        }
    } else if shift > 0 {
        for s in samples.iter_mut() {
            *s = (*s as u32).wrapping_shl(shift) as i32;
        }
    }

    true
}

/// Reconstructs IEEE-754 `f32` samples from integer decorrelator output plus optional `WVX` data.
///
/// The resulting bit patterns are written back into `samples` as `u32 as i32`, then converted
/// cleanly to `f32` via `f32::from_bits`. Returns `false` on `crc_x` mismatch.
pub fn fixup_float_samples(
    samples: &mut [i32],
    float_info: FloatInfo,
    mut wvx: Option<WvxStream<'_>>,
) -> bool {
    let fshift = (float_info.shift & 0x1f) as u32;
    let fflags = float_info.flags;

    if let Some(ref mut ext) = wvx {
        let min_shifted_zeros = ext.float_min_shifted_zeros;
        let max_shifted_ones = ext.float_max_shifted_ones;
        let mut crc_x = 0xffff_ffffu32;

        for slot in samples.iter_mut() {
            let mut exp = float_info.max_exp as u32;
            let mut out_bits = 0u32;

            if *slot == 0 {
                if (fflags & FLOAT_ZEROS_SENT) != 0 {
                    if ext.bits.read_bit() != 0 {
                        let mant = ext.bits.read_bits(23);
                        let e = if exp >= 25 { ext.bits.read_bits(8) } else { 0 };
                        let sign = ext.bits.read_bit();
                        out_bits = (sign << 31) | ((e & 0xff) << 23) | (mant & 0x7f_ffff);
                    } else if (fflags & FLOAT_NEG_ZEROS) != 0 {
                        let sign = ext.bits.read_bit();
                        out_bits = sign << 31;
                    }
                }
            } else {
                let mut val = (*slot as u32).wrapping_shl(fshift) as i32;
                let mut sign = 0u32;
                if val < 0 {
                    val = val.wrapping_neg();
                    sign = 1;
                }
                let mut uval = val as u32;

                if uval == 0x0100_0000 {
                    let mant = if ext.bits.read_bit() != 0 {
                        ext.bits.read_bits(23)
                    } else {
                        0
                    };
                    out_bits = (sign << 31) | (255u32 << 23) | (mant & 0x7f_ffff);
                } else {
                    let mut shift_count = 0u32;
                    if exp != 0 {
                        while (uval & 0x0080_0000) == 0 && exp > 1 {
                            exp -= 1;
                            shift_count += 1;
                            uval = uval.wrapping_shl(1);
                        }
                        if (uval & 0x0080_0000) == 0 && exp == 1 {
                            exp = 0;
                        }
                    }

                    shift_count &= 0x1f;
                    if shift_count != 0 {
                        if (fflags & FLOAT_SHIFT_ONES) != 0
                            || ((fflags & FLOAT_SHIFT_SAME) != 0 && ext.bits.read_bit() != 0)
                        {
                            uval |= (1u32 << shift_count) - 1;
                        } else if (fflags & FLOAT_SHIFT_SENT) != 0 {
                            let mask = (1u32 << shift_count) - 1;
                            let mut num_zeros = 0u32;
                            if max_shifted_ones > 0 && shift_count > max_shifted_ones {
                                num_zeros = shift_count - max_shifted_ones;
                            }
                            if min_shifted_zeros > num_zeros {
                                num_zeros = min_shifted_zeros.min(shift_count);
                            }
                            let read_n = shift_count - num_zeros;
                            if read_n > 0 {
                                let extra = ext.bits.read_bits(read_n);
                                uval |= (extra.wrapping_shl(num_zeros)) & mask;
                            }
                        }
                    }

                    out_bits = (sign << 31) | ((exp & 0xff) << 23) | (uval & 0x7f_ffff);
                }
            }

            let mant = out_bits & 0x7f_ffff;
            let e = (out_bits >> 23) & 0xff;
            let sign = out_bits >> 31;
            crc_x = crc_x
                .wrapping_mul(27)
                .wrapping_add(mant.wrapping_mul(9))
                .wrapping_add(e.wrapping_mul(3))
                .wrapping_add(sign);
            *slot = out_bits as i32;
        }

        if crc_x != ext.expected_crc {
            return false;
        }
    } else {
        for slot in samples.iter_mut() {
            let mut exp = float_info.max_exp as u32;
            let mut out_bits = 0u32;

            if *slot != 0 {
                let mut val = (*slot as u32).wrapping_shl(fshift) as i32;
                let mut sign = 0u32;
                if val < 0 {
                    val = val.wrapping_neg();
                    sign = 1;
                }
                let mut uval = val as u32;

                if uval >= 0x0100_0000 {
                    while (uval & 0x0f00_0000) != 0 {
                        uval >>= 1;
                        exp = exp.saturating_add(1).min(255);
                    }
                } else if exp != 0 {
                    let mut shift_count = 0u32;
                    while (uval & 0x0080_0000) == 0 && exp > 1 {
                        exp -= 1;
                        shift_count += 1;
                        uval = uval.wrapping_shl(1);
                    }
                    if (uval & 0x0080_0000) == 0 && exp == 1 {
                        exp = 0;
                    }
                    shift_count &= 0x1f;
                    if shift_count != 0 && (fflags & FLOAT_SHIFT_ONES) != 0 {
                        uval |= (1u32 << shift_count) - 1;
                    }
                }

                out_bits = (sign << 31) | ((exp & 0xff) << 23) | (uval & 0x7f_ffff);
            }

            *slot = out_bits as i32;
        }
    }

    // Normalize non-unity float reference levels (e.g. Adobe ±32768 float) to ±1.0.
    if float_info.norm_exp != 0 && float_info.norm_exp != 127 {
        let delta_exp = 127i32 - float_info.norm_exp as i32;
        for slot in samples.iter_mut() {
            let bits = *slot as u32;
            let exp = ((bits >> 23) & 0xff) as i32;
            if exp == 0 || exp + delta_exp <= 0 {
                *slot = 0;
            } else if exp == 255 || exp + delta_exp >= 255 {
                let sign = bits & 0x8000_0000;
                *slot = (sign | (255u32 << 23)) as i32;
            } else {
                let new_exp = ((exp + delta_exp) as u32) << 23;
                *slot = ((bits & 0x807f_ffff) | new_exp) as i32;
            }
        }
    }

    true
}

/// Converts decoded integer or float sample words to normalized `f32` PCM.
#[inline]
pub fn sample_to_f32(raw: i32, flags: u32, int_scale: f32) -> f32 {
    if (flags & FLOAT_DATA) != 0 {
        let v = f32::from_bits(raw as u32);
        if v.is_finite() { v } else { 0.0 }
    } else {
        (raw as f32) * int_scale
    }
}

/// Scale factor converting right-justified integer PCM of `bytes_per_sample` (1..=4) to `[-1.0, 1.0)`.
#[inline]
pub fn int_pcm_scale(flags: u32) -> f32 {
    match flags & BYTES_STORED_MASK {
        0 => 1.0 / 128.0,
        1 => 1.0 / 32_768.0,
        2 => 1.0 / 8_388_608.0,
        _ => 1.0 / 2_147_483_648.0,
    }
}
