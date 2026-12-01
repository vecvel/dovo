//! Pure-Rust Indeo 4 (`IV41`) and Indeo 5 (`IV50`) video decoders.

mod bitstream;
mod dsp;
mod tables;

use crate::decoders::video::classic::ClassicVideoConfig;
use crate::decoders::video::classic::frame::{DecodedFrame, FrameCodec, FrameLayout};

use bitstream::{HuffKind, HuffSlot, LsbBitReader, to_signed};
use dsp::{McRef, TransformKind, mc_avg, mc_single, output_plane, recompose_53, recompose_haar};
use tables::{
    DIRECT_SCAN_4X4, HORIZONTAL_SCAN_8X8, IV4_COMMON_PIC_SIZES, IV4_QUANT_4X4_INTER,
    IV4_QUANT_4X4_INTRA, IV4_QUANT_8X8_INTER, IV4_QUANT_8X8_INTRA, IV4_QUANT_INDEX_TO_TAB,
    IV4_SCAN_TABLES, IV5_BASE_QUANT_4X4_INTER, IV5_BASE_QUANT_4X4_INTRA, IV5_BASE_QUANT_8X8_INTER,
    IV5_BASE_QUANT_8X8_INTRA, IV5_COMMON_PIC_SIZES, IV5_SCALE_QUANT_4X4_INTER,
    IV5_SCALE_QUANT_4X4_INTRA, IV5_SCALE_QUANT_8X8_INTER, IV5_SCALE_QUANT_8X8_INTRA, RVMAP_TABS,
    RvMap, VERTICAL_SCAN_8X8, ZIGZAG_8X8,
};

const MAX_PIXELS: usize = 4096 * 4096;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
struct PicConfig {
    pic_width: usize,
    pic_height: usize,
    chroma_width: usize,
    chroma_height: usize,
    tile_width: usize,
    tile_height: usize,
    luma_bands: usize,
    chroma_bands: usize,
}

#[derive(Clone, Copy, Debug, Default)]
struct MbInfo {
    xpos: usize,
    ypos: usize,
    buf_offs: usize,
    mb_type: u8,
    cbp: u8,
    q_delta: i32,
    mv_x: i32,
    mv_y: i32,
    b_mv_x: i32,
    b_mv_y: i32,
}

#[derive(Clone, Default)]
struct Tile {
    xpos: usize,
    ypos: usize,
    width: usize,
    height: usize,
    mb_size: usize,
    is_empty: bool,
    data_size: usize,
    num_mbs: usize,
    mbs: Vec<MbInfo>,
}

#[derive(Clone)]
struct BandMeta {
    plane: usize,
    band_num: usize,
    width: usize,
    height: usize,
    aheight: usize,
    pitch: usize,
    bufsize: usize,

    is_empty: bool,
    mb_size: usize,
    blk_size: usize,
    is_halfpel: bool,
    inherit_mv: bool,
    inherit_qdelta: bool,
    qdelta_present: bool,
    quant_mat: usize,
    glob_quant: i32,

    scan: Option<&'static [u8]>,
    scan_size: usize,

    blk_vlc: HuffSlot,
    num_corr: usize,
    corr: [u8; 61 * 2],
    rvmap_sel: usize,

    transform: Option<TransformKind>,
    transform_size: usize,
    is_2d_trans: bool,

    intra_base: &'static [u16],
    inter_base: &'static [u16],
    intra_scale: Option<&'static [u8]>,
    inter_scale: Option<&'static [u8]>,
}

impl Default for BandMeta {
    fn default() -> Self {
        Self {
            plane: 0,
            band_num: 0,
            width: 0,
            height: 0,
            aheight: 0,
            pitch: 0,
            bufsize: 0,
            is_empty: false,
            mb_size: 0,
            blk_size: 0,
            is_halfpel: false,
            inherit_mv: false,
            inherit_qdelta: false,
            qdelta_present: false,
            quant_mat: 0,
            glob_quant: 0,
            scan: None,
            scan_size: 0,
            blk_vlc: HuffSlot::new(HuffKind::Block),
            num_corr: 0,
            corr: [0u8; 61 * 2],
            rvmap_sel: 8,
            transform: None,
            transform_size: 0,
            is_2d_trans: false,
            intra_base: &IV5_BASE_QUANT_8X8_INTRA[0],
            inter_base: &IV5_BASE_QUANT_8X8_INTER[0],
            intra_scale: None,
            inter_scale: None,
        }
    }
}

#[derive(Clone, Default)]
struct BandState {
    meta: BandMeta,
    bufs: [Option<Vec<i16>>; 4],
    tiles: Vec<Tile>,
}

impl BandState {
    fn ensure_buf(&mut self, idx: usize, luma_bands: usize) -> Option<()> {
        if luma_bands <= 1 && idx == 2 {
            return None;
        }
        if self.bufs[idx].is_none() {
            self.bufs[idx] = Some(vec![0i16; self.meta.bufsize]);
        }
        Some(())
    }
}

struct BandBufGuard<'a> {
    dst: &'a mut [i16],
    ref1: &'a [i16],
    ref2: Option<&'a [i16]>,
}

fn borrow_band_bufs(
    bufs: &mut [Option<Vec<i16>>; 4],
    dst_idx: usize,
    ref_idx: usize,
    b_ref_idx: Option<usize>,
) -> Option<BandBufGuard<'_>> {
    if dst_idx == ref_idx || b_ref_idx == Some(dst_idx) || b_ref_idx == Some(ref_idx) {
        return None;
    }
    let Some(b_idx) = b_ref_idx else {
        let (first, second) = if dst_idx < ref_idx {
            let (l, r) = bufs.split_at_mut(ref_idx);
            (l[dst_idx].as_mut()?.as_mut_slice(), r[0].as_deref()?)
        } else {
            let (l, r) = bufs.split_at_mut(dst_idx);
            (r[0].as_mut()?.as_mut_slice(), l[ref_idx].as_deref()?)
        };
        return Some(BandBufGuard {
            dst: first,
            ref1: second,
            ref2: None,
        });
    };

    let (left, mid_right) = bufs.split_at_mut(dst_idx);
    let (mid, right) = mid_right.split_at_mut(1);
    let dst = mid[0].as_mut()?.as_mut_slice();
    let get_ref = |idx: usize| -> Option<&[i16]> {
        if idx < dst_idx {
            left[idx].as_deref()
        } else {
            right[idx - dst_idx - 1].as_deref()
        }
    };
    let ref1 = get_ref(ref_idx)?;
    let ref2 = get_ref(b_idx)?;
    Some(BandBufGuard {
        dst,
        ref1,
        ref2: Some(ref2),
    })
}

#[derive(Default)]
struct PlaneState {
    width: usize,
    height: usize,
    bands: Vec<BandState>,
}

#[inline]
fn align_up(val: usize, align: usize) -> usize {
    (val + align - 1) & !(align - 1)
}

#[inline]
fn num_tiles_1d(stride: usize, tile_size: usize) -> usize {
    stride.div_ceil(tile_size)
}

#[inline]
fn mbs_per_tile(tile_w: usize, tile_h: usize, mb_size: usize) -> usize {
    tile_w.div_ceil(mb_size) * tile_h.div_ceil(mb_size)
}

#[inline]
fn scale_mv(mv: i32, mv_scale: i32) -> i32 {
    if mv_scale <= 0 {
        mv
    } else {
        (mv + i32::from(mv > 0) + (mv_scale - 1)) >> mv_scale
    }
}

fn check_dimensions(w: usize, h: usize) -> bool {
    w > 0 && h > 0 && w.saturating_mul(h) <= MAX_PIXELS
}

fn setup_planes(planes: &mut [PlaneState; 3], cfg: &PicConfig) -> Option<()> {
    for p in planes.iter_mut() {
        p.bands.clear();
        p.width = 0;
        p.height = 0;
    }
    if !check_dimensions(cfg.pic_width, cfg.pic_height)
        || cfg.luma_bands < 1
        || cfg.chroma_bands < 1
    {
        return None;
    }
    planes[0].width = cfg.pic_width;
    planes[0].height = cfg.pic_height;
    let cw = cfg.pic_width.div_ceil(4);
    let ch = cfg.pic_height.div_ceil(4);
    planes[1].width = cw;
    planes[1].height = ch;
    planes[2].width = cw;
    planes[2].height = ch;

    for (p, plane) in planes.iter_mut().enumerate() {
        let num_bands = if p == 0 { cfg.luma_bands } else { cfg.chroma_bands };
        let b_width = if num_bands == 1 { plane.width } else { plane.width.div_ceil(2) };
        let b_height = if num_bands == 1 { plane.height } else { plane.height.div_ceil(2) };
        let align_fac = if p == 0 { 16 } else { 8 };
        let w_aligned = align_up(b_width, align_fac);
        let h_aligned = align_up(b_height, align_fac);
        let bufsize = w_aligned * h_aligned;

        for b in 0..num_bands {
            plane.bands.push(BandState {
                meta: BandMeta {
                    plane: p,
                    band_num: b,
                    width: b_width,
                    height: b_height,
                    aheight: h_aligned,
                    pitch: w_aligned,
                    bufsize,
                    ..BandMeta::default()
                },
                bufs: [None, None, None, None],
                tiles: Vec::new(),
            });
        }
    }
    Some(())
}

fn setup_tiles(planes: &mut [PlaneState; 3], tile_width: usize, tile_height: usize) -> Option<()> {
    for p in 0..3 {
        let mut t_width = if p == 0 { tile_width } else { tile_width.div_ceil(4) };
        let mut t_height = if p == 0 { tile_height } else { tile_height.div_ceil(4) };
        if p == 0 && planes[0].bands.len() == 4 {
            if !t_width.is_multiple_of(2) || !t_height.is_multiple_of(2) {
                return None;
            }
            t_width >>= 1;
            t_height >>= 1;
        }
        if t_width == 0 || t_height == 0 {
            return None;
        }
        for b in 0..planes[p].bands.len() {
            let bs = &mut planes[p].bands[b];
            let mb_size = bs.meta.mb_size;
            if mb_size == 0 {
                return None;
            }
            let x_tiles = num_tiles_1d(bs.meta.width, t_width);
            let y_tiles = num_tiles_1d(bs.meta.height, t_height);
            bs.tiles.clear();
            bs.tiles.reserve(x_tiles * y_tiles);
            let mut y = 0usize;
            while y < bs.meta.height {
                let mut x = 0usize;
                while x < bs.meta.width {
                    let w = (bs.meta.width - x).min(t_width);
                    let h = (bs.meta.height - y).min(t_height);
                    let num_mbs = mbs_per_tile(w, h, mb_size);
                    bs.tiles.push(Tile {
                        xpos: x,
                        ypos: y,
                        width: w,
                        height: h,
                        mb_size,
                        is_empty: false,
                        data_size: 0,
                        num_mbs,
                        mbs: vec![MbInfo::default(); num_mbs],
                    });
                    x += t_width;
                }
                y += t_height;
            }
        }
    }
    let ref_counts: Vec<usize> = planes[0].bands[0].tiles.iter().map(|t| t.num_mbs).collect();
    for (p, plane) in planes.iter().enumerate() {
        for (b, bs) in plane.bands.iter().enumerate() {
            if p == 0 && b == 0 {
                continue;
            }
            let tiles = &bs.tiles;
            if tiles.len() != ref_counts.len() {
                return None;
            }
            for (t, &rc) in tiles.iter().zip(ref_counts.iter()) {
                if t.num_mbs != rc {
                    return None;
                }
            }
        }
    }
    Some(())
}

