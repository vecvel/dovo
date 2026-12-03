//! VC-3 (DNxHD and DNxHR, SMPTE ST 2019-1) intra-only DCT video decoder.
//!
//! Supports 4:2:2 and 4:4:4 (Y'CbCr or GBR) pictures at 8, 10, and 12 bits, including
//! interlaced two-field frames and macroblock-adaptive frame/field coding.

use crate::decoders::audio::bits::{MsbBits, Vlc};
use crate::decoders::video::FieldOrder;
use crate::io;

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};
use super::idct::ClassicIdct;
use super::tables::{
    VC3_PROFILES, vc3_ac_bits, vc3_ac_codes, vc3_ac_info, vc3_chroma_weight, vc3_dc_bits,
    vc3_dc_codes, vc3_luma_weight, vc3_run, vc3_run_bits, vc3_run_codes,
};

const ZIGZAG: [usize; 64] = {
    let mut order = [0usize; 64];
    let mut k = 0;
    let mut d: usize = 0;
    while d < 15 {
        let lo = d.saturating_sub(7);
        let hi = if d < 7 { d } else { 7 };
        if d & 1 == 0 {
            let mut i = hi + 1;
            while i > lo {
                i -= 1;
                order[k] = i * 8 + (d - i);
                k += 1;
            }
        } else {
            let mut i = lo;
            while i <= hi {
                order[k] = i * 8 + (d - i);
                k += 1;
                i += 1;
            }
        }
        d += 1;
    }
    order
};

struct Vc3Profile {
    id: i32,
    width: usize,
    unit_size: usize,
    depth: u8,
    end_of_block: usize,
    luma_weights: &'static [u8],
    chroma_weights: &'static [u8],
    dc: Vlc,
    ac: Vlc,
    ac_info: &'static [u8],
    run: Vlc,
    runs: &'static [u8],
}

struct CodingUnitHeader {
    width: usize,
    height: usize,
    depth: u8,
    layout: FrameLayout,
    interlaced: bool,
    field: usize,
    adaptive_interlace: bool,
    mb_rows: usize,
    row_offsets: Vec<usize>,
    data_start: usize,
    aspect: (u32, u32),
    four_four_four: bool,
}

/// Software decoder for SMPTE VC-3 (DNxHD / DNxHR) video streams.
pub struct Vc3Decoder {
    profile: Option<Vc3Profile>,
}

impl Vc3Decoder {
    pub fn new(_config: &ClassicVideoConfig) -> Option<Self> {
        Some(Self { profile: None })
    }

    fn make_profile(id: i32) -> Option<Vc3Profile> {
        let row = VC3_PROFILES.iter().find(|r| r.id == id)?;
        let dc_codes: Vec<u32> = vc3_dc_codes(row.dc_set).iter().map(|&c| c as u32).collect();
        let ac_codes: Vec<u32> = vc3_ac_codes(row.ac_set).iter().map(|&c| c as u32).collect();
        let run_codes: Vec<u32> = vc3_run_codes(row.run_code_set)
            .iter()
            .map(|&c| c as u32)
            .collect();
        let chroma_weights = if row.chroma_weight_set < 0 {
            vc3_luma_weight(-row.chroma_weight_set)
        } else {
            vc3_chroma_weight(row.chroma_weight_set)
        };
        Some(Vc3Profile {
            id,
            width: row.width,
            unit_size: row.unit_size,
            depth: row.depth,
            end_of_block: row.end_of_block as usize,
            luma_weights: vc3_luma_weight(row.luma_weight_set),
            chroma_weights,
            dc: Vlc::from_codes(&dc_codes, vc3_dc_bits(row.dc_set), None, 7),
            ac: Vlc::from_codes(&ac_codes, vc3_ac_bits(row.ac_set), None, 9),
            ac_info: vc3_ac_info(row.ac_set),
            run: Vlc::from_codes(&run_codes, vc3_run_bits(row.run_code_set), None, 9),
            runs: vc3_run(row.run_set),
        })
    }

