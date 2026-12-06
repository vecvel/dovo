//! Block geometry and padded bottom-up frame stores for Theora I.

use super::headers::TheoraInfo;
use super::tables::{MACROBLOCK_ORDER, SUPERBLOCK_ORDER};

#[derive(Clone, Copy, Debug)]
pub(crate) struct TheoraPlane {
    pub(crate) width: usize,
    pub(crate) height: usize,
    pub(crate) blocks_wide: usize,
    pub(crate) blocks_high: usize,
    /// Index of the plane's first block in raster block numbering (all planes back to back).
    pub(crate) first_block: usize,
}

pub(crate) struct TheoraLayout {
    pub(crate) planes: [TheoraPlane; 3],
    pub(crate) block_count: usize,
    pub(crate) superblock_count: usize,
    pub(crate) macroblock_count: usize,
    /// Chroma blocks per macroblock and plane (`1`, `2`, or `4`).
    pub(crate) chroma_per_macroblock: usize,
    /// All blocks (raster numbering) in coded order.
    pub(crate) coded_order: Vec<i32>,
    /// Each superblock's range in `coded_order` (`superblock_count + 1` entries).
    pub(crate) superblock_start: Vec<usize>,
    /// The four luma blocks of each macroblock, in raster order (bottom-left first).
    pub(crate) macroblock_luma: Vec<usize>,
    /// Chroma blocks of each macroblock: Cb then Cr, `chroma_per_macroblock` each, in raster order.
    pub(crate) macroblock_chroma: Vec<usize>,
    /// The macroblock (coded order) each block belongs to.
    pub(crate) block_macroblock: Vec<usize>,
}

impl TheoraLayout {
    pub(crate) fn new(info: &TheoraInfo) -> Self {
        let sx = info.chroma_shift_x();
        let sy = info.chroma_shift_y();
        let luma_wide = info.frame_width_mbs * 2;
        let luma_high = info.frame_height_mbs * 2;
        let mut planes = [TheoraPlane {
            width: 0,
            height: 0,
            blocks_wide: 0,
            blocks_high: 0,
            first_block: 0,
        }; 3];
        let mut first = 0usize;
        for (pli, slot) in planes.iter_mut().enumerate() {
            let bw = if pli == 0 { luma_wide } else { luma_wide >> sx };
            let bh = if pli == 0 { luma_high } else { luma_high >> sy };
            *slot = TheoraPlane {
                width: bw * 8,
                height: bh * 8,
                blocks_wide: bw,
                blocks_high: bh,
                first_block: first,
            };
            first += bw * bh;
        }
        let block_count = first;
        let chroma_per_macroblock = (2 >> sx) * (2 >> sy);

        let mut superblock_count = 0usize;
        for p in &planes {
            superblock_count += p.blocks_wide.div_ceil(4) * p.blocks_high.div_ceil(4);
        }
        let mut coded_order = vec![0i32; block_count];
        let mut superblock_start = vec![0usize; superblock_count + 1];
        let mut coded = 0usize;
        let mut sbi = 0usize;
        for p in &planes {
            for sby in 0..p.blocks_high.div_ceil(4) {
                for sbx in 0..p.blocks_wide.div_ceil(4) {
                    superblock_start[sbi] = coded;
                    sbi += 1;
                    for &(x, y) in &SUPERBLOCK_ORDER {
                        let bx = sbx * 4 + x;
                        let by = sby * 4 + y;
                        if bx < p.blocks_wide && by < p.blocks_high {
                            coded_order[coded] = (p.first_block + by * p.blocks_wide + bx) as i32;
                            coded += 1;
                        }
                    }
                }
            }
        }
        superblock_start[sbi] = coded;

        let macroblock_count = info.frame_width_mbs * info.frame_height_mbs;
        let mut macroblock_luma = vec![0usize; macroblock_count * 4];
        let mut macroblock_chroma = vec![0usize; macroblock_count * 2 * chroma_per_macroblock];
        let mut block_macroblock = vec![0usize; block_count];
        let luma = planes[0];
        let mut mbi = 0usize;
        let cw = 2 >> sx;
        let ch = 2 >> sy;
        for sby in 0..luma.blocks_high.div_ceil(4) {
            for sbx in 0..luma.blocks_wide.div_ceil(4) {
                for &(qx, qy) in &MACROBLOCK_ORDER {
                    let mbx = sbx * 2 + qx;
                    let mby = sby * 2 + qy;
                    if mbx >= info.frame_width_mbs || mby >= info.frame_height_mbs {
                        continue;
                    }
                    for i in 0..4usize {
                        let b = luma.first_block
                            + (mby * 2 + (i >> 1)) * luma.blocks_wide
                            + mbx * 2
                            + (i & 1);
                        macroblock_luma[mbi * 4 + i] = b;
                        block_macroblock[b] = mbi;
                    }
                    for pli in 1..=2usize {
                        let p = planes[pli];
                        for i in 0..chroma_per_macroblock {
                            let bx = mbx * cw + (i % cw);
                            let by = mby * ch + (i / cw);
                            let b = p.first_block + by * p.blocks_wide + bx;
                            macroblock_chroma[(mbi * 2 + pli - 1) * chroma_per_macroblock + i] = b;
                            block_macroblock[b] = mbi;
                        }
                    }
                    mbi += 1;
                }
            }
        }

        Self {
            planes,
            block_count,
            superblock_count,
            macroblock_count,
            chroma_per_macroblock,
            coded_order,
            superblock_start,
            macroblock_luma,
            macroblock_chroma,
            block_macroblock,
        }
    }
}

/// One reconstructed frame: three planes with replicated borders, rows stored bottom-up.
pub(crate) struct TheoraFrame {
    pub(crate) storage: Vec<u8>,
    /// Offset in `storage` of the bottom-left sample of each plane.
    pub(crate) origin: [usize; 3],
    pub(crate) stride: [usize; 3],
    widths: [usize; 3],
    heights: [usize; 3],
}

impl TheoraFrame {
    pub(crate) const PAD: usize = 32;

    pub(crate) fn new(planes: &[TheoraPlane; 3]) -> Self {
        let mut total = 0usize;
        let mut stride = [0usize; 3];
        let mut origin = [0usize; 3];
        let mut widths = [0usize; 3];
        let mut heights = [0usize; 3];
        for (i, p) in planes.iter().enumerate() {
            let s = (p.width + 2 * Self::PAD + 15) & !15;
            stride[i] = s;
            origin[i] = total + Self::PAD * s + Self::PAD;
            total += s * (p.height + 2 * Self::PAD);
            widths[i] = p.width;
            heights[i] = p.height;
        }
        Self {
            storage: vec![0u8; total],
            origin,
            stride,
            widths,
            heights,
        }
    }

    /// Replicates `pli`'s edge samples into its padding so motion vectors may point outside.
    pub(crate) fn extend_borders(&mut self, pli: usize) {
        let pad = Self::PAD;
        let w = self.widths[pli];
        let h = self.heights[pli];
        let s = self.stride[pli];
        let o = self.origin[pli];
        for y in 0..h {
            let row = o + y * s;
            let left_val = self.storage[row];
            let right_val = self.storage[row + w - 1];
            self.storage[row - pad..row].fill(left_val);
            self.storage[row + w..row + w + pad].fill(right_val);
        }
        let full = w + 2 * pad;
        let bottom = o - pad;
        let top = o + (h - 1) * s - pad;
        for k in 1..=pad {
            let dst_b = bottom - k * s;
            self.storage.copy_within(bottom..bottom + full, dst_b);
            let dst_t = top + k * s;
            self.storage.copy_within(top..top + full, dst_t);
        }
    }
}