/// Borrows `(&mut planes[p].bands[b], Option<&[MbInfo]>)` cleanly across plane/band boundaries.
fn split_band_with_ref(
    planes: &mut [PlaneState; 3],
    p: usize,
    b: usize,
    t: usize,
) -> (&mut BandState, Option<&[MbInfo]>) {
    if p == 0 {
        if b == 0 {
            (&mut planes[0].bands[0], None)
        } else {
            let (head, tail) = planes[0].bands.split_at_mut(b);
            (&mut tail[0], Some(head[0].tiles[t].mbs.as_slice()))
        }
    } else {
        let (p0, rest) = planes.split_at_mut(p);
        (
            &mut rest[0].bands[b],
            Some(p0[0].bands[0].tiles[t].mbs.as_slice()),
        )
    }
}

fn dec_tile_data_size(bits: &mut LsbBitReader<'_>) -> Option<usize> {
    let mut len = 0usize;
    if bits.read_bit()? != 0 {
        len = bits.read_bits(8)? as usize;
        if len == 255 {
            len = bits.read_bits(24)? as usize;
        }
    }
    bits.align_byte();
    Some(len)
}

#[inline]
fn apply_rvmap_corrections(rvmap: &mut RvMap, corr: &[u8]) {
    let (pairs, _) = corr.as_chunks::<2>();
    for pair in pairs {
        let i1 = pair[0] as usize;
        let i2 = pair[1] as usize;
        rvmap.runs.swap(i1, i2);
        rvmap.vals.swap(i1, i2);
        if i1 == rvmap.eob_sym as usize || i2 == rvmap.eob_sym as usize {
            rvmap.eob_sym ^= (i1 ^ i2) as u8;
        }
        if i1 == rvmap.esc_sym as usize || i2 == rvmap.esc_sym as usize {
            rvmap.esc_sym ^= (i1 ^ i2) as u8;
        }
    }
}

fn check_mv_bounds(band: &BandMeta, xpos: usize, ypos: usize, mv_x: i32, mv_y: i32) -> bool {
    let shift = u32::from(band.is_halfpel);
    let hp_mask = i32::from(band.is_halfpel);
    let dmv_x = mv_x >> shift;
    let dmv_y = mv_y >> shift;
    let cx = (mv_x & hp_mask) as isize;
    let cy = (mv_y & hp_mask) as isize;
    let rx = xpos as isize + dmv_x as isize;
    let ry = ypos as isize + dmv_y as isize;
    let s = band.mb_size as isize;
    rx >= 0
        && ry >= 0
        && rx + s + cx <= band.pitch as isize
        && ry + s + cy <= band.aheight as isize
}

#[allow(clippy::too_many_arguments)]
fn decode_coded_block(
    bits: &mut LsbBitReader<'_>,
    band: &BandMeta,
    dst: &mut [i16],
    ref1: &[i16],
    ref2: Option<&[i16]>,
    rvmap: &RvMap,
    mv_x: i32,
    mv_y: i32,
    mv_x2: i32,
    mv_y2: i32,
    prev_dc: &mut i32,
    is_intra: bool,
    mc_type: i32,
    mc_type2: i32,
    quant: usize,
    offs: usize,
) -> Option<()> {
    let base_tab = if is_intra { band.intra_base } else { band.inter_base };
    let scan = band.scan?;
    let transform = band.transform?;

    let blk_size = band.blk_size;
    let num_coeffs = blk_size * blk_size;
    if band.transform_size > blk_size || scan.len() < num_coeffs || base_tab.len() < num_coeffs {
        return None;
    }
    let min_size = band.pitch * (band.transform_size - 1) + band.transform_size;
    if offs + min_size > dst.len() {
        return None;
    }

    let blk_table = band.blk_vlc.active.table();
    let col_mask = blk_size - 1;
    let mut trvec = [0i32; 64];
    let mut col_flags = [0u8; 8];
    let mut scan_pos: isize = -1;
    let mut sym: u8 = 0;

    while scan_pos <= num_coeffs as isize {
        sym = bits.read_vlc(blk_table)?;
        if sym == rvmap.eob_sym {
            break;
        }

        let (run, mut val) = if sym == rvmap.esc_sym {
            let r = bits.read_vlc(blk_table)?;
            let lo = bits.read_vlc(blk_table)?;
            let hi = bits.read_vlc(blk_table)?;
            let v = to_signed(((hi as u32) << 6) | (lo as u32));
            (r as isize + 1, v)
        } else {
            (rvmap.runs[sym as usize] as isize, rvmap.vals[sym as usize] as i32)
        };

        scan_pos += run;
        if scan_pos >= num_coeffs as isize || scan_pos < 0 {
            break;
        }
        let pos = scan[scan_pos as usize] as usize;
        if pos >= num_coeffs {
            return None;
        }

        let q = ((base_tab[pos] as u32 * quant as u32) >> 9) as i32;
        if q > 1 {
            let sign = if val > 0 { 1 } else { -1 };
            val = val.wrapping_mul(q).wrapping_add(sign * (((q ^ 1) - 1) >> 1));
        }
        trvec[pos] = val;
        if val != 0 {
            col_flags[pos & col_mask] = 1;
        }
    }

    if scan_pos < 0 || (scan_pos >= num_coeffs as isize && sym != rvmap.eob_sym) {
        return None;
    }

    if is_intra && band.is_2d_trans {
        *prev_dc = prev_dc.wrapping_add(trvec[0]);
        trvec[0] = *prev_dc;
        if *prev_dc != 0 {
            col_flags[0] = 1;
        }
    }

    transform.inverse(&trvec, dst, offs, band.pitch, &col_flags);

    if !is_intra {
        apply_mc(
            band, dst, ref1, ref2, offs, mv_x, mv_y, mv_x2, mv_y2, mc_type, mc_type2, true,
        )?;
    }
    Some(())
}

#[allow(clippy::too_many_arguments)]
fn apply_mc(
    band: &BandMeta,
    dst: &mut [i16],
    ref1: &[i16],
    ref2: Option<&[i16]>,
    offs: usize,
    mv_x: i32,
    mv_y: i32,
    mv_x2: i32,
    mv_y2: i32,
    mc_type: i32,
    mc_type2: i32,
    add_delta: bool,
) -> Option<()> {
    let pitch = band.pitch as isize;
    let blk_size = band.blk_size;
    let min_size = band.pitch * (blk_size - 1) + blk_size;
    if offs + min_size > dst.len() {
        return None;
    }

    let check_ref = |r_buf: &[i16], mx: i32, my: i32, mt: i32| -> Option<usize> {
        let r_offs = offs as isize + my as isize * pitch + mx as isize;
        let ref_extra = usize::from(mt > 1) * band.pitch + usize::from((mt & 1) != 0);
        if r_offs < 0 {
            return None;
        }
        let r_offs_u = r_offs as usize;
        if r_offs_u + min_size + ref_extra > r_buf.len() {
            return None;
        }
        Some(r_offs_u)
    };

    if mc_type2 == -1 {
        if mc_type < 0 {
            return None;
        }
        let r_offs = check_ref(ref1, mv_x, mv_y, mc_type)?;
        mc_single(
            dst,
            offs,
            McRef { buf: ref1, offs: r_offs, mc_type: mc_type as u8 },
            band.pitch,
            blk_size,
            add_delta,
        );
    } else {
        let r2_buf = ref2?;
        let r_offs2 = check_ref(r2_buf, mv_x2, mv_y2, mc_type2)?;
        if mc_type == -1 {
            mc_single(
                dst,
                offs,
                McRef { buf: r2_buf, offs: r_offs2, mc_type: mc_type2 as u8 },
                band.pitch,
                blk_size,
                add_delta,
            );
        } else {
            let r_offs1 = check_ref(ref1, mv_x, mv_y, mc_type)?;
            mc_avg(
                dst,
                offs,
                McRef { buf: ref1, offs: r_offs1, mc_type: mc_type as u8 },
                McRef { buf: r2_buf, offs: r_offs2, mc_type: mc_type2 as u8 },
                band.pitch,
                blk_size,
                add_delta,
            );
        }
    }
    Some(())
}

#[allow(clippy::too_many_arguments)]
fn decode_blocks(
    bits: &mut LsbBitReader<'_>,
    band: &BandMeta,
    tile: &Tile,
    dst: &mut [i16],
    ref1: &[i16],
    ref2: Option<&[i16]>,
    rvmap: &RvMap,
    is_indeo4: bool,
) -> Option<()> {
    let mut prev_dc = 0i32;
    let blk_size = band.blk_size;
    let num_blocks = if band.mb_size != blk_size { 4 } else { 1 };
    let transform = band.transform?;

    for mb in &tile.mbs {
        let is_intra = mb.mb_type == 0;
        let mut cbp = mb.cbp;
        let mut buf_offs = mb.buf_offs;

        let raw_q = band.glob_quant + mb.q_delta;
        let q_idx = if is_indeo4 {
            raw_q.clamp(0, 31) as usize
        } else {
            raw_q.clamp(0, 23) as usize
        };
        let scale_tab = if is_intra { band.intra_scale } else { band.inter_scale };
        let quant = match scale_tab {
            Some(st) => st[q_idx] as usize,
            None => q_idx,
        };

        let mut mv_x = 0i32;
        let mut mv_y = 0i32;
        let mut mv_x2 = 0i32;
        let mut mv_y2 = 0i32;
        let mut mc_type = 0i32;
        let mut mc_type2 = -1i32;

        if !is_intra {
            if !check_mv_bounds(band, mb.xpos, mb.ypos, mb.mv_x, mb.mv_y) {
                return None;
            }
            if (mb.mb_type == 2 || mb.mb_type == 3)
                && !check_mv_bounds(band, mb.xpos, mb.ypos, mb.b_mv_x, mb.b_mv_y)
            {
                return None;
            }

            mv_x = mb.mv_x;
            mv_y = mb.mv_y;
            mv_x2 = mb.b_mv_x;
            mv_y2 = mb.b_mv_y;
            if band.is_halfpel {
                mc_type = ((mv_y & 1) << 1) | (mv_x & 1);
                mc_type2 = ((mv_y2 & 1) << 1) | (mv_x2 & 1);
                mv_x >>= 1;
                mv_y >>= 1;
                mv_x2 >>= 1;
                mv_y2 >>= 1;
            }
            if mb.mb_type == 2 {
                mc_type = -1;
            }
            if mb.mb_type != 2 && mb.mb_type != 3 {
                mc_type2 = -1;
            }
        }

        for blk in 0..num_blocks {
            if (blk & 1) != 0 {
                buf_offs += blk_size;
            } else if blk == 2 {
                buf_offs -= blk_size;
                buf_offs += blk_size * band.pitch;
            }

            if (cbp & 1) != 0 {
                decode_coded_block(
                    bits,
                    band,
                    dst,
                    ref1,
                    ref2,
                    rvmap,
                    mv_x,
                    mv_y,
                    mv_x2,
                    mv_y2,
                    &mut prev_dc,
                    is_intra,
                    mc_type,
                    mc_type2,
                    quant,
                    buf_offs,
                )?;
            } else {
                let min_size = (blk_size - 1) * band.pitch + blk_size;
                if buf_offs + min_size > dst.len() {
                    return None;
                }
                if is_intra {
                    transform.dc_only(prev_dc, dst, buf_offs, band.pitch, blk_size);
                } else {
                    apply_mc(
                        band,
                        dst,
                        ref1,
                        ref2,
                        buf_offs,
                        mv_x,
                        mv_y,
                        mv_x2,
                        mv_y2,
                        mc_type,
                        mc_type2,
                        false,
                    )?;
                }
            }
            cbp >>= 1;
        }
    }

    bits.align_byte();
    Some(())
}

