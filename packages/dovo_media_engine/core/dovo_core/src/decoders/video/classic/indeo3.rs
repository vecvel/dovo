//! Indeo 3 (`IV31`, `IV32`) video decoder.
//!
//! Decodes 4:1:0 pictures of 7-bit samples using recursive binary cell splitting, dual-buffer
//! motion compensation, and vector-quantized two-pixel delta refinement tables.

use crate::io;

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};
use super::tables::{
    INDEO3_DELTAS, INDEO3_DOUBLED_DELTAS, INDEO3_QUAD_BASES, INDEO3_TABLE_SIZES,
    INDEO3_TABLE_STARTS,
};

const REQUANT: [[u8; 128]; 8] = build_requant();

const fn build_requant() -> [[u8; 128]; 8] {
    const OFFSETS: [i32; 8] = [1, 1, 2, -3, -3, 3, 4, 4];
    const DELTAS: [i32; 8] = [0, 1, 0, 4, 4, 1, 0, 1];
    let mut t = [[0u8; 128]; 8];
    let mut i = 0;
    while i < 8 {
        let step = (i as i32) + 2;
        let mut j = 0;
        while j < 128 {
            let v = ((j as i32 + OFFSETS[i]) / step) * step + DELTAS[i];
            t[i][j] = v as u8;
            j += 1;
        }
        i += 1;
    }
    t[0][127] = 126;
    t[1][119] = 118;
    t[1][120] = 118;
    t[2][126] = 124;
    t[2][127] = 124;
    t[6][124] = 120;
    t[6][125] = 120;
    t[6][126] = 120;
    t[6][127] = 120;
    t[1][7] = 10;
    t[4][8] = 10;
    t
}

struct Plane {
    /// Two alternating frame buffers. Row 0 begins at offset `pitch`; the first `pitch` bytes
    /// hold `0x40` as the top intra-prediction row.
    buffers: [Vec<u8>; 2],
    pitch: usize,
    width: usize,
    height: usize,
}

#[derive(Clone, Copy, Default)]
struct Cell {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    vq_tree: bool,
    vector: Option<(isize, isize)>,
}

struct BitReader<'a> {
    bytes: &'a [u8],
    position: usize,
}

impl<'a> BitReader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, position: 0 }
    }

    #[inline]
    fn bits_left(&self) -> usize {
        (self.bytes.len() * 8).saturating_sub(self.position)
    }

    #[inline]
    fn skip(&mut self, n: usize) {
        self.position = self.position.saturating_add(n);
    }

    #[inline]
    fn bit_at(&self, pos: usize) -> usize {
        let byte = pos >> 3;
        if byte < self.bytes.len() {
            ((self.bytes[byte] >> (7 - (pos & 7))) & 1) as usize
        } else {
            0
        }
    }

    #[inline]
    fn read_2(&mut self) -> usize {
        let a = self.bit_at(self.position);
        let b = self.bit_at(self.position + 1);
        self.position += 2;
        (a << 1) | b
    }
}

struct PlaneStream<'a> {
    data: &'a [u8],
    bits: BitReader<'a>,
    data_start: usize,
    next_data: usize,
    pending_skip: usize,
    need_resync: bool,
    vectors: Vec<(isize, isize)>,
}

impl<'a> PlaneStream<'a> {
    #[inline]
    fn resync(&mut self) {
        if self.need_resync && (self.bits.position & 7) == 0 {
            self.bits.skip(self.pending_skip);
            self.pending_skip = 0;
            self.need_resync = false;
        }
    }

    #[inline]
    fn advance(&mut self, n: usize) {
        self.pending_skip += n;
        self.need_resync = true;
    }

    /// Updates `next_data` to the byte boundary following the current bit position.
    #[inline]
    fn sync_data(&mut self) {
        if !self.need_resync {
            self.next_data = self.data_start + ((self.bits.position + 7) >> 3);
        }
    }
}