    fn header(&mut self, b: &[u8], at: usize) -> Option<CodingUnitHeader> {
        if b.len().saturating_sub(at) < 0x280 {
            return None;
        }
        let slice = &b[at..];
        let p0 = slice[0];
        let p1 = slice[1];
        let p4 = slice[4];
        let data_start = if p0 == 0 && p1 == 0 && slice[2] == 2 && slice[3] == 0x80 && (p4 == 1 || p4 == 2) {
            0x280usize
        } else if p0 == 0 && p1 == 0 && p4 == 3 {
            let ds = io::u16_be(slice, 2) as usize;
            if !(0x280..=0x2170).contains(&ds) || (ds & 3) != 0 {
                return None;
            }
            ds
        } else {
            return None;
        };

        let interlaced = (slice[5] & 2) != 0;
        let field = (slice[5] & 1) as usize;
        let adaptive_interlace = ((slice[6] >> 5) & 1) != 0;
        let mut height = io::u16_be(slice, 0x18) as usize;
        let mut width = io::u16_be(slice, 0x1A) as usize;
        let depth: u8 = match slice[0x21] >> 5 {
            1 => 8,
            2 => 10,
            3 => 12,
            _ => return None,
        };
        let id = io::u32_be(slice, 0x28) as i32;
        if self.profile.as_ref().is_none_or(|p| p.id != id) {
            self.profile = Self::make_profile(id);
        }
        let p = self.profile.as_ref()?;
        if p.depth != 0 && p.depth != depth {
            return None;
        }
        let act = (slice[0x2C] & 1) != 0;
        let four_four_four = ((slice[0x2C] >> 6) & 1) != 0;
        if four_four_four && depth == 8 {
            return None;
        }
        let mut aspect = (1u32, 1u32);
        if p.width != 0 && width != p.width {
            aspect = (p.width as u32, width as u32);
            width = p.width;
        }
        let mb_rows = io::u16_be(slice, 0x16C) as usize;
        if interlaced && ((height + 15) >> 4) == mb_rows {
            height <<= 1;
        }
        if width == 0
            || height == 0
            || width > 8192
            || height > 8192
            || mb_rows == 0
            || (data_start <= 0x280 && mb_rows > 68)
            || (mb_rows << usize::from(interlaced)) > ((height + 15) >> 4)
            || slice.len() < data_start
            || 0x170 + 4 * mb_rows > data_start
        {
            return None;
        }
        let payload_len = slice.len() - data_start;
        let mut row_offsets = Vec::with_capacity(mb_rows);
        for i in 0..mb_rows {
            let o = io::u32_be(slice, 0x170 + 4 * i) as usize;
            if o > payload_len {
                return None;
            }
            row_offsets.push(o);
        }
        let layout = if four_four_four {
            if act {
                FrameLayout::Yuv {
                    shift_x: 0,
                    shift_y: 0,
                }
            } else {
                FrameLayout::Gbr
            }
        } else {
            FrameLayout::Yuv {
                shift_x: 1,
                shift_y: 0,
            }
        };
        Some(CodingUnitHeader {
            width,
            height,
            depth,
            layout,
            interlaced,
            field,
            adaptive_interlace,
            mb_rows,
            row_offsets,
            data_start: at + data_start,
            aspect,
            four_four_four,
        })
    }