fn process_empty_tile(
    band: &BandMeta,
    tile: &mut Tile,
    ref_mbs: Option<&[MbInfo]>,
    dst: &mut [i16],
    ref1: &[i16],
    mv_scale: i32,
) -> Option<()> {
    let mb_size = band.mb_size;
    if tile.num_mbs != mbs_per_tile(tile.width, tile.height, mb_size) {
        return None;
    }
    if let Some(rmbs) = ref_mbs
        && rmbs.len() < tile.num_mbs
    {
        return None;
    }

    let clear_first = !band.qdelta_present && band.plane == 0 && band.band_num == 0;
    let pitch = band.pitch;
    let mut offs = tile.ypos * pitch + tile.xpos;
    let mut need_mc = false;
    let mut mb_idx = 0usize;

    let mut y = tile.ypos;
    while y < tile.ypos + tile.height {
        let mut mb_offset = offs;
        let mut x = tile.xpos;
        while x < tile.xpos + tile.width {
            let mb = &mut tile.mbs[mb_idx];
            mb.xpos = x;
            mb.ypos = y;
            mb.buf_offs = mb_offset;
            mb.mb_type = 1;
            mb.cbp = 0;
            if clear_first {
                mb.q_delta = band.glob_quant;
                mb.mv_x = 0;
                mb.mv_y = 0;
            }
            if let Some(rmbs) = ref_mbs {
                let rmb = &rmbs[mb_idx];
                if band.inherit_qdelta {
                    mb.q_delta = rmb.q_delta;
                }
                if band.inherit_mv {
                    if mv_scale != 0 {
                        mb.mv_x = scale_mv(rmb.mv_x, mv_scale);
                        mb.mv_y = scale_mv(rmb.mv_y, mv_scale);
                    } else {
                        mb.mv_x = rmb.mv_x;
                        mb.mv_y = rmb.mv_y;
                    }
                    need_mc |= mb.mv_x != 0 || mb.mv_y != 0;
                    if !check_mv_bounds(band, mb.xpos, mb.ypos, mb.mv_x, mb.mv_y) {
                        return None;
                    }
                }
            }
            mb_idx += 1;
            mb_offset += mb_size;
            x += mb_size;
        }
        offs += mb_size * pitch;
        y += mb_size;
    }

    if band.inherit_mv && need_mc {
        let num_blocks = if mb_size != band.blk_size { 4 } else { 1 };
        for mb in &tile.mbs {
            let mut mv_x = mb.mv_x;
            let mut mv_y = mb.mv_y;
            let mc_type = if !band.is_halfpel {
                0
            } else {
                let mt = ((mv_y & 1) << 1) | (mv_x & 1);
                mv_x >>= 1;
                mv_y >>= 1;
                mt
            };
            for blk in 0..num_blocks {
                let blk_offs = mb.buf_offs
                    + band.blk_size * ((blk & 1) + usize::from((blk & 2) != 0) * pitch);
                apply_mc(band, dst, ref1, None, blk_offs, mv_x, mv_y, 0, 0, mc_type, -1, false)?;
            }
        }
    } else {
        for row in 0..tile.height {
            let s_off = (tile.ypos + row) * pitch + tile.xpos;
            if s_off + tile.width > ref1.len() || s_off + tile.width > dst.len() {
                return None;
            }
            dst[s_off..s_off + tile.width].copy_from_slice(&ref1[s_off..s_off + tile.width]);
        }
    }

    Some(())
}

fn assemble_yuv_frame(
    planes: &[PlaneState; 3],
    dst_buf: usize,
    is_scalable: bool,
    is_iv4: bool,
) -> Option<DecodedFrame> {
    let w = planes[0].width;
    let h = planes[0].height;
    if w == 0 || h == 0 {
        return None;
    }
    let mut frame = DecodedFrame::blank(
        FrameLayout::Yuv { shift_x: 2, shift_y: 2 },
        w,
        h,
        8,
        false,
    );

    if is_scalable {
        if planes[0].bands.len() != 4 {
            return None;
        }
        let b0 = planes[0].bands[0].bufs[dst_buf].as_deref()?;
        let b1 = planes[0].bands[1].bufs[dst_buf].as_deref()?;
        let b2 = planes[0].bands[2].bufs[dst_buf].as_deref()?;
        let b3 = planes[0].bands[3].bufs[dst_buf].as_deref()?;
        let pitch = planes[0].bands[0].meta.pitch;
        if is_iv4 {
            recompose_haar([b0, b1, b2, b3], pitch, w, h, &mut frame.planes8[0]);
        } else {
            recompose_53([b0, b1, b2, b3], pitch, w, h, &mut frame.planes8[0]);
        }
    } else {
        let b0 = planes[0].bands.first()?;
        let src = b0.bufs[dst_buf].as_deref()?;
        output_plane(src, b0.meta.pitch, w, h, &mut frame.planes8[0]);
    }

    // Indeo stores V (Cr) in plane 1 and U (Cb) in plane 2.
    let u_band = planes[2].bands.first()?;
    let u_src = u_band.bufs[dst_buf].as_deref()?;
    output_plane(
        u_src,
        u_band.meta.pitch,
        planes[2].width,
        planes[2].height,
        &mut frame.planes8[1],
    );

    let v_band = planes[1].bands.first()?;
    let v_src = v_band.bufs[dst_buf].as_deref()?;
    output_plane(
        v_src,
        v_band.meta.pitch,
        planes[1].width,
        planes[1].height,
        &mut frame.planes8[2],
    );

    Some(frame)
}

// ============================================================================
// Indeo 4 (`IV41`)
// ============================================================================

const IV4_INTRA: u8 = 0;
const IV4_INTRA1: u8 = 1;
const IV4_INTER: u8 = 2;
const IV4_BIDIR: u8 = 3;
const IV4_NULL_FIRST: u8 = 5;
const IV4_NULL_LAST: u8 = 6;

/// Decoder for Indeo 4 (`IV41`) video streams.
pub struct Indeo4Decoder {
    planes: [PlaneState; 3],
    pic_conf: PicConfig,
    frame_type: u8,
    prev_frame_type: u8,
    frame_num: u32,
    data_size: u32,
    is_scalable: bool,
    uses_tiling: bool,
    has_transp: bool,
    in_imf: bool,
    in_q: bool,
    pic_glob_quant: u8,
    rvmap_sel: usize,
    dst_buf: usize,
    ref_buf: usize,
    b_ref_buf: usize,
    buf_invalid: [bool; 4],
    mb_vlc: HuffSlot,
    blk_vlc: HuffSlot,
    held_p_frame: Option<DecodedFrame>,
}

impl Indeo4Decoder {
    pub fn new(_config: &ClassicVideoConfig) -> Option<Self> {
        Some(Self {
            planes: [PlaneState::default(), PlaneState::default(), PlaneState::default()],
            pic_conf: PicConfig::default(),
            frame_type: 0,
            prev_frame_type: 0,
            frame_num: 0,
            data_size: 0,
            is_scalable: false,
            uses_tiling: false,
            has_transp: false,
            in_imf: false,
            in_q: false,
            pic_glob_quant: 0,
            rvmap_sel: 8,
            dst_buf: 0,
            ref_buf: 1,
            b_ref_buf: 3,
            buf_invalid: [true; 4],
            mb_vlc: HuffSlot::new(HuffKind::Mb),
            blk_vlc: HuffSlot::new(HuffKind::Block),
            held_p_frame: None,
        })
    }

    fn decode_plane_subdivision(bits: &mut LsbBitReader<'_>) -> Option<usize> {
        match bits.read_bits(2)? {
            3 => Some(1),
            2 => {
                for _ in 0..4 {
                    if bits.read_bits(2)? != 3 {
                        return None;
                    }
                }
                Some(4)
            }
            _ => None,
        }
    }

    fn scale_tile_size(def_size: usize, factor: u32) -> usize {
        if factor == 15 {
            def_size
        } else {
            ((factor as usize) + 1) << 5
        }
    }

    fn decode_pic_hdr(&mut self, bits: &mut LsbBitReader<'_>) -> Option<()> {
        if bits.read_bits(18)? != 0x3FFF8 {
            return None;
        }
        self.prev_frame_type = self.frame_type;
        let ft = bits.read_bits(3)?;
        if ft == 7 {
            return None;
        }
        self.frame_type = ft as u8;
        self.has_transp = bits.read_bit()? != 0;

        if bits.read_bit()? != 0 {
            return None;
        }

        self.data_size = if bits.read_bit()? != 0 {
            bits.read_bits(24)?
        } else {
            0
        };

        if self.frame_type >= IV4_NULL_FIRST {
            return Some(());
        }

        if bits.read_bit()? != 0 && !bits.skip_bits(32) {
            return None;
        }

        let pic_size_idx = bits.read_bits(3)? as usize;
        let (pic_height, pic_width) = if pic_size_idx == 7 {
            let h = bits.read_bits(16)? as usize;
            let w = bits.read_bits(16)? as usize;
            (h, w)
        } else {
            let (w, h) = IV4_COMMON_PIC_SIZES[pic_size_idx];
            (h as usize, w as usize)
        };

        self.uses_tiling = bits.read_bit()? != 0;
        let (tile_height, tile_width) = if self.uses_tiling {
            let fh = bits.read_bits(4)?;
            let fw = bits.read_bits(4)?;
            (
                Self::scale_tile_size(pic_height, fh),
                Self::scale_tile_size(pic_width, fw),
            )
        } else {
            (pic_height, pic_width)
        };

        if bits.read_bits(2)? != 0 {
            return None;
        }

        let luma_bands = Self::decode_plane_subdivision(bits)?;
        let chroma_bands = Self::decode_plane_subdivision(bits)?;

        if !check_dimensions(pic_width, pic_height) {
            return None;
        }
        self.is_scalable = luma_bands != 1 || chroma_bands != 1;
        if self.is_scalable && (luma_bands != 4 || chroma_bands != 1) {
            return None;
        }

        let new_conf = PicConfig {
            pic_width,
            pic_height,
            chroma_width: pic_width.div_ceil(4),
            chroma_height: pic_height.div_ceil(4),
            tile_width,
            tile_height,
            luma_bands,
            chroma_bands,
        };

        if new_conf != self.pic_conf {
            if setup_planes(&mut self.planes, &new_conf).is_none() {
                self.pic_conf.luma_bands = 0;
                return None;
            }
            self.pic_conf = new_conf;
            self.buf_invalid = [true; 4];

            for p in 0..3 {
                let nb = if p == 0 { luma_bands } else { chroma_bands };
                for b in 0..nb {
                    let bs = &mut self.planes[p].bands[b];
                    bs.meta.mb_size = if p == 0 {
                        if !self.is_scalable { 16 } else { 8 }
                    } else {
                        4
                    };
                    bs.meta.blk_size = if p == 0 { 8 } else { 4 };
                }
            }
            if setup_tiles(&mut self.planes, tile_width, tile_height).is_none() {
                self.pic_conf.luma_bands = 0;
                return None;
            }
        }

        self.frame_num = if bits.read_bit()? != 0 {
            bits.read_bits(20)?
        } else {
            0
        };

        if bits.read_bit()? != 0 && !bits.skip_bits(8) {
            return None;
        }

        let mb_coded = bits.read_bit()? != 0;
        if !self.mb_vlc.decode_desc(bits, mb_coded, HuffKind::Mb) {
            return None;
        }
        let blk_coded = bits.read_bit()? != 0;
        if !self.blk_vlc.decode_desc(bits, blk_coded, HuffKind::Block) {
            return None;
        }

        self.rvmap_sel = if bits.read_bit()? != 0 {
            bits.read_bits(3)? as usize
        } else {
            8
        };

        self.in_imf = bits.read_bit()? != 0;
        self.in_q = bits.read_bit()? != 0;
        self.pic_glob_quant = bits.read_bits(5)? as u8;

        if bits.read_bit()? != 0 {
            bits.read_bits(3)?;
        }
        if bits.read_bit()? != 0 {
            bits.read_bits(16)?;
        }

        while bits.read_bit()? != 0 {
            if bits.bits_left() < 10 || !bits.skip_bits(8) {
                return None;
            }
        }

        bits.read_bit()?;
        bits.align_byte();
        Some(())
    }