/// Decoder for Indeo 3 (`IV31` / `IV32`) video streams.
pub struct Indeo3Decoder {
    planes: Vec<Plane>,
    width: usize,
    height: usize,
    selected: usize,
    cb_offset: usize,
    alt_quant: [u8; 16],
}

impl Indeo3Decoder {
    pub fn new(config: &ClassicVideoConfig) -> Option<Self> {
        let mut dec = Self {
            planes: Vec::new(),
            width: 0,
            height: 0,
            selected: 0,
            cb_offset: 0,
            alt_quant: [0u8; 16],
        };
        if !dec.allocate(config.width, config.height) {
            return None;
        }
        Some(dec)
    }

    fn allocate(&mut self, w: usize, h: usize) -> bool {
        let lw = (w + 1) & !1;
        let lh = (h + 1) & !1;
        if !(16..=640).contains(&lw) || !(16..=480).contains(&lh) {
            return false;
        }
        self.planes.clear();
        self.width = lw;
        self.height = lh;
        let cw = ((lw >> 2) + 3) & !3;
        let ch = ((lh >> 2) + 3) & !3;
        for p in 0..3 {
            let pw = if p == 0 { lw } else { cw };
            let ph = if p == 0 { lh } else { ch };
            let pitch = (pw + 15) & !15;
            // Room for the top prediction row and 8-byte accesses past the last row.
            let size = pitch * (ph + 1) + 64;
            let make_buf = || {
                let mut b = vec![0u8; size];
                b[..pitch].fill(0x40);
                b
            };
            self.planes.push(Plane {
                buffers: [make_buf(), make_buf()],
                pitch,
                width: pw,
                height: ph,
            });
        }
        true
    }

    fn decode_plane(&mut self, p: usize, slice: &[u8], strip: usize) -> bool {
        if slice.len() < 4 {
            return false;
        }
        let count = io::u32_le(slice, 0) as usize;
        if count > 256 || count * 2 > slice.len() - 4 {
            return false;
        }
        let mut vectors = Vec::with_capacity(count);
        for i in 0..count {
            let vy = slice[4 + 2 * i] as i8 as isize;
            let vx = slice[5 + 2 * i] as i8 as isize;
            vectors.push((vy, vx));
        }
        let tree_start = 4 + count * 2;
        let mut stream = PlaneStream {
            data: slice,
            bits: BitReader::new(&slice[tree_start..]),
            data_start: tree_start,
            next_data: tree_start,
            pending_skip: 0,
            need_resync: false,
            vectors,
        };
        let mut cell = Cell {
            width: self.planes[p].width >> 2,
            height: self.planes[p].height >> 2,
            ..Cell::default()
        };
        self.parse(p, &mut stream, 2, &mut cell, 20, strip)
    }