    fn decode_unit(&self, b: &[u8], h: &CodingUnitHeader, out: &mut DecodedFrame) -> bool {
        let Some(p) = self.profile.as_ref() else {
            return false;
        };
        let blocks = if h.four_four_four { 12usize } else { 8usize };
        let wide = h.four_four_four || (p.id == 1271 && h.depth == 10);
        let (index_bits, bias, shift, dc_shift): (usize, i32, u32, u32) = match (h.depth, wide) {
            (8, _) => (4, 32, 6, 0),
            (10, false) => (6, 8, 4, 0),
            (10, true) => (6, 32, 6, 0),
            (12, false) => (6, 8, 4, 2),
            _ => (6, 32, 4, 2),
        };
        let max_value = (1i32 << h.depth) - 1;
        let mb_columns = (h.width + 15) >> 4;
        let mut coefficients = vec![0i32; blocks * 64];
        let mut pixels = [0i32; 64];
        let mut luma_scale = [0i32; 64];
        let mut chroma_scale = [0i32; 64];

        let plane_widths = [out.plane_width(0), out.plane_width(1), out.plane_width(2)];
        let plane_heights = [out.plane_height(0), out.plane_height(1), out.plane_height(2)];

        for row in 0..h.mb_rows {
            let start = h.data_start + h.row_offsets[row];
            if start > b.len() {
                return false;
            }
            let mut r = MsbBits::new(&b[start..]);
            let mut last_dc = [1i32 << (h.depth + 2); 3];
            let mut last_scale = -1i32;

            for column in 0..mb_columns {
                let (mb_interlaced, scale) = if h.adaptive_interlace {
                    (r.bit(), r.read(10) as i32)
                } else {
                    (false, r.read(11) as i32)
                };
                let _ = r.bit(); // adaptive colour transform flag
                if scale != last_scale {
                    for i in 0..64 {
                        luma_scale[i] = scale * p.luma_weights[i] as i32;
                        chroma_scale[i] = scale * p.chroma_weights[i] as i32;
                    }
                    last_scale = scale;
                }
                coefficients.fill(0);

                for n in 0..blocks {
                    let component = if h.four_four_four {
                        (n >> 1) % 3
                    } else if (n & 2) != 0 {
                        1 + (n & 1)
                    } else {
                        0
                    };
                    let scales = if component == 0 {
                        &luma_scale
                    } else {
                        &chroma_scale
                    };
                    let weights = if component == 0 {
                        p.luma_weights
                    } else {
                        p.chroma_weights
                    };

                    let size = p.dc.read(&mut r);
                    if size < 0 {
                        return false;
                    }
                    let size = size as usize;
                    if size > 0 {
                        let mut v = r.read(size) as i32;
                        if v < (1 << (size - 1)) {
                            v -= (1 << size) - 1;
                        }
                        last_dc[component] = last_dc[component].wrapping_add(v << dc_shift);
                    }
                    coefficients[n * 64] = last_dc[component];

                    let mut i = 0usize;
                    loop {
                        let index = p.ac.read(&mut r);
                        if index < 0 {
                            return false;
                        }
                        let index = index as usize;
                        if index == p.end_of_block {
                            break;
                        }
                        if 2 * index + 1 >= p.ac_info.len() {
                            return false;
                        }
                        let mut level = p.ac_info[2 * index] as i32;
                        let flags = p.ac_info[2 * index + 1];
                        let negative = r.bit();
                        if (flags & 1) != 0 {
                            level += (r.read(index_bits) as i32) << 7;
                        }
                        if (flags & 2) != 0 {
                            let run_idx = p.run.read(&mut r);
                            if run_idx < 0 || run_idx as usize >= p.runs.len() {
                                return false;
                            }
                            i += p.runs[run_idx as usize] as usize;
                        }
                        i += 1;
                        if i > 63 || r.bits_left() < 0 {
                            return false;
                        }
                        level = level * scales[i] + (scales[i] >> 1);
                        if bias < 32 || weights[i] as i32 != bias {
                            level += bias;
                        }
                        level >>= shift;
                        coefficients[n * 64 + ZIGZAG[i]] = if negative { -level } else { level };
                    }
                }

                let field_step = if h.interlaced { 2usize } else { 1usize };
                let field_offset = if h.interlaced { h.field } else { 0 };
                let line_step = field_step * if mb_interlaced { 2 } else { 1 };
                let lower_offset = if mb_interlaced {
                    field_step
                } else {
                    8 * field_step
                };
                let top_line = row * 16 * field_step + field_offset;

                let mut place = |n: usize, plane: usize, x: usize, lower: bool| {
                    let block: &[i32; 64] = coefficients[n * 64..(n + 1) * 64]
                        .try_into()
                        .expect("64-element block");
                    ClassicIdct::inverse_8x8(block, &mut pixels);
                    let w = plane_widths[plane];
                    let height = plane_heights[plane];
                    let y0 = top_line + if lower { lower_offset } else { 0 };
                    for yy in 0..8 {
                        let y = y0 + yy * line_step;
                        if y >= height {
                            break;
                        }
                        let row_base = y * w;
                        for xx in 0..8 {
                            if x + xx >= w {
                                break;
                            }
                            let v = pixels[yy * 8 + xx].clamp(0, max_value);
                            if h.depth > 8 {
                                out.planes16[plane][row_base + x + xx] = v as u16;
                            } else {
                                out.planes8[plane][row_base + x + xx] = v as u8;
                            }
                        }
                    }
                };

                let lx = column * 16;
                if h.four_four_four {
                    place(0, 0, lx, false);
                    place(1, 0, lx + 8, false);
                    place(6, 0, lx, true);
                    place(7, 0, lx + 8, true);
                    place(2, 1, lx, false);
                    place(3, 1, lx + 8, false);
                    place(8, 1, lx, true);
                    place(9, 1, lx + 8, true);
                    place(4, 2, lx, false);
                    place(5, 2, lx + 8, false);
                    place(10, 2, lx, true);
                    place(11, 2, lx + 8, true);
                } else {
                    place(0, 0, lx, false);
                    place(1, 0, lx + 8, false);
                    place(4, 0, lx, true);
                    place(5, 0, lx + 8, true);
                    let cx = column * 8;
                    place(2, 1, cx, false);
                    place(6, 1, cx, true);
                    place(3, 2, cx, false);
                    place(7, 2, cx, true);
                }
            }
        }
        true
    }
}

impl FrameCodec for Vc3Decoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let first = self.header(packet, 0)?;
        let mut out = DecodedFrame::blank(first.layout, first.width, first.height, first.depth, false);
        if !self.decode_unit(packet, &first, &mut out) {
            return None;
        }
        if first.interlaced
            && let Some(p) = self.profile.as_ref()
        {
            let next = if p.unit_size > 0 {
                p.unit_size
            } else {
                packet.len() / 2
            };
            if next < packet.len()
                && let Some(second) = self.header(packet, next)
                && second.depth == first.depth
            {
                let _ = self.decode_unit(packet, &second, &mut out);
            }
            out.field_order = if first.field == 0 {
                FieldOrder::TopFirst
            } else {
                FieldOrder::BottomFirst
            };
        }
        if first.aspect.0 != first.aspect.1 {
            out.pixel_aspect = Some(first.aspect);
        }
        Some(out)
    }

    fn reset_codec(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::VideoColour;
    use crate::decoders::video::classic::ClassicVideoCodec;

    fn test_config() -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Dnxhd,
            tag: "AVdn".to_string(),
            width: 1920,
            height: 1080,
            bit_count: 0,
            extra: Vec::new(),
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn opens_and_rejects_short_or_damaged_packets() {
        let mut dec = Vc3Decoder::new(&test_config()).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0u8; 0x27F], true).is_none());
        let mut bad = vec![0u8; 0x300];
        bad[2] = 2;
        bad[3] = 0x80;
        bad[4] = 1;
        // Invalid depth / CID.
        assert!(dec.decode_frame(&bad, true).is_none());
        dec.reset_codec();
    }
}