    fn switch_buffers(&mut self) {
        let is_prev_ref = matches!(self.prev_frame_type, IV4_INTRA | IV4_INTRA1 | IV4_INTER);
        let is_ref = matches!(self.frame_type, IV4_INTRA | IV4_INTRA1 | IV4_INTER);

        if is_prev_ref && is_ref {
            std::mem::swap(&mut self.dst_buf, &mut self.ref_buf);
        } else if is_prev_ref {
            std::mem::swap(&mut self.ref_buf, &mut self.b_ref_buf);
            std::mem::swap(&mut self.dst_buf, &mut self.ref_buf);
        }
    }

    fn decode_band_hdr(&mut self, bits: &mut LsbBitReader<'_>, p: usize, b: usize) -> Option<()> {
        let band = &mut self.planes[p].bands[b].meta;
        let plane = bits.read_bits(2)?;
        let band_num = bits.read_bits(4)?;
        if plane as usize != band.plane || band_num as usize != band.band_num {
            return None;
        }

        band.is_empty = bits.read_bit()? != 0;
        if !band.is_empty {
            let old_blk_size = band.blk_size;
            if bits.read_bit()? != 0 && !bits.skip_bits(16) {
                return None;
            }

            let hp = bits.read_bits(2)?;
            if hp >= 2 {
                return None;
            }
            band.is_halfpel = hp != 0;

            if bits.read_bit()? != 0 {
                bits.read_bits(16)?;
            }

            let indx = bits.read_bits(2)?;
            if indx == 3 {
                return None;
            }
            band.mb_size = 16 >> indx;
            band.blk_size = 8 >> (indx >> 1);

            band.inherit_mv = bits.read_bit()? != 0;
            band.inherit_qdelta = bits.read_bit()? != 0;
            band.glob_quant = bits.read_bits(5)? as i32;

            let inherit_cfg = bits.read_bit()? != 0;
            if !inherit_cfg || self.frame_type == IV4_INTRA {
                let tid = bits.read_bits(5)? as usize;
                let tk = TransformKind::from_iv4_id(tid)?;
                let tsize = tk.block_size();
                if (tsize == 8 && band.blk_size < 8) || tsize != band.blk_size {
                    return None;
                }
                band.transform = Some(tk);
                band.transform_size = tsize;
                band.is_2d_trans = tk.is_2d_for_iv4();

                let scan_idx = bits.read_bits(4)? as usize;
                if scan_idx == 15 {
                    return None;
                }
                if (5..10).contains(&scan_idx) {
                    if band.blk_size != 4 {
                        return None;
                    }
                } else if band.blk_size != 8 {
                    return None;
                }
                band.scan = Some(IV4_SCAN_TABLES[scan_idx]);
                band.scan_size = band.blk_size;

                let qmat = bits.read_bits(5)? as usize;
                if qmat == 31 || qmat >= IV4_QUANT_INDEX_TO_TAB.len() {
                    return None;
                }
                band.quant_mat = qmat;
            } else if old_blk_size != band.blk_size {
                return None;
            }

            let qtab_idx = IV4_QUANT_INDEX_TO_TAB[band.quant_mat];
            if qtab_idx > 4 && band.blk_size == 4 {
                band.quant_mat = 0;
                return None;
            }
            if band.scan_size != band.blk_size || (band.transform_size == 8 && band.blk_size < 8) {
                return None;
            }

            if bits.read_bit()? == 0 {
                band.blk_vlc.active = self.blk_vlc.active.clone();
            } else if !band.blk_vlc.decode_desc(bits, true, HuffKind::Block) {
                return None;
            }

            band.rvmap_sel = if bits.read_bit()? != 0 {
                bits.read_bits(3)? as usize
            } else {
                8
            };

            band.num_corr = 0;
            if bits.read_bit()? != 0 {
                let nc = bits.read_bits(8)? as usize;
                if nc > 61 {
                    return None;
                }
                band.num_corr = nc;
                for i in 0..nc * 2 {
                    band.corr[i] = bits.read_bits(8)? as u8;
                }
            }
        }

        let qtab_idx = IV4_QUANT_INDEX_TO_TAB[band.quant_mat];
        if band.blk_size == 8 {
            band.intra_base = &IV4_QUANT_8X8_INTRA[qtab_idx];
            band.inter_base = &IV4_QUANT_8X8_INTER[qtab_idx];
        } else {
            band.intra_base = &IV4_QUANT_4X4_INTRA[qtab_idx];
            band.inter_base = &IV4_QUANT_4X4_INTER[qtab_idx];
        }
        band.intra_scale = None;
        band.inter_scale = None;

        bits.align_byte();
        band.scan.map(|_| ())
    }

    fn decode_mb_info(
        &self,
        bits: &mut LsbBitReader<'_>,
        band: &BandMeta,
        tile: &mut Tile,
        ref_mbs: Option<&[MbInfo]>,
        mv_scale: i32,
    ) -> Option<()> {
        if tile.num_mbs != mbs_per_tile(tile.width, tile.height, band.mb_size) {
            return None;
        }
        if let Some(rmbs) = ref_mbs
            && rmbs.len() < tile.num_mbs
        {
            return None;
        }

        let blks_per_mb = if band.mb_size != band.blk_size { 4 } else { 1 };
        let mb_type_bits = if self.frame_type == IV4_BIDIR { 2 } else { 1 };
        let mb_vlc = self.mb_vlc.active.table();
        let row_offset = band.mb_size * band.pitch;
        let mut offs = tile.ypos * band.pitch + tile.xpos;
        let mut mv_x = 0i32;
        let mut mv_y = 0i32;
        let mut mb_idx = 0usize;

        let mut y = tile.ypos;
        while y < tile.ypos + tile.height {
            let mut mb_offset = offs;
            let mut x = tile.xpos;
            while x < tile.xpos + tile.width {
                let mb = &mut tile.mbs[mb_idx];
                mb.xpos = x;
                mb.ypos = y;
                mb.buf_offs = mb_offset;
                mb.b_mv_x = 0;
                mb.b_mv_y = 0;

                if bits.read_bit()? != 0 {
                    if self.frame_type == IV4_INTRA {
                        return None;
                    }
                    mb.mb_type = 1;
                    mb.cbp = 0;
                    mb.q_delta = 0;
                    if band.plane == 0 && band.band_num == 0 && self.in_q {
                        let qd = bits.read_vlc(mb_vlc)?;
                        mb.q_delta = to_signed(qd as u32);
                    }
                    mb.mv_x = 0;
                    mb.mv_y = 0;
                    if band.inherit_mv
                        && let Some(rmbs) = ref_mbs
                    {
                        let rmb = &rmbs[mb_idx];
                        if mv_scale != 0 {
                            mb.mv_x = scale_mv(rmb.mv_x, mv_scale);
                            mb.mv_y = scale_mv(rmb.mv_y, mv_scale);
                        } else {
                            mb.mv_x = rmb.mv_x;
                            mb.mv_y = rmb.mv_y;
                        }
                    }
                } else {
                    if band.inherit_mv {
                        let rmbs = ref_mbs?;
                        mb.mb_type = rmbs[mb_idx].mb_type;
                    } else if self.frame_type == IV4_INTRA || self.frame_type == IV4_INTRA1 {
                        mb.mb_type = 0;
                    } else {
                        mb.mb_type = bits.read_bits(mb_type_bits)? as u8;
                    }

                    mb.cbp = bits.read_bits(blks_per_mb)? as u8;
                    mb.q_delta = 0;
                    if band.inherit_qdelta {
                        if let Some(rmbs) = ref_mbs {
                            mb.q_delta = rmbs[mb_idx].q_delta;
                        }
                    } else if mb.cbp != 0 || (band.plane == 0 && band.band_num == 0 && self.in_q) {
                        let qd = bits.read_vlc(mb_vlc)?;
                        mb.q_delta = to_signed(qd as u32);
                    }

                    if mb.mb_type == 0 {
                        mb.mv_x = 0;
                        mb.mv_y = 0;
                    } else {
                        if band.inherit_mv {
                            if let Some(rmbs) = ref_mbs {
                                let rmb = &rmbs[mb_idx];
                                if mv_scale != 0 {
                                    mb.mv_x = scale_mv(rmb.mv_x, mv_scale);
                                    mb.mv_y = scale_mv(rmb.mv_y, mv_scale);
                                } else {
                                    mb.mv_x = rmb.mv_x;
                                    mb.mv_y = rmb.mv_y;
                                }
                            }
                        } else {
                            let dy = bits.read_vlc(mb_vlc)?;
                            mv_y += to_signed(dy as u32);
                            let dx = bits.read_vlc(mb_vlc)?;
                            mv_x += to_signed(dx as u32);
                            mb.mv_x = mv_x;
                            mb.mv_y = mv_y;
                            if mb.mb_type == 3 {
                                let bdy = bits.read_vlc(mb_vlc)?;
                                mv_y += to_signed(bdy as u32);
                                let bdx = bits.read_vlc(mb_vlc)?;
                                mv_x += to_signed(bdx as u32);
                                mb.b_mv_x = -mv_x;
                                mb.b_mv_y = -mv_y;
                            }
                        }
                        if mb.mb_type == 2 {
                            mb.b_mv_x = -mb.mv_x;
                            mb.b_mv_y = -mb.mv_y;
                            mb.mv_x = 0;
                            mb.mv_y = 0;
                        }
                    }
                }

                if mb.mb_type != 0 {
                    let shift = u32::from(band.is_halfpel);
                    let s = i32::from(band.is_halfpel);
                    let pitch = band.pitch as isize;
                    let start = x as isize
                        + (mb.mv_x >> shift) as isize
                        + (y as isize + (mb.mv_y >> shift) as isize) * pitch;
                    let end = x as isize
                        + ((mb.mv_x + s) >> shift) as isize
                        + band.mb_size as isize
                        - 1
                        + (y as isize + band.mb_size as isize - 1 + ((mb.mv_y + s) >> shift) as isize)
                            * pitch;
                    if start < 0 || end >= band.bufsize as isize {
                        return None;
                    }
                }

                mb_idx += 1;
                mb_offset += band.mb_size;
                x += band.mb_size;
            }
            offs += row_offset;
            y += band.mb_size;
        }

        bits.align_byte();
        Some(())
    }