    fn parse(
        &mut self,
        p: usize,
        stream: &mut PlaneStream<'_>,
        code: usize,
        parent: &mut Cell,
        depth: usize,
        strip: usize,
    ) -> bool {
        if depth == 0 {
            return false;
        }
        let mut cell = *parent;
        if code == 0 {
            cell.height = half(parent.height);
            parent.y += cell.height;
            if parent.height <= cell.height || cell.height == 0 {
                return false;
            }
            parent.height -= cell.height;
        } else if code == 1 {
            if cell.width > strip {
                cell.width = if cell.width <= (strip << 1) {
                    strip
                } else {
                    2 * strip
                };
            } else {
                cell.width = half(parent.width);
            }
            parent.x += cell.width;
            if parent.width <= cell.width || cell.width == 0 {
                return false;
            }
            parent.width -= cell.width;
        }

        let plane_w_blocks = self.planes[p].width >> 2;
        let plane_h_blocks = self.planes[p].height >> 2;
        let cell_fits = |c: &Cell| -> bool {
            c.x + c.width <= plane_w_blocks && c.y + c.height <= plane_h_blocks
        };

        while stream.bits.bits_left() >= 2 {
            stream.resync();
            let next = stream.bits.read_2();
            match next {
                0 | 1 => {
                    if !self.parse(p, stream, next, &mut cell, depth - 1, strip) {
                        return false;
                    }
                }
                2 => {
                    if !cell.vq_tree {
                        cell.vector = None;
                        cell.vq_tree = true;
                    } else {
                        stream.resync();
                        let null = stream.bits.read_2();
                        if null >= 2 || !cell_fits(&cell) || cell.vector.is_none() {
                            return false;
                        }
                        return self.copy_cell(p, &cell);
                    }
                }
                _ => {
                    if !cell.vq_tree {
                        stream.sync_data();
                        if stream.next_data >= stream.data.len() {
                            return false;
                        }
                        let index = stream.data[stream.next_data] as usize;
                        stream.next_data += 1;
                        if index >= stream.vectors.len() {
                            return false;
                        }
                        cell.vector = Some(stream.vectors[index]);
                        cell.vq_tree = true;
                        stream.advance(8);
                    } else {
                        stream.sync_data();
                        if !cell_fits(&cell) {
                            return false;
                        }
                        let Some(used) = self.decode_cell(p, stream, &cell) else {
                            return false;
                        };
                        stream.advance(used << 3);
                        stream.next_data += used;
                        return true;
                    }
                }
            }
        }
        false
    }

    fn copy_cell(&mut self, p: usize, cell: &Cell) -> bool {
        let plane = &mut self.planes[p];
        let (vy, vx) = cell.vector.unwrap_or((0, 0));
        let y0 = (cell.y << 2) as isize + vy;
        let x0 = (cell.x << 2) as isize + vx;
        let y1 = ((cell.y + cell.height) << 2) as isize + vy;
        let x1 = ((cell.x + cell.width) << 2) as isize + vx;
        if y0 < -1 || x0 < 0 || y1 > plane.height as isize || x1 > plane.width as isize {
            return false;
        }
        let pitch = plane.pitch;
        let dst_off = pitch + (cell.y << 2) * pitch + (cell.x << 2);
        let src_off = ((y0 + 1) as usize) * pitch + (x0 as usize);
        let count = cell.width << 2;
        let (b0, b1) = plane.buffers.split_at_mut(1);
        let (dst, src) = if self.selected == 0 {
            (&mut b0[0], &b1[0])
        } else {
            (&mut b1[0], &b0[0])
        };
        for row in 0..(cell.height << 2) {
            let d = dst_off + row * pitch;
            let s = src_off + row * pitch;
            dst[d..d + count].copy_from_slice(&src[s..s + count]);
        }
        true
    }

    fn decode_cell(
        &mut self,
        p: usize,
        stream: &PlaneStream<'_>,
        cell: &Cell,
    ) -> Option<usize> {
        if stream.next_data >= stream.data.len() {
            return None;
        }
        let mut at = stream.next_data;
        let code = stream.data[at] as usize;
        at += 1;
        let mode = code >> 4;
        let mut vq = code & 0xF;

        let (primary, secondary) = if mode == 1 || mode == 4 {
            let q = self.alt_quant[vq] as usize;
            ((q >> 4) + self.cb_offset, (q & 0xF) + self.cb_offset)
        } else {
            vq += self.cb_offset;
            (vq, vq)
        };
        if primary >= 24 || secondary >= 24 {
            return None;
        }

        let is_inter = cell.vector.is_some();
        if is_inter && mode >= 10 && !self.copy_cell(p, cell) {
            return None;
        }

        let plane = &mut self.planes[p];
        let pitch = plane.pitch;
        let dst_start = pitch + (cell.y << 2) * pitch + (cell.x << 2);
        let (same_buf, ref_start, has_ref) = if let Some((vy, vx)) = cell.vector {
            if mode >= 10 {
                (true, dst_start, false)
            } else {
                let y0 = (cell.y << 2) as isize + vy;
                let x0 = (cell.x << 2) as isize + vx;
                let y1 = ((cell.y + cell.height) << 2) as isize + vy;
                let x1 = ((cell.x + cell.width) << 2) as isize + vx;
                if y0 < -1
                    || x0 < 0
                    || y1 > plane.height as isize
                    || x1 > plane.width as isize
                {
                    return None;
                }
                let r = ((y0 + 1) as usize) * pitch + (x0 as usize);
                (false, r, true)
            }
        } else {
            (true, dst_start - pitch, true)
        };

        let (b0, b1) = plane.buffers.split_at_mut(1);
        let (dst_buf, other_buf) = if self.selected == 0 {
            (&mut b0[0], &mut b1[0])
        } else {
            (&mut b1[0], &mut b0[0])
        };

        if vq >= 8 && has_ref {
            // Requantize the prediction row so deltas cannot overflow.
            let table = &REQUANT[vq & 7];
            let row_slice = if same_buf {
                &mut dst_buf[ref_start..ref_start + (cell.width << 2)]
            } else {
                &mut other_buf[ref_start..ref_start + (cell.width << 2)]
            };
            for sample in row_slice.iter_mut() {
                *sample = table[(*sample & 127) as usize];
            }
        }

        let tables = [secondary, primary];
        let swaps = [secondary >= 16, primary >= 16];
        let ok = match mode {
            0 | 1 | 3 | 4 => {
                if (mode >= 3 && is_inter) || !has_ref {
                    return None;
                }
                cell_data(
                    cell,
                    dst_buf,
                    other_buf,
                    same_buf,
                    dst_start,
                    ref_start,
                    pitch,
                    0,
                    usize::from(mode >= 3),
                    mode,
                    tables,
                    swaps,
                    stream.data,
                    &mut at,
                )
            }
            10 | 11 => {
                if mode == 10 && !is_inter && has_ref {
                    cell_data(
                        cell,
                        dst_buf,
                        other_buf,
                        same_buf,
                        dst_start,
                        ref_start,
                        pitch,
                        1,
                        1,
                        mode,
                        tables,
                        swaps,
                        stream.data,
                        &mut at,
                    )
                } else {
                    if mode == 11 && !is_inter {
                        return None;
                    }
                    cell_data(
                        cell,
                        dst_buf,
                        other_buf,
                        true,
                        dst_start,
                        dst_start,
                        pitch,
                        usize::from(mode == 10),
                        1,
                        mode,
                        tables,
                        swaps,
                        stream.data,
                        &mut at,
                    )
                }
            }
            _ => return None,
        };
        ok.then_some(at - stream.next_data)
    }
}

#[inline]
fn half(size: usize) -> usize {
    if size > 2 { ((size + 2) >> 2) << 1 } else { 1 }
}

#[inline]
fn load16(buf: &[u8], idx: usize) -> u16 {
    u16::from_le_bytes([buf[idx], buf[idx + 1]])
}

#[inline]
fn store16(buf: &mut [u8], idx: usize, v: u16) {
    let b = v.to_le_bytes();
    buf[idx] = b[0];
    buf[idx + 1] = b[1];
}

#[inline]
fn load32(buf: &[u8], idx: usize) -> u32 {
    u32::from_le_bytes([buf[idx], buf[idx + 1], buf[idx + 2], buf[idx + 3]])
}

#[inline]
fn store32(buf: &mut [u8], idx: usize, v: u32) {
    buf[idx..idx + 4].copy_from_slice(&v.to_le_bytes());
}

#[inline]
fn load64(buf: &[u8], idx: usize) -> u64 {
    u64::from_le_bytes([
        buf[idx],
        buf[idx + 1],
        buf[idx + 2],
        buf[idx + 3],
        buf[idx + 4],
        buf[idx + 5],
        buf[idx + 6],
        buf[idx + 7],
    ])
}