    fn decode_band(&mut self, bits: &mut LsbBitReader<'_>, p: usize, b: usize) -> Option<()> {
        let luma_bands = self.pic_conf.luma_bands;
        let is_bidir = self.frame_type == IV4_BIDIR;
        let (ref_idx, b_ref_idx) = if is_bidir {
            (self.b_ref_buf, Some(self.ref_buf))
        } else {
            (self.ref_buf, None)
        };

        {
            let bs = &mut self.planes[p].bands[b];
            bs.ensure_buf(self.dst_buf, luma_bands)?;
            bs.ensure_buf(ref_idx, luma_bands)?;
            if let Some(bi) = b_ref_idx {
                bs.ensure_buf(bi, luma_bands)?;
            }
        }

        self.decode_band_hdr(bits, p, b)?;
        if self.planes[p].bands[b].meta.is_empty {
            return None;
        }

        let mv_scale = (self.planes[0].bands[0].meta.mb_size as i32 >> 3)
            - (self.planes[p].bands[b].meta.mb_size as i32 >> 3);

        let mut rvmap = RVMAP_TABS[self.planes[p].bands[b].meta.rvmap_sel];
        let num_corr = self.planes[p].bands[b].meta.num_corr;
        if num_corr > 0 {
            let corr = self.planes[p].bands[b].meta.corr;
            apply_rvmap_corrections(&mut rvmap, &corr[..num_corr * 2]);
        }

        let num_tiles = self.planes[p].bands[b].tiles.len();
        let mut pos = bits.bit_pos();

        for t in 0..num_tiles {
            if self.planes[p].bands[b].tiles[t].mb_size != self.planes[p].bands[b].meta.mb_size {
                return None;
            }
            let is_empty = bits.read_bit()? != 0;

            let mut tile = std::mem::take(&mut self.planes[p].bands[b].tiles[t]);
            tile.is_empty = is_empty;

            let res = if tile.is_empty {
                let (bs, ref_mbs) = split_band_with_ref(&mut self.planes, p, b, t);
                let guard = borrow_band_bufs(&mut bs.bufs, self.dst_buf, ref_idx, b_ref_idx);
                guard.and_then(|g| {
                    process_empty_tile(&bs.meta, &mut tile, ref_mbs, g.dst, g.ref1, mv_scale)
                })
            } else {
                (|| -> Option<()> {
                    let dsz = dec_tile_data_size(bits)?;
                    if dsz == 0 {
                        return None;
                    }
                    tile.data_size = dsz;

                    if p == 0 && b == 0 {
                        self.decode_mb_info(
                            bits,
                            &self.planes[0].bands[0].meta,
                            &mut tile,
                            None,
                            mv_scale,
                        )?;
                    } else {
                        self.decode_mb_info(
                            bits,
                            &self.planes[p].bands[b].meta,
                            &mut tile,
                            Some(self.planes[0].bands[0].tiles[t].mbs.as_slice()),
                            mv_scale,
                        )?;
                    }

                    let bs = &mut self.planes[p].bands[b];
                    let guard = borrow_band_bufs(&mut bs.bufs, self.dst_buf, ref_idx, b_ref_idx)?;
                    decode_blocks(
                        bits,
                        &bs.meta,
                        &tile,
                        guard.dst,
                        guard.ref1,
                        guard.ref2,
                        &rvmap,
                        true,
                    )?;
                    if ((bits.bit_pos() - pos) >> 3) != tile.data_size {
                        return None;
                    }
                    pos += tile.data_size << 3;
                    Some(())
                })()
            };

            self.planes[p].bands[b].tiles[t] = tile;
            res?;
        }

        bits.align_byte();
        Some(())
    }

    fn decode_packet_inner(&mut self, packet: &[u8]) -> Option<DecodedFrame> {
        let mut bits = LsbBitReader::new(packet);
        self.decode_pic_hdr(&mut bits)?;
        if self.frame_type == IV4_NULL_LAST {
            return self.held_p_frame.take();
        }
        if self.planes[0].bands.is_empty() {
            return None;
        }

        self.switch_buffers();

        if self.frame_type < IV4_NULL_FIRST {
            self.buf_invalid[self.dst_buf] = true;
            for p in 0..3 {
                let nb = self.planes[p].bands.len();
                for b in 0..nb {
                    self.decode_band(&mut bits, p, b)?;
                }
            }
            self.buf_invalid[self.dst_buf] = false;
        } else {
            if self.is_scalable {
                return None;
            }
            for p in 0..3 {
                self.planes[p].bands[0].bufs[self.dst_buf].as_ref()?;
            }
        }

        if self.buf_invalid[self.dst_buf] || self.frame_type >= IV4_NULL_FIRST {
            return None;
        }

        let frame = assemble_yuv_frame(&self.planes, self.dst_buf, self.is_scalable, true)?;

        // In B-frame mode, an INTRA packet may carry an embedded P-frame after a null-terminated
        // version string and 4-byte alignment padding.
        if self.frame_type == IV4_INTRA && bits.bits_left() >= 8 {
            let mut found_zero = false;
            while let Some(byte) = bits.read_bits(8) {
                if byte == 0 {
                    found_zero = true;
                    break;
                }
            }
            if found_zero {
                let left = bits.bit_pos() & 0x18;
                if bits.skip_bits(64 - left)
                    && bits.bits_left() > 18
                    && bits.peek_bits(21) == Some(0xBFFF8)
                {
                    let byte_off = bits.byte_offset();
                    if byte_off < packet.len() {
                        self.held_p_frame = self.decode_packet_inner(&packet[byte_off..]);
                    }
                }
            }
        }

        Some(frame)
    }
}

impl FrameCodec for Indeo4Decoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        self.decode_packet_inner(packet)
    }

    fn reset_codec(&mut self) {
        self.frame_type = 0;
        self.prev_frame_type = 0;
        self.dst_buf = 0;
        self.ref_buf = 1;
        self.b_ref_buf = 3;
        self.buf_invalid = [true; 4];
        self.held_p_frame = None;
        self.mb_vlc.reset(HuffKind::Mb);
        self.blk_vlc.reset(HuffKind::Block);
    }
}

// ============================================================================
// Indeo 5 (`IV50`)
// ============================================================================

const IV5_INTRA: u8 = 0;
const IV5_INTER: u8 = 1;
const IV5_INTER_SCAL: u8 = 2;
const IV5_INTER_NOREF: u8 = 3;
const IV5_NULL: u8 = 4;
const IV5_IS_PROTECTED: u8 = 0x20;

/// Decoder for Indeo 5 (`IV50`) video streams.
pub struct Indeo5Decoder {
    planes: [PlaneState; 3],
    pic_conf: PicConfig,
    frame_type: u8,
    prev_frame_type: u8,
    frame_num: u32,
    frame_flags: u8,
    pic_hdr_size: u32,
    gop_flags: u8,
    gop_hdr_size: u16,
    gop_invalid: bool,
    is_scalable: bool,
    buf_switch: usize,
    inter_scal: bool,
    dst_buf: usize,
    ref_buf: usize,
    ref2_buf: usize,
    buf_invalid: [bool; 4],
    mb_vlc: HuffSlot,
}