#[inline]
fn store64(buf: &mut [u8], idx: usize, v: u64) {
    buf[idx..idx + 8].copy_from_slice(&v.to_le_bytes());
}

/// Even samples doubled: `ABCD -> AACC`.
#[inline]
fn doubled32(a: u32) -> u32 {
    let x = a & 0x00FF_00FF;
    x | (x << 8)
}

#[inline]
fn doubled64(a: u64) -> u64 {
    let x = a & 0x00FF_00FF_00FF_00FF;
    x | (x << 8)
}

#[inline]
fn average32(a: u32, b: u32) -> u32 {
    (a.wrapping_add(b) >> 1) & 0x7F7F_7F7F
}

#[inline]
fn average64(a: u64, b: u64) -> u64 {
    (a.wrapping_add(b) >> 1) & 0x7F7F_7F7F_7F7F_7F7F
}

#[allow(clippy::too_many_arguments)]
fn copy_lines(
    dst_buf: &mut [u8],
    other_buf: &[u8],
    same_buf: bool,
    dst: usize,
    rpos: usize,
    row: usize,
    mode: usize,
    v_zoom: usize,
    intra8: bool,
    top: bool,
    n: usize,
) {
    if mode <= 4 {
        for l in 0..(n << v_zoom) {
            let d = dst + l * row;
            let s = rpos + l * row;
            if same_buf {
                dst_buf.copy_within(s..s + 4, d);
            } else {
                dst_buf[d..d + 4].copy_from_slice(&other_buf[s..s + 4]);
            }
        }
    } else if intra8 {
        let mut v = load64(if same_buf { dst_buf } else { other_buf }, rpos);
        if top {
            v = doubled64(v);
            for l in 1..(n << 1) {
                store64(dst_buf, dst + l * row, v);
            }
            let r_val = load64(if same_buf { dst_buf } else { other_buf }, rpos);
            let d_next = load64(dst_buf, dst + row);
            store64(dst_buf, dst, average64(r_val, d_next));
        } else {
            for l in 0..(n << 1) {
                store64(dst_buf, dst + l * row, v);
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn cell_data(
    cell: &Cell,
    dst_buf: &mut [u8],
    other_buf: &[u8],
    same_buf: bool,
    start: usize,
    ref_start: usize,
    row: usize,
    h_zoom: usize,
    v_zoom: usize,
    mode: usize,
    tables: [usize; 2],
    swaps: [bool; 2],
    data: &[u8],
    at: &mut usize,
) -> bool {
    if (cell.height & v_zoom) != 0 || (cell.width & h_zoom) != 0 {
        return false;
    }
    let line_offset = if v_zoom == 1 { row } else { 0 };
    let inter = cell.vector.is_some();
    let intra8 = mode == 10 && !inter;
    let mut run_blocks = 0usize;
    let mut skip = false;
    let mut first_row = true;

    let mut y = 0usize;
    while y < cell.height {
        let mut x = 0usize;
        while x < cell.width {
            let block_off = (y << 2) * row + (x << 2);
            let mut dst = start + block_off;
            let mut rpos = ref_start + block_off;
            if run_blocks > 0 {
                if mode <= 4 {
                    if inter || !skip {
                        for l in 0..(4 << v_zoom) {
                            let d = dst + l * row;
                            let s = rpos + l * row;
                            if same_buf {
                                dst_buf.copy_within(s..s + 4, d);
                            } else {
                                dst_buf[d..d + 4].copy_from_slice(&other_buf[s..s + 4]);
                            }
                        }
                    }
                } else if intra8 {
                    let mut v = load64(if same_buf { dst_buf } else { other_buf }, rpos);
                    if first_row {
                        v = doubled64(v);
                        for l in 1..8 {
                            store64(dst_buf, dst + l * row, v);
                        }
                        let r_val = load64(if same_buf { dst_buf } else { other_buf }, rpos);
                        let d_next = load64(dst_buf, dst + row);
                        store64(dst_buf, dst, average64(r_val, d_next));
                    } else {
                        for l in 0..8 {
                            store64(dst_buf, dst + l * row, v);
                        }
                    }
                }
                run_blocks -= 1;
            } else {
                let mut line = 0usize;
                while line < 4 {
                    let mut lines = 1usize;
                    let top = first_row && line == 0;
                    let t = if mode <= 4 { tables[line & 1] } else { tables[1] };
                    let dyads = INDEO3_TABLE_SIZES[t];
                    let base = INDEO3_TABLE_STARTS[t];
                    if *at >= data.len() {
                        return false;
                    }
                    let mut code = data[*at] as usize;
                    *at += 1;
                    if code < 248 {
                        let (mut d1, mut d2);
                        if code < dyads {
                            if *at >= data.len() {
                                return false;
                            }
                            d1 = data[*at] as usize;
                            *at += 1;
                            d2 = code;
                            if d1 >= dyads || d1 >= 248 {
                                return false;
                            }
                        } else {
                            code -= dyads;
                            let quad = INDEO3_QUAD_BASES[t];
                            d1 = code / quad;
                            d2 = code % quad;
                            if swaps[line & 1] {
                                std::mem::swap(&mut d1, &mut d2);
                            }
                        }
                        if d1 >= dyads || d2 >= dyads {
                            return false;
                        }
                        if mode <= 4 {
                            let r0 = load16(if same_buf { dst_buf } else { other_buf }, rpos);
                            let r1 = load16(if same_buf { dst_buf } else { other_buf }, rpos + 2);
                            store16(
                                dst_buf,
                                dst + line_offset,
                                r0.wrapping_add(INDEO3_DELTAS[base + d1]) & 0x7F7F,
                            );
                            store16(
                                dst_buf,
                                dst + line_offset + 2,
                                r1.wrapping_add(INDEO3_DELTAS[base + d2]) & 0x7F7F,
                            );
                            if mode >= 3 {
                                if top && cell.y == 0 {
                                    let next = load32(dst_buf, dst + row);
                                    store32(dst_buf, dst, next);
                                } else {
                                    let r32 =
                                        load32(if same_buf { dst_buf } else { other_buf }, rpos);
                                    let d32 = load32(dst_buf, dst + row);
                                    store32(dst_buf, dst, average32(r32, d32));
                                }
                            }
                        } else if intra8 {
                            let ra = load32(if same_buf { dst_buf } else { other_buf }, rpos);
                            let rb = load32(if same_buf { dst_buf } else { other_buf }, rpos + 4);
                            let a = if top { doubled32(ra) } else { ra };
                            let b = if top { doubled32(rb) } else { rb };
                            store32(
                                dst_buf,
                                dst + row,
                                a.wrapping_add(INDEO3_DOUBLED_DELTAS[base + d1]) & 0x7F7F_7F7F,
                            );
                            store32(
                                dst_buf,
                                dst + row + 4,
                                b.wrapping_add(INDEO3_DOUBLED_DELTAS[base + d2]) & 0x7F7F_7F7F,
                            );
                            if top && cell.y == 0 {
                                let next = load64(dst_buf, dst + row);
                                store64(dst_buf, dst, next);
                            } else {
                                let r64 =
                                    load64(if same_buf { dst_buf } else { other_buf }, rpos);
                                let d64 = load64(dst_buf, dst + row);
                                store64(dst_buf, dst, average64(r64, d64));
                            }
                        } else if mode == 10 {
                            for o in [0, row] {
                                let v0 = load32(dst_buf, dst + o);
                                let v1 = load32(dst_buf, dst + o + 4);
                                store32(
                                    dst_buf,
                                    dst + o,
                                    v0.wrapping_add(INDEO3_DOUBLED_DELTAS[base + d1])
                                        & 0x7F7F_7F7F,
                                );
                                store32(
                                    dst_buf,
                                    dst + o + 4,
                                    v1.wrapping_add(INDEO3_DOUBLED_DELTAS[base + d2])
                                        & 0x7F7F_7F7F,
                                );
                            }
                        } else {
                            for o in [0, row] {
                                let v0 = load16(dst_buf, dst + o);
                                let v1 = load16(dst_buf, dst + o + 2);
                                store16(
                                    dst_buf,
                                    dst + o,
                                    v0.wrapping_add(INDEO3_DELTAS[base + d1]) & 0x7F7F,
                                );
                                store16(
                                    dst_buf,
                                    dst + o + 2,
                                    v1.wrapping_add(INDEO3_DELTAS[base + d2]) & 0x7F7F,
                                );
                            }
                        }
                    } else {
                        match code {
                            252..=255 => {
                                if code == 252 {
                                    skip = false;
                                    run_blocks = 1;
                                    code = 253;
                                }
                                let target = 257 - code;
                                if target <= line {
                                    return false;
                                }
                                lines = target - line;
                                copy_lines(
                                    dst_buf, other_buf, same_buf, dst, rpos, row, mode, v_zoom,
                                    intra8, top, lines,
                                );
                            }
                            251 => {
                                if *at >= data.len() {
                                    return false;
                                }
                                let c = data[*at] as usize;
                                *at += 1;
                                if c >= 64 || (c & 0x1F) == 0 {
                                    return false;
                                }
                                run_blocks = (c & 0x1F) - 1;
                                skip = (c & 0x20) != 0;
                                lines = 4 - line;
                                if mode >= 10 || inter || !skip {
                                    copy_lines(
                                        dst_buf, other_buf, same_buf, dst, rpos, row, mode, v_zoom,
                                        intra8, top, lines,
                                    );
                                }
                            }
                            249 | 250 => {
                                if code == 249 {
                                    skip = true;
                                    run_blocks = 1;
                                }
                                if line != 0 {
                                    return false;
                                }
                                lines = 4;
                                if inter {
                                    copy_lines(
                                        dst_buf, other_buf, same_buf, dst, rpos, row, mode, v_zoom,
                                        intra8, top, lines,
                                    );
                                }
                            }
                            _ => return false,
                        }
                    }
                    line += lines;
                    let step = row * (lines << v_zoom);
                    rpos += step;
                    dst += step;
                }
            }
            x += 1 + h_zoom;
        }
        first_row = false;
        y += 1 + v_zoom;
    }
    true
}

impl FrameCodec for Indeo3Decoder {
    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        let size = packet.len();
        if size < 48 {
            return None;
        }
        let frame_number = io::u32_le(packet, 0);
        let word2 = io::u32_le(packet, 4);
        let checksum = io::u32_le(packet, 8);
        let data_size = io::u32_le(packet, 12);
        if (frame_number ^ word2 ^ data_size ^ 0x4652_4D48) != checksum {
            return None;
        }
        let header = 16usize;
        if io::u16_le(packet, header) != 32 {
            return None;
        }
        let flags = io::u16_le(packet, header + 2) as usize;
        let mut payload = ((io::u32_le(packet, header + 4) as usize).saturating_add(7)) >> 3;
        self.cb_offset = packet[header + 8] as usize;
        // Sync frames carry no picture data.
        if payload == 16 {
            return None;
        }
        payload = payload.min(size - 16);
        let h = io::u16_le(packet, header + 12) as usize;
        let w = io::u16_le(packet, header + 14) as usize;
        if w != self.width || h != self.height {
            if (w & 3) != 0 || (h & 3) != 0 || !self.allocate(w, h) {
                return None;
            }
        }
        // Offsets are stored in Y, V, U order.
        let offsets = [
            io::u32_le(packet, header + 16) as usize,
            io::u32_le(packet, header + 20) as usize,
            io::u32_le(packet, header + 24) as usize,
        ];
        let mut ends = [payload; 3];
        for j in 0..3 {
            for i in (0..3).rev() {
                if offsets[i] < ends[j] && offsets[i] > offsets[j] {
                    ends[j] = offsets[i];
                }
            }
        }
        let max_off = offsets[0].max(offsets[1]).max(offsets[2]);
        let min_off = offsets[0].min(offsets[1]).min(offsets[2]);
        if payload <= 16 || max_off >= payload - 16 || min_off < 48 {
            return None;
        }
        let sizes = [
            ends[0].saturating_sub(offsets[0]),
            ends[1].saturating_sub(offsets[1]),
            ends[2].saturating_sub(offsets[2]),
        ];
        if sizes[0] == 0 || sizes[1] == 0 || sizes[2] == 0 {
            return None;
        }
        self.alt_quant
            .copy_from_slice(&packet[header + 32..header + 48]);
        // 8-bit sample mode and half-pel motion vectors are not supported.
        if (flags & 2) != 0 || (flags & 0x30) != 0 {
            return None;
        }
        self.selected = (flags >> 9) & 1;

        let y_slice = &packet[header + offsets[0]..header + offsets[0] + sizes[0]];
        let u_slice = &packet[header + offsets[2]..header + offsets[2] + sizes[2]];
        let v_slice = &packet[header + offsets[1]..header + offsets[1] + sizes[1]];
        let ok = self.decode_plane(0, y_slice, 40)
            && self.decode_plane(1, u_slice, 10)
            && self.decode_plane(2, v_slice, 10);
        if !ok {
            return None;
        }

        let mut f = DecodedFrame::blank(
            FrameLayout::Yuv {
                shift_x: 2,
                shift_y: 2,
            },
            self.width,
            self.height,
            8,
            false,
        );
        for p in 0..3 {
            let plane = &self.planes[p];
            let src = &plane.buffers[self.selected][plane.pitch..];
            let out_w = f.plane_width(p);
            let w = out_w.min(plane.width);
            let rows = f.plane_height(p).min(plane.height);
            let dst = &mut f.planes8[p];
            for y in 0..rows {
                let s_row = &src[y * plane.pitch..y * plane.pitch + w];
                let d_row = &mut dst[y * out_w..y * out_w + w];
                for (d, &s) in d_row.iter_mut().zip(s_row.iter()) {
                    *d = (s & 0x7F) << 1;
                }
            }
        }
        Some(f)
    }

    fn reset_codec(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::classic::ClassicVideoCodec;
    use crate::decoders::video::{FieldOrder, VideoColour};

    fn config(w: usize, h: usize) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Indeo3,
            tag: "IV32".to_string(),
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
    fn opens_and_validates_dimensions() {
        assert!(Indeo3Decoder::new(&config(8, 8)).is_none());
        assert!(Indeo3Decoder::new(&config(644, 240)).is_none());
        assert!(Indeo3Decoder::new(&config(320, 484)).is_none());
        assert!(Indeo3Decoder::new(&config(160, 120)).is_some());
    }

    #[test]
    fn empty_and_truncated_packets_return_none() {
        let mut dec = Indeo3Decoder::new(&config(160, 120)).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0; 47], true).is_none());
        assert!(dec.decode_frame(&[0; 48], true).is_none());
        // Valid outer checksum with sync-frame payload (16 bytes).
        let mut pkt = vec![0u8; 64];
        let csum = 0x4652_4D48u32;
        pkt[8..12].copy_from_slice(&csum.to_le_bytes());
        pkt[16..18].copy_from_slice(&32u16.to_le_bytes());
        pkt[20..24].copy_from_slice(&(16u32 << 3).to_le_bytes());
        assert!(dec.decode_frame(&pkt, true).is_none());
    }
}