impl Indeo5Decoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let mut dec = Self {
            planes: [PlaneState::default(), PlaneState::default(), PlaneState::default()],
            pic_conf: PicConfig::default(),
            frame_type: 0,
            prev_frame_type: 0,
            frame_num: 0,
            frame_flags: 0,
            pic_hdr_size: 0,
            gop_flags: 0,
            gop_hdr_size: 0,
            gop_invalid: true,
            is_scalable: false,
            buf_switch: 0,
            inter_scal: false,
            dst_buf: 0,
            ref_buf: 0,
            ref2_buf: 0,
            buf_invalid: [true; 4],
            mb_vlc: HuffSlot::new(HuffKind::Mb),
        };
        if check_dimensions(config.width, config.height) {
            let init_conf = PicConfig {
                pic_width: config.width,
                pic_height: config.height,
                chroma_width: config.width.div_ceil(4),
                chroma_height: config.height.div_ceil(4),
                tile_width: config.width,
                tile_height: config.height,
                luma_bands: 1,
                chroma_bands: 1,
            };
            if setup_planes(&mut dec.planes, &init_conf).is_some() {
                dec.pic_conf = init_conf;
            }
        }
        Some(dec)
    }

    fn skip_hdr_extension(bits: &mut LsbBitReader<'_>) -> Option<()> {
        loop {
            let len = bits.read_bits(8)? as usize;
            if len == 0 {
                return Some(());
            }
            if !bits.skip_bits(len * 8) {
                return None;
            }
        }
    }

    fn decode_gop_header(&mut self, bits: &mut LsbBitReader<'_>) -> Option<()> {
        self.gop_flags = bits.read_bits(8)? as u8;
        self.gop_hdr_size = if (self.gop_flags & 1) != 0 {
            bits.read_bits(16)? as u16
        } else {
            0
        };

        if (self.gop_flags & IV5_IS_PROTECTED) != 0 && !bits.skip_bits(32) {
            return None;
        }

        let tile_size = if (self.gop_flags & 0x40) != 0 {
            64usize << bits.read_bits(2)?
        } else {
            0
        };
        if tile_size > 256 {
            return None;
        }

        let luma_bands = bits.read_bits(2)? as usize * 3 + 1;
        let chroma_bands = bits.read_bit()? as usize * 3 + 1;
        let is_scalable = luma_bands != 1 || chroma_bands != 1;
        if is_scalable && (luma_bands != 4 || chroma_bands != 1) {
            return None;
        }

        let pic_size_idx = bits.read_bits(4)? as usize;
        let (pic_height, pic_width) = if pic_size_idx == 15 {
            let h = bits.read_bits(13)? as usize;
            let w = bits.read_bits(13)? as usize;
            (h, w)
        } else {
            let (w, h) = IV5_COMMON_PIC_SIZES[pic_size_idx];
            ((h as usize) << 2, (w as usize) << 2)
        };

        if (self.gop_flags & 2) != 0 {
            return None;
        }

        let (tile_height, tile_width) = if tile_size == 0 {
            (pic_height, pic_width)
        } else {
            (tile_size, tile_size)
        };

        let new_conf = PicConfig {
            pic_width,
            pic_height,
            chroma_width: pic_width.div_ceil(4),
            chroma_height: pic_height.div_ceil(4),
            tile_width,
            tile_height,
            luma_bands,
            chroma_bands,
        };

        let mut blk_size_changed = false;
        if new_conf != self.pic_conf || self.gop_invalid {
            setup_planes(&mut self.planes, &new_conf)?;
            self.pic_conf = new_conf;
            self.is_scalable = is_scalable;
            self.buf_invalid = [true; 4];
            blk_size_changed = true;
        }

        for p in 0..=1 {
            let nb = if p == 0 { luma_bands } else { chroma_bands };
            for b in 0..nb {
                let band = &mut self.planes[p].bands[b].meta;
                band.is_halfpel = bits.read_bit()? != 0;
                let mb_flag = bits.read_bit()?;
                let blk_size = 8usize >> bits.read_bit()?;
                let mb_size = blk_size << usize::from(mb_flag == 0);

                if p == 0 && blk_size == 4 {
                    return None;
                }
                if mb_size != band.mb_size || blk_size != band.blk_size {
                    band.mb_size = mb_size;
                    band.blk_size = blk_size;
                    blk_size_changed = true;
                }

                if bits.read_bit()? != 0 {
                    return None;
                }

                match (p << 2) + b {
                    0 => {
                        band.transform = Some(TransformKind::Slant8x8);
                        band.scan = Some(&ZIGZAG_8X8);
                        band.transform_size = 8;
                    }
                    1 => {
                        band.transform = Some(TransformKind::RowSlant8);
                        band.scan = Some(&VERTICAL_SCAN_8X8);
                        band.transform_size = 8;
                    }
                    2 => {
                        band.transform = Some(TransformKind::ColSlant8);
                        band.scan = Some(&HORIZONTAL_SCAN_8X8);
                        band.transform_size = 8;
                    }
                    3 => {
                        band.transform = Some(TransformKind::Identity8x8);
                        band.scan = Some(&HORIZONTAL_SCAN_8X8);
                        band.transform_size = 8;
                    }
                    4 => {
                        band.transform = Some(TransformKind::Slant4x4);
                        band.scan = Some(&DIRECT_SCAN_4X4);
                        band.transform_size = 4;
                    }
                    _ => return None,
                }

                band.is_2d_trans = band
                    .transform
                    .is_some_and(TransformKind::is_2d_for_iv5);
                if band.transform_size != band.blk_size {
                    return None;
                }

                let quant_mat = if p == 0 {
                    if luma_bands > 1 { b + 1 } else { 0 }
                } else {
                    5
                };
                if band.blk_size == 8 {
                    if quant_mat >= 5 {
                        return None;
                    }
                    band.intra_base = &IV5_BASE_QUANT_8X8_INTRA[quant_mat];
                    band.inter_base = &IV5_BASE_QUANT_8X8_INTER[quant_mat];
                    band.intra_scale = Some(&IV5_SCALE_QUANT_8X8_INTRA[quant_mat]);
                    band.inter_scale = Some(&IV5_SCALE_QUANT_8X8_INTER[quant_mat]);
                } else {
                    band.intra_base = &IV5_BASE_QUANT_4X4_INTRA;
                    band.inter_base = &IV5_BASE_QUANT_4X4_INTER;
                    band.intra_scale = Some(&IV5_SCALE_QUANT_4X4_INTRA);
                    band.inter_scale = Some(&IV5_SCALE_QUANT_4X4_INTER);
                }

                if bits.read_bits(2)? != 0 {
                    return None;
                }
            }
        }

        for b in 0..chroma_bands {
            let b1 = &self.planes[1].bands[b].meta;
            let width = b1.width;
            let height = b1.height;
            let mb_size = b1.mb_size;
            let blk_size = b1.blk_size;
            let is_halfpel = b1.is_halfpel;
            let intra_base = b1.intra_base;
            let inter_base = b1.inter_base;
            let intra_scale = b1.intra_scale;
            let inter_scale = b1.inter_scale;
            let scan = b1.scan;
            let transform = b1.transform;
            let is_2d_trans = b1.is_2d_trans;
            let transform_size = b1.transform_size;

            let b2 = &mut self.planes[2].bands[b].meta;
            b2.width = width;
            b2.height = height;
            b2.mb_size = mb_size;
            b2.blk_size = blk_size;
            b2.is_halfpel = is_halfpel;
            b2.intra_base = intra_base;
            b2.inter_base = inter_base;
            b2.intra_scale = intra_scale;
            b2.inter_scale = inter_scale;
            b2.scan = scan;
            b2.transform = transform;
            b2.is_2d_trans = is_2d_trans;
            b2.transform_size = transform_size;
        }

        if blk_size_changed {
            setup_tiles(&mut self.planes, tile_width, tile_height)?;
        }

        if (self.gop_flags & 8) != 0 {
            if bits.read_bits(3)? != 0 {
                return None;
            }
            if bits.read_bit()? != 0 && !bits.skip_bits(24) {
                return None;
            }
        }

        bits.align_byte();
        if !bits.skip_bits(23) {
            return None;
        }
        if bits.read_bit()? != 0 {
            loop {
                let ext = bits.read_bits(16)?;
                if (ext & 0x8000) == 0 {
                    break;
                }
            }
        }
        bits.align_byte();
        Some(())
    }

    fn decode_pic_hdr(&mut self, bits: &mut LsbBitReader<'_>) -> Option<()> {
        if bits.read_bits(5)? != 0x1F {
            return None;
        }
        self.prev_frame_type = self.frame_type;
        let ft = bits.read_bits(3)?;
        if ft >= 5 {
            self.frame_type = IV5_INTRA;
            return None;
        }
        self.frame_type = ft as u8;
        self.frame_num = bits.read_bits(8)?;

        if self.frame_type == IV5_INTRA {
            if self.decode_gop_header(bits).is_none() {
                self.gop_invalid = true;
                return None;
            }
            self.gop_invalid = false;
        }

        if self.frame_type == IV5_INTER_SCAL && !self.is_scalable {
            self.frame_type = IV5_INTER;
            return None;
        }

        if self.frame_type != IV5_NULL {
            self.frame_flags = bits.read_bits(8)? as u8;
            self.pic_hdr_size = if (self.frame_flags & 1) != 0 {
                bits.read_bits(24)?
            } else {
                0
            };
            if (self.frame_flags & 0x10) != 0 {
                bits.read_bits(16)?;
            }
            if (self.frame_flags & 0x20) != 0 {
                Self::skip_hdr_extension(bits)?;
            }
            if !self
                .mb_vlc
                .decode_desc(bits, (self.frame_flags & 0x40) != 0, HuffKind::Mb)
            {
                return None;
            }
            if !bits.skip_bits(3) {
                return None;
            }
        }

        bits.align_byte();
        Some(())
    }

    fn switch_buffers(&mut self) {
        match self.prev_frame_type {
            IV5_INTRA | IV5_INTER => {
                self.buf_switch ^= 1;
                self.dst_buf = self.buf_switch;
                self.ref_buf = self.buf_switch ^ 1;
            }
            IV5_INTER_SCAL => {
                if !self.inter_scal {
                    self.ref2_buf = 2;
                    self.inter_scal = true;
                }
                std::mem::swap(&mut self.dst_buf, &mut self.ref2_buf);
                self.ref_buf = self.ref2_buf;
            }
            IV5_INTER_NOREF | IV5_NULL => {}
            _ => {}
        }

        match self.frame_type {
            IV5_INTRA => {
                self.buf_switch = 0;
                self.inter_scal = false;
                self.dst_buf = self.buf_switch;
                self.ref_buf = self.buf_switch ^ 1;
            }
            IV5_INTER => {
                self.inter_scal = false;
                self.dst_buf = self.buf_switch;
                self.ref_buf = self.buf_switch ^ 1;
            }
            _ => {}
        }
    }

    fn decode_band_hdr(&mut self, bits: &mut LsbBitReader<'_>, p: usize, b: usize) -> Option<()> {
        let band = &mut self.planes[p].bands[b].meta;
        let band_flags = bits.read_bits(8)? as u8;
        if (band_flags & 1) != 0 {
            band.is_empty = true;
            return Some(());
        }
        band.is_empty = false;

        if (self.frame_flags & 0x80) != 0 {
            bits.read_bits(24)?;
        }

        band.inherit_mv = (band_flags & 2) != 0;
        band.inherit_qdelta = (band_flags & 8) != 0;
        band.qdelta_present = (band_flags & 4) != 0;
        if !band.qdelta_present {
            band.inherit_qdelta = true;
        }

        band.num_corr = 0;
        if (band_flags & 0x10) != 0 {
            let nc = bits.read_bits(8)? as usize;
            if nc > 61 {
                return None;
            }
            band.num_corr = nc;
            for i in 0..nc * 2 {
                band.corr[i] = bits.read_bits(8)? as u8;
            }
        }

        band.rvmap_sel = if (band_flags & 0x40) != 0 {
            bits.read_bits(3)? as usize
        } else {
            8
        };

        if !band
            .blk_vlc
            .decode_desc(bits, (band_flags & 0x80) != 0, HuffKind::Block)
        {
            return None;
        }

        if bits.read_bit()? != 0 {
            bits.read_bits(16)?;
        }
        band.glob_quant = bits.read_bits(5)? as i32;

        if (band_flags & 0x20) != 0 {
            bits.align_byte();
            Self::skip_hdr_extension(bits)?;
        }

        bits.align_byte();
        Some(())
    }

    fn decode_mb_info(
        &self,
        bits: &mut LsbBitReader<'_>,
        band: &BandMeta,
        tile: &mut Tile,
        ref_mbs: Option<&[MbInfo]>,
        mv_scale: i32,
    ) -> Option<()> {
        if ref_mbs.is_none() && ((band.qdelta_present && band.inherit_qdelta) || band.inherit_mv) {
            return None;
        }
        if tile.num_mbs != mbs_per_tile(tile.width, tile.height, band.mb_size) {
            return None;
        }
        if let Some(rmbs) = ref_mbs
            && rmbs.len() < tile.num_mbs
        {
            return None;
        }

        let blks_per_mb = if band.mb_size != band.blk_size { 4 } else { 1 };
        let mb_vlc = self.mb_vlc.active.table();
        let row_offset = band.mb_size * band.pitch;
        let mut offs = tile.ypos * band.pitch + tile.xpos;
        let mut mv_x = 0i32;
        let mut mv_y = 0i32;
        let mut mb_idx = 0usize;

        let mut y = tile.ypos;
        while y < tile.ypos + tile.height {
            let mut mb_offset = offs;
            let mut x = tile.xpos;
            while x < tile.xpos + tile.width {
                let mb = &mut tile.mbs[mb_idx];
                mb.xpos = x;
                mb.ypos = y;
                mb.buf_offs = mb_offset;
                mb.b_mv_x = 0;
                mb.b_mv_y = 0;

                if bits.read_bit()? != 0 {
                    if self.frame_type == IV5_INTRA {
                        return None;
                    }
                    mb.mb_type = 1;
                    mb.cbp = 0;
                    mb.q_delta = 0;
                    if band.plane == 0 && band.band_num == 0 && (self.frame_flags & 8) != 0 {
                        let qd = bits.read_vlc(mb_vlc)?;
                        mb.q_delta = to_signed(qd as u32);
                    }
                    mb.mv_x = 0;
                    mb.mv_y = 0;
                    if band.inherit_mv
                        && let Some(rmbs) = ref_mbs
                    {
                        let rmb = &rmbs[mb_idx];
                        if mv_scale != 0 {
                            mb.mv_x = scale_mv(rmb.mv_x, mv_scale);
                            mb.mv_y = scale_mv(rmb.mv_y, mv_scale);
                        } else {
                            mb.mv_x = rmb.mv_x;
                            mb.mv_y = rmb.mv_y;
                        }
                    }
                } else {
                    if band.inherit_mv {
                        if let Some(rmbs) = ref_mbs {
                            mb.mb_type = rmbs[mb_idx].mb_type;
                        }
                    } else if self.frame_type == IV5_INTRA {
                        mb.mb_type = 0;
                    } else {
                        mb.mb_type = bits.read_bit()?;
                    }

                    mb.cbp = bits.read_bits(blks_per_mb)? as u8;
                    mb.q_delta = 0;
                    if band.qdelta_present {
                        if band.inherit_qdelta {
                            if let Some(rmbs) = ref_mbs {
                                mb.q_delta = rmbs[mb_idx].q_delta;
                            }
                        } else if mb.cbp != 0
                            || (band.plane == 0 && band.band_num == 0 && (self.frame_flags & 8) != 0)
                        {
                            let qd = bits.read_vlc(mb_vlc)?;
                            mb.q_delta = to_signed(qd as u32);
                        }
                    }

                    if mb.mb_type == 0 {
                        mb.mv_x = 0;
                        mb.mv_y = 0;
                    } else if band.inherit_mv {
                        if let Some(rmbs) = ref_mbs {
                            let rmb = &rmbs[mb_idx];
                            if mv_scale != 0 {
                                mb.mv_x = scale_mv(rmb.mv_x, mv_scale);
                                mb.mv_y = scale_mv(rmb.mv_y, mv_scale);
                            } else {
                                mb.mv_x = rmb.mv_x;
                                mb.mv_y = rmb.mv_y;
                            }
                        }
                    } else {
                        let dy = bits.read_vlc(mb_vlc)?;
                        mv_y += to_signed(dy as u32);
                        let dx = bits.read_vlc(mb_vlc)?;
                        mv_x += to_signed(dx as u32);
                        mb.mv_x = mv_x;
                        mb.mv_y = mv_y;
                    }
                }

                if mb.mb_type != 0 {
                    let shift = u32::from(band.is_halfpel);
                    let s = i32::from(band.is_halfpel);
                    let pitch = band.pitch as isize;
                    let start = x as isize
                        + (mb.mv_x >> shift) as isize
                        + (y as isize + (mb.mv_y >> shift) as isize) * pitch;
                    let end = x as isize
                        + ((mb.mv_x + s) >> shift) as isize
                        + band.mb_size as isize
                        - 1
                        + (y as isize + band.mb_size as isize - 1 + ((mb.mv_y + s) >> shift) as isize)
                            * pitch;
                    if start < 0 || end >= band.bufsize as isize {
                        return None;
                    }
                }

                mb_idx += 1;
                mb_offset += band.mb_size;
                x += band.mb_size;
            }
            offs += row_offset;
            y += band.mb_size;
        }

        bits.align_byte();
        Some(())
    }

    fn decode_band(&mut self, bits: &mut LsbBitReader<'_>, p: usize, b: usize) -> Option<()> {
        let luma_bands = self.pic_conf.luma_bands;
        {
            let bs = &mut self.planes[p].bands[b];
            bs.ensure_buf(self.dst_buf, luma_bands)?;
            bs.ensure_buf(self.ref_buf, luma_bands)?;
        }

        self.decode_band_hdr(bits, p, b)?;
        if self.planes[p].bands[b].meta.is_empty {
            return None;
        }

        let mv_scale = (self.planes[0].bands[0].meta.mb_size as i32 >> 3)
            - (self.planes[p].bands[b].meta.mb_size as i32 >> 3);

        let mut rvmap = RVMAP_TABS[self.planes[p].bands[b].meta.rvmap_sel];
        let num_corr = self.planes[p].bands[b].meta.num_corr;
        if num_corr > 0 {
            let corr = self.planes[p].bands[b].meta.corr;
            apply_rvmap_corrections(&mut rvmap, &corr[..num_corr * 2]);
        }

        let num_tiles = self.planes[p].bands[b].tiles.len();
        let mut pos = bits.bit_pos();

        for t in 0..num_tiles {
            if self.planes[p].bands[b].tiles[t].mb_size != self.planes[p].bands[b].meta.mb_size {
                return None;
            }
            let is_empty = bits.read_bit()? != 0;

            let mut tile = std::mem::take(&mut self.planes[p].bands[b].tiles[t]);
            tile.is_empty = is_empty;

            let res = if tile.is_empty {
                let (bs, ref_mbs) = split_band_with_ref(&mut self.planes, p, b, t);
                let guard = borrow_band_bufs(&mut bs.bufs, self.dst_buf, self.ref_buf, None);
                guard.and_then(|g| {
                    process_empty_tile(&bs.meta, &mut tile, ref_mbs, g.dst, g.ref1, mv_scale)
                })
            } else {
                (|| -> Option<()> {
                    let dsz = dec_tile_data_size(bits)?;
                    if dsz == 0 {
                        return None;
                    }
                    tile.data_size = dsz;

                    if p == 0 && b == 0 {
                        self.decode_mb_info(
                            bits,
                            &self.planes[0].bands[0].meta,
                            &mut tile,
                            None,
                            mv_scale,
                        )?;
                    } else {
                        self.decode_mb_info(
                            bits,
                            &self.planes[p].bands[b].meta,
                            &mut tile,
                            Some(self.planes[0].bands[0].tiles[t].mbs.as_slice()),
                            mv_scale,
                        )?;
                    }

                    let bs = &mut self.planes[p].bands[b];
                    let guard = borrow_band_bufs(&mut bs.bufs, self.dst_buf, self.ref_buf, None)?;
                    decode_blocks(
                        bits,
                        &bs.meta,
                        &tile,
                        guard.dst,
                        guard.ref1,
                        None,
                        &rvmap,
                        false,
                    )?;
                    if ((bits.bit_pos() - pos) >> 3) != tile.data_size {
                        return None;
                    }
                    pos += tile.data_size << 3;
                    Some(())
                })()
            };

            self.planes[p].bands[b].tiles[t] = tile;
            res?;
        }

        bits.align_byte();
        Some(())
    }
}

impl FrameCodec for Indeo5Decoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let mut bits = LsbBitReader::new(packet);
        self.decode_pic_hdr(&mut bits)?;
        if self.gop_invalid
            || (self.gop_flags & IV5_IS_PROTECTED) != 0
            || self.planes[0].bands.is_empty()
        {
            return None;
        }

        self.switch_buffers();

        if self.frame_type != IV5_NULL {
            self.buf_invalid[self.dst_buf] = true;
            for p in 0..3 {
                let nb = self.planes[p].bands.len();
                for b in 0..nb {
                    self.decode_band(&mut bits, p, b)?;
                }
            }
            self.buf_invalid[self.dst_buf] = false;
        } else {
            if self.is_scalable {
                return None;
            }
            for p in 0..3 {
                self.planes[p].bands[0].bufs[self.dst_buf].as_ref()?;
            }
        }

        if self.buf_invalid[self.dst_buf] || self.frame_type == IV5_NULL {
            return None;
        }

        assemble_yuv_frame(&self.planes, self.dst_buf, self.is_scalable, false)
    }

    fn reset_codec(&mut self) {
        self.gop_invalid = true;
        self.frame_type = 0;
        self.prev_frame_type = 0;
        self.buf_switch = 0;
        self.inter_scal = false;
        self.dst_buf = 0;
        self.ref_buf = 0;
        self.ref2_buf = 0;
        self.buf_invalid = [true; 4];
        self.mb_vlc.reset(HuffKind::Mb);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::containers;
    use crate::decoders::video::{self, FieldOrder, PicturePlanes, VideoColour};
    use crate::decoders::video::classic::ClassicVideoCodec;
    use crate::io::FileSource;
    use crate::media::{Container, TrackKind};
    use std::path::Path;
    use std::process::Command;
    use std::sync::Arc;

    fn dummy_config(codec: ClassicVideoCodec, tag: &str, w: usize, h: usize) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec,
            tag: tag.to_string(),
            width: w,
            height: h,
            bit_count: 24,
            extra: Vec::new(),
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn empty_and_malformed_packets_do_not_panic() {
        let mut iv4 =
            Indeo4Decoder::new(&dummy_config(ClassicVideoCodec::Indeo4, "IV41", 320, 240)).unwrap();
        assert!(iv4.decode_frame(&[], true).is_none());
        assert!(iv4.decode_frame(&[0xFF; 16], true).is_none());
        iv4.reset_codec();

        let mut iv5 =
            Indeo5Decoder::new(&dummy_config(ClassicVideoCodec::Indeo5, "IV50", 240, 180)).unwrap();
        assert!(iv5.decode_frame(&[], true).is_none());
        assert!(iv5.decode_frame(&[0xFF; 16], true).is_none());
        iv5.reset_codec();
    }

    #[test]
    fn bit_reader_and_vlc_roundtrip() {
        // Cross-byte LSB-first reads, peek, align, and VLC decoding.
        let data = [0b1011_0100u8, 0b0101_1100u8, 0xA5u8];
        let mut r = LsbBitReader::new(&data);
        assert_eq!(r.bits_left(), 24);
        assert_eq!(r.read_bits(4), Some(0b0100));
        assert_eq!(r.read_bits(8), Some(0b1100_1011));
        r.align_byte();
        assert_eq!(r.byte_offset(), 2);
        assert_eq!(r.read_bits(8), Some(0xA5));
        assert_eq!(r.bits_left(), 0);
        assert_eq!(r.read_bit(), None);

        // Default block table 7: row 0 has xbits=3, len=4; 0b0010 -> rev4(0b0010)=4, 0b0000 -> 0.
        let vlc_bytes = [0b0000_0010u8];
        let mut vr = LsbBitReader::new(&vlc_bytes);
        let slot = HuffSlot::new(HuffKind::Block);
        assert_eq!(vr.read_vlc(slot.active.table()), Some(4));
        assert_eq!(vr.read_vlc(slot.active.table()), Some(0));

        assert_eq!(to_signed(0), 0);
        assert_eq!(to_signed(1), 1);
        assert_eq!(to_signed(2), -1);
        assert_eq!(to_signed(3), 2);
        assert_eq!(to_signed(4), -2);
    }

    #[test]
    fn custom_huffman_descriptor_validation_and_decoding() {
        let mut slot = HuffSlot::new(HuffKind::Mb);
        // sel = 7 (custom), num_rows = 0 -> invalid
        let bad = [0b0000_1111u8];
        let mut r_bad = LsbBitReader::new(&bad);
        assert!(!slot.decode_desc(&mut r_bad, true, HuffKind::Mb));

        // sel = 7 (custom), num_rows = 2, xbits = [1, 1] -> codes:
        // row 0: len 2 (0b00, 0b01 -> sym 0, 1)
        // row 1: len 2 (0b10, 0b11 -> sym 2, 3)
        // Bits LSB-first: desc_coded handled by caller, so:
        // sel=7 (3 bits: 111), num_rows=2 (4 bits: 0010), xbits[0]=1 (4 bits: 0001), xbits[1]=1 (4 bits: 0001)
        // bit stream: 111 | 0100 | 1000 | 1000 -> byte0 = 0b0_0100_111 = 0x27, byte1 = 0b001_0001_1? Wait:
        // bits 0..2 = 0b111 (7)
        // bits 3..6 = 0b0010 (2) -> byte0[3..6] = 0010 -> byte0 = 0b0001_0111 = 0x17
        // bits 7..10 = 0b0001 (1) -> byte0[7] = 1 (0x97), byte1[0..2] = 000
        // bits 11..14 = 0b0001 (1) -> byte1[3..6] = 0001 -> byte1 = 0b0000_1000 = 0x08
        let custom_desc = [0x97u8, 0x08u8];
        let mut r_ok = LsbBitReader::new(&custom_desc);
        assert!(slot.decode_desc(&mut r_ok, true, HuffKind::Mb));

        // Decode codeword for sym 3 (MSB 0b11 -> LE 0b11) and sym 1 (MSB 0b01 -> LE 0b10)
        let payload = [0b00_00_10_11u8];
        let mut pr = LsbBitReader::new(&payload);
        assert_eq!(pr.read_vlc(slot.active.table()), Some(3));
        assert_eq!(pr.read_vlc(slot.active.table()), Some(1));
    }

    #[test]
    fn slant_haar_identity_and_dct_transforms() {
        let mut coeffs = [0i32; 64];
        coeffs[0] = 64;
        let col_flags = [1, 0, 0, 0, 0, 0, 0, 0];

        let mut out_slant = [0i16; 64];
        TransformKind::Slant8x8.inverse(&coeffs, &mut out_slant, 0, 8, &col_flags);
        let mut out_slant_dc = [0i16; 64];
        TransformKind::Slant8x8.dc_only(64, &mut out_slant_dc, 0, 8, 8);
        assert_eq!(out_slant, out_slant_dc);
        assert!(out_slant.iter().all(|&v| v == 32));

        let mut out_haar = [0i16; 64];
        TransformKind::Haar8x8.inverse(&coeffs, &mut out_haar, 0, 8, &col_flags);
        let mut out_haar_dc = [0i16; 64];
        TransformKind::Haar8x8.dc_only(64, &mut out_haar_dc, 0, 8, 8);
        assert_eq!(out_haar, out_haar_dc);
        assert!(out_haar.iter().all(|&v| v == 8));

        let mut out_slant4 = [0i16; 16];
        TransformKind::Slant4x4.inverse(&coeffs, &mut out_slant4, 0, 4, &col_flags);
        assert!(out_slant4.iter().all(|&v| v == 32));

        let mut out_haar4 = [0i16; 16];
        TransformKind::Haar4x4.inverse(&coeffs, &mut out_haar4, 0, 4, &col_flags);
        assert!(out_haar4.iter().all(|&v| v == 8));

        let mut out_row_slant = [0i16; 64];
        TransformKind::RowSlant8.inverse(&coeffs, &mut out_row_slant, 0, 8, &col_flags);
        let mut out_row_dc = [0i16; 64];
        TransformKind::RowSlant8.dc_only(64, &mut out_row_dc, 0, 8, 8);
        assert_eq!(out_row_slant, out_row_dc);

        let mut out_col_slant = [0i16; 64];
        TransformKind::ColSlant8.inverse(&coeffs, &mut out_col_slant, 0, 8, &col_flags);
        let mut out_col_dc = [0i16; 64];
        TransformKind::ColSlant8.dc_only(64, &mut out_col_dc, 0, 8, 8);
        assert_eq!(out_col_slant, out_col_dc);

        let mut out_id = [0i16; 64];
        TransformKind::Identity8x8.inverse(&coeffs, &mut out_id, 0, 8, &col_flags);
        assert_eq!(out_id[0], 64);
        assert!(out_id[1..].iter().all(|&v| v == 0));

        let mut out_dct8 = [0i16; 64];
        TransformKind::Dct8x8.inverse(&coeffs, &mut out_dct8, 0, 8, &col_flags);
        assert!(out_dct8.iter().all(|&v| v == 8));
    }

    #[test]
    fn wavelet_recompose_handles_even_and_odd_sizes() {
        // Odd 5x3 plane with zero high-pass bands.
        let b0 = vec![10i16; 16]; // pitch=4
        let zeros = vec![0i16; 16];
        let mut dst_haar = vec![0u8; 5 * 3];
        recompose_haar([&b0, &zeros, &zeros, &zeros], 4, 5, 3, &mut dst_haar);
        // (10 + 2) >> 2 + 128 = 3 + 128 = 131
        assert!(dst_haar.iter().all(|&v| v == 131));

        let mut dst_53 = vec![0u8; 5 * 3];
        recompose_53([&b0, &zeros, &zeros, &zeros], 4, 5, 3, &mut dst_53);
        // (10 * 16) >> 6 + 128 = 2 + 128 = 130
        assert!(dst_53.iter().all(|&v| v == 130));
    }

    #[test]
    fn motion_compensation_halfpel_and_bidir() {
        let ref1 = [
            10i16, 20, 30, 40, 50,
            20, 40, 60, 80, 100,
            0, 0, 0, 0, 0,
            0, 0, 0, 0, 0,
            0, 0, 0, 0, 0,
        ];
        let ref2 = [100i16; 25];
        let mut dst = [4i16; 25];

        // Bilinear half-pel (mc_type = 3) at (0,0) on 4x4 block: top-left = (10+20+20+40)>>2 = 22.
        mc_single(
            &mut dst,
            0,
            McRef { buf: &ref1, offs: 0, mc_type: 3 },
            5,
            4,
            false,
        );
        assert_eq!(dst[0], 22);

        // Bidirectional average with delta (+4): (22 + 100) >> 1 + 4 = 65.
        dst[0] = 4;
        mc_avg(
            &mut dst,
            0,
            McRef { buf: &ref1, offs: 0, mc_type: 3 },
            McRef { buf: &ref2, offs: 0, mc_type: 0 },
            5,
            4,
            true,
        );
        assert_eq!(dst[0], 65);
    }

    #[test]
    fn rvmap_correction_swaps_eob_and_esc() {
        let mut map = RVMAP_TABS[0];
        let orig_eob = map.eob_sym;
        let orig_esc = map.esc_sym;
        apply_rvmap_corrections(&mut map, &[orig_eob, 10, orig_esc, 12]);
        assert_eq!(map.eob_sym, 10);
        assert_eq!(map.esc_sym, 12);
        apply_rvmap_corrections(&mut map, &[orig_eob, 10, orig_esc, 12]);
        assert_eq!(map.eob_sym, orig_eob);
        assert_eq!(map.esc_sym, orig_esc);
    }

    #[test]
    fn oracle_iv41_and_iv50_bit_exact() {
        let Ok(oracle_bin) = std::env::var("DOVO_ORACLE_BIN") else {
            return;
        };
        let oracle_path = Path::new(&oracle_bin);
        if !oracle_path.exists() {
            return;
        }
        let home = std::env::var("HOME").unwrap_or_default();
        let iv41_path =
            Path::new(&home).join("Desktop/vecvel/dovo-test-media/video/iv41/indeo41-partial.avi");
        let iv50_path = Path::new(&home)
            .join("Desktop/vecvel/dovo-test-media/video/iv50/Educ_Movie_DeadlyForce.avi");

        if iv41_path.exists() {
            verify_avi_against_oracle(&iv41_path, oracle_path, 100);
        }
        if iv50_path.exists() {
            verify_avi_against_oracle(&iv50_path, oracle_path, 133);
        }
    }

    fn verify_avi_against_oracle(path: &Path, oracle_path: &Path, expected_frames: usize) {
        let src = Arc::new(FileSource::open(path).expect("open avi"));
        let mut reader = containers::open(src, Container::Avi, "avi").expect("AviReader");
        let track = reader
            .tracks()
            .iter()
            .find(|t| t.kind == TrackKind::Video)
            .cloned()
            .expect("video track");
        let cfg = crate::decoders::video::classic::parse_config(&track).expect("parse_config");
        let mut codec: Box<dyn FrameCodec> = match cfg.codec {
            ClassicVideoCodec::Indeo4 => Box::new(Indeo4Decoder::new(&cfg).unwrap()),
            ClassicVideoCodec::Indeo5 => Box::new(Indeo5Decoder::new(&cfg).unwrap()),
            other => panic!("unexpected codec {other:?}"),
        };

        let mut high_level = video::open(&track).expect("video::open");

        let mut actual_raw = Vec::new();
        let mut decoded_count = 0usize;
        while let Some(pkt) = reader.next_packet() {
            if pkt.track != track.number {
                continue;
            }
            let hl_pics = high_level.decode(&pkt.data, pkt.pts_ns, pkt.dts_ns, pkt.keyframe);
            if let Some(frame) = codec.decode_frame(&pkt.data, pkt.keyframe) {
                assert_eq!(frame.layout, FrameLayout::Yuv { shift_x: 2, shift_y: 2 });
                assert_eq!(frame.depth, 8);
                assert_eq!(hl_pics.len(), 1);
                assert!(matches!(hl_pics[0].planes, PicturePlanes::U8 { .. }));
                actual_raw.extend_from_slice(&frame.raw_bytes());
                decoded_count += 1;
            } else {
                assert!(hl_pics.is_empty());
            }
        }
        assert_eq!(
            decoded_count,
            expected_frames,
            "frame count mismatch for {}",
            path.display()
        );

        let out = Command::new(oracle_path)
            .args([
                "-v",
                "error",
                "-vsync",
                "passthrough",
                "-i",
                path.to_str().unwrap(),
                "-f",
                "rawvideo",
                "-pix_fmt",
                "yuv410p",
                "-",
            ])
            .output()
            .expect("run oracle binary");
        let expected_raw = out.stdout;
        assert_eq!(
            actual_raw.len(),
            expected_raw.len(),
            "byte length mismatch for {}",
            path.display()
        );
        let frame_bytes =
            cfg.width * cfg.height + 2 * (cfg.width.div_ceil(4) * cfg.height.div_ceil(4));
        for f in 0..decoded_count {
            let s = f * frame_bytes;
            let e = s + frame_bytes;
            assert_eq!(
                &actual_raw[s..e],
                &expected_raw[s..e],
                "frame {f} mismatch in {}",
                path.display()
            );
        }
    }
}
