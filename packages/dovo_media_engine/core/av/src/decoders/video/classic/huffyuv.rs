//! HuffYUV (`HFYU`) and FFVHuff (`FFVH`) lossless intra video decoder.
//!
//! Each sample is predicted (left, plane/gradient, or median) and its residual is Huffman-coded
//! using per-plane canonical tables from the codec private data (or per-frame tables when
//! signalled). Classic v2 streams code interleaved 4:2:2 / 4:2:0 Y'CbCr or bottom-up RGB(A) with
//! optional green decorrelation; extended v3 streams code planar Y'CbCr, grayscale, or RGB(A) at
//! 8 to 16 bits per sample. All arithmetic wraps modulo `2^bps`.

use super::ClassicVideoConfig;
use super::frame::{DecodedFrame, FrameCodec, FrameLayout};

const MAX_DIMENSION: usize = 16384;
const BIT_PADDING: usize = 16;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Predictor {
    Left,
    Plane,
    Median,
}

/// Lossless intra decoder for HuffYUV (`HFYU`) and FFVHuff (`FFVH`) streams.
pub struct HuffYuvDecoder {
    width: usize,
    height: usize,
    version: usize,
    predictor: Predictor,
    decorrelate: bool,
    /// Classic streams: 12 (4:2:0), 16 (4:2:2), 24 (RGB), or 32 (RGBA) bits per pixel.
    classic_bits: usize,
    bps: usize,
    shift_x: usize,
    shift_y: usize,
    yuv: bool,
    chroma: bool,
    alpha: bool,
    interlaced: bool,
    per_frame_tables: bool,
    tables: Vec<VlcTable>,
    planes: Vec<Vec<u16>>,
}

impl HuffYuvDecoder {
    pub fn new(config: &ClassicVideoConfig, _extended: bool) -> Option<Self> {
        let width = config.width;
        let height = config.height;
        if width == 0 || height == 0 || width > MAX_DIMENSION || height > MAX_DIMENSION {
            return None;
        }
        let mut interlaced = height > 288;
        let extra = &config.extra;
        let bpc = config.bit_count;
        let version = if !extra.is_empty() {
            if (bpc & 7) != 0 && bpc != 12 {
                1
            } else if extra.len() > 3 && extra[3] == 0 {
                2
            } else {
                3
            }
        } else {
            0
        };
        if version < 2 || extra.len() < 4 {
            return None;
        }
        let method = extra[0];
        let decorrelate = (method & 64) != 0;
        let predictor = match method & 63 {
            0 => Predictor::Left,
            1 => Predictor::Plane,
            2 => Predictor::Median,
            _ => return None,
        };

        let mut classic_bits = 0usize;
        let mut bps = 8usize;
        let mut shift_x = 1usize;
        let mut shift_y = 0usize;
        let mut yuv = true;
        let mut chroma = true;
        let mut alpha = false;

        if version == 2 {
            classic_bits = if extra[1] != 0 {
                extra[1] as usize
            } else {
                bpc & !7
            };
            match classic_bits {
                12 => shift_y = 1,
                16 => {}
                24 | 32 => {
                    yuv = false;
                    alpha = classic_bits == 32;
                }
                _ => return None,
            }
        } else {
            bps = ((extra[1] >> 4) as usize) + 1;
            shift_x = (extra[1] & 3) as usize;
            shift_y = ((extra[1] >> 2) & 3) as usize;
            yuv = (extra[2] & 1) != 0;
            chroma = (extra[2] & 3) != 0;
            alpha = (extra[2] & 4) != 0;
            if !(8..=16).contains(&bps) {
                return None;
            }
            if !chroma || !yuv {
                shift_x = 0;
                shift_y = 0;
            }
        }

        let interlace = (extra[2] & 0x30) >> 4;
        if interlace == 1 {
            interlaced = true;
        } else if interlace == 2 {
            interlaced = false;
        }
        let per_frame_tables = (extra[2] & 0x40) != 0;

        if version == 2 && classic_bits <= 16 && (width & 1) != 0 {
            return None;
        }
        if version == 2
            && classic_bits == 16
            && predictor == Predictor::Median
            && !width.is_multiple_of(4)
        {
            return None;
        }
        if version == 2 && yuv && predictor == Predictor::Median && width < 4 {
            return None;
        }

        let mut dec = Self {
            width,
            height,
            version,
            predictor,
            decorrelate,
            classic_bits,
            bps,
            shift_x,
            shift_y,
            yuv,
            chroma,
            alpha,
            interlaced,
            per_frame_tables,
            tables: Vec::new(),
            planes: Vec::new(),
        };
        let mut at = 4usize;
        if !dec.read_tables(extra, &mut at) {
            return None;
        }
        Some(dec)
    }

    fn code_count(&self) -> usize {
        (1usize << self.bps).min(16384)
    }

    /// Reads run-length coded code lengths (3 bits repeat, 5 bits length; repeat 0 reads the next
    /// byte), one table per plane, assigning canonical codes from longest length down.
    fn read_tables(&mut self, b: &[u8], at: &mut usize) -> bool {
        let count = if self.version > 2 {
            1 + usize::from(self.alpha) + if self.chroma { 2 } else { 0 }
        } else {
            3
        };
        let n = self.code_count();
        let mut made = Vec::with_capacity(count);
        for _ in 0..count {
            let mut lengths = vec![0u8; n];
            let mut i = 0usize;
            while i < n {
                if *at >= b.len() {
                    return false;
                }
                let mut runs = (b[*at] >> 5) as usize;
                let value = b[*at] & 31;
                *at += 1;
                if runs == 0 {
                    if *at >= b.len() {
                        return false;
                    }
                    runs = b[*at] as usize;
                    *at += 1;
                }
                if i + runs > n {
                    return false;
                }
                for _ in 0..runs {
                    lengths[i] = value;
                    i += 1;
                }
            }
            let Some(codes) = Self::canonical_codes(&lengths) else {
                return false;
            };
            made.push(VlcTable::new(&codes, &lengths, 12));
        }
        self.tables = made;
        true
    }

    /// Canonical codes, longest first: each length's first code is half of the next longer
    /// length's first code plus its count.
    fn canonical_codes(lengths: &[u8]) -> Option<Vec<u32>> {
        let mut counts = [0u32; 33];
        for &l in lengths {
            if (l as usize) >= counts.len() {
                return None;
            }
            counts[l as usize] += 1;
        }
        let mut first = [0u32; 33];
        for l in (1..=32).rev() {
            let sum = counts[l].checked_add(first[l])?;
            if (sum & 1) != 0 {
                return None;
            }
            first[l - 1] = sum >> 1;
        }
        let mut codes = vec![0u32; lengths.len()];
        for (i, &l) in lengths.iter().enumerate() {
            if l > 0 {
                codes[i] = first[l as usize];
                first[l as usize] += 1;
            }
        }
        Some(codes)
    }

    fn plane_width(&self, p: usize) -> usize {
        if self.version > 2 && self.chroma && (p == 1 || p == 2) {
            return self.width >> self.shift_x;
        }
        if self.version == 2 && self.yuv && p > 0 {
            return self.width >> 1;
        }
        self.width
    }

    fn plane_height(&self, p: usize) -> usize {
        if self.version > 2 && self.chroma && (p == 1 || p == 2) {
            return self.height >> self.shift_y;
        }
        if self.version == 2 && self.yuv && p > 0 && self.classic_bits == 12 {
            return (self.height + 1) >> 1;
        }
        self.height
    }

    fn output(&self) -> DecodedFrame {
        let layout = if self.version > 2 {
            if !self.chroma {
                FrameLayout::Gray
            } else if self.yuv {
                FrameLayout::Yuv {
                    shift_x: self.shift_x as u8,
                    shift_y: self.shift_y as u8,
                }
            } else {
                FrameLayout::Gbr
            }
        } else if self.yuv {
            FrameLayout::Yuv {
                shift_x: 1,
                shift_y: u8::from(self.classic_bits == 12),
            }
        } else {
            FrameLayout::Gbr
        };
        let mut f = DecodedFrame::new(layout, self.width, self.height, self.bps as u8, self.alpha);
        for (p, src) in self.planes.iter().enumerate() {
            // Planes kept at a floor size are padded to the frame's rounded-up size.
            let w = f.plane_width(p);
            let h = f.plane_height(p);
            let sw = self.plane_width(p);
            let sh = self.plane_height(p);
            let plane = if w != sw || h != sh {
                let mut padded = vec![0u16; w * h];
                for y in 0..h.min(sh) {
                    let cols = w.min(sw);
                    padded[y * w..y * w + cols].copy_from_slice(&src[y * sw..y * sw + cols]);
                }
                padded
            } else {
                src.clone()
            };
            if self.bps > 8 {
                f.planes16.push(plane);
            } else {
                f.planes8
                    .push(plane.into_iter().map(|v| v as u8).collect());
            }
        }
        if self.version == 2 && !self.yuv {
            // Stored as B, G, R(, A); output expects G, B, R(, A).
            if self.bps > 8 {
                f.planes16.swap(0, 1);
            } else {
                f.planes8.swap(0, 1);
            }
        }
        f
    }

    #[inline]
    fn symbol(&self, r: &mut BitReader<'_>, table_idx: usize) -> u16 {
        let table = &self.tables[table_idx];
        if self.bps > 14 {
            let v = r.vlc(table).max(0) as u32;
            ((v << 2) | (r.read(2) as u32)) as u16
        } else {
            r.vlc(table).max(0) as u16
        }
    }

    fn decode_planes(&mut self, r: &mut BitReader<'_>) -> bool {
        let mask = ((1u32 << self.bps) - 1) as u16;
        let mut row = vec![0u16; self.width];
        let step = if self.interlaced { 2 } else { 1 };
        let plane_count = self.planes.len();
        for p in 0..plane_count {
            let w = self.plane_width(p);
            let h = self.plane_height(p);
            if w == 0 || h == 0 {
                continue;
            }
            let table_idx = p.min(self.tables.len() - 1);
            let mut left = 0u16;
            for slot in row.iter_mut().take(w) {
                *slot = self.symbol(r, table_idx);
            }
            left = Self::add_left(&mut self.planes[p][..w], &row[..w], left, mask);
            match self.predictor {
                Predictor::Left | Predictor::Plane => {
                    for y in 1..h {
                        for slot in row.iter_mut().take(w) {
                            *slot = self.symbol(r, table_idx);
                        }
                        let row_start = y * w;
                        left = Self::add_left(
                            &mut self.planes[p][row_start..row_start + w],
                            &row[..w],
                            left,
                            mask,
                        );
                        if self.predictor == Predictor::Plane && y > usize::from(self.interlaced) {
                            let above_start = (y - step) * w;
                            for x in 0..w {
                                let above_v = self.planes[p][above_start + x];
                                let cur = &mut self.planes[p][row_start + x];
                                *cur = cur.wrapping_add(above_v) & mask;
                            }
                        }
                    }
                }
                Predictor::Median => {
                    let mut y = 1usize;
                    if y >= h {
                        continue;
                    }
                    if self.interlaced {
                        for slot in row.iter_mut().take(w) {
                            *slot = self.symbol(r, table_idx);
                        }
                        left = Self::add_left(&mut self.planes[p][w..2 * w], &row[..w], left, mask);
                        y += 1;
                        if y >= h {
                            continue;
                        }
                    }
                    let mut left_top = self.planes[p][0];
                    while y < h {
                        for slot in row.iter_mut().take(w) {
                            *slot = self.symbol(r, table_idx);
                        }
                        let row_start = y * w;
                        let above_start = (y - step) * w;
                        let (head, tail) = self.planes[p].split_at_mut(row_start);
                        Self::add_median(
                            &mut tail[..w],
                            &head[above_start..above_start + w],
                            &row[..w],
                            &mut left,
                            &mut left_top,
                            mask,
                        );
                        y += 1;
                    }
                }
            }
        }
        true
    }

    #[inline]
    fn add_left(dst: &mut [u16], diff: &[u16], start: u16, mask: u16) -> u16 {
        let mut acc = start;
        for (d, &s) in dst.iter_mut().zip(diff.iter()) {
            acc = acc.wrapping_add(s) & mask;
            *d = acc;
        }
        acc
    }

    #[inline]
    fn median(a: i32, b: i32, c: i32) -> i32 {
        a.min(b).max(a.max(b).min(c))
    }

    fn add_median(
        dst: &mut [u16],
        above: &[u16],
        diff: &[u16],
        left: &mut u16,
        left_top: &mut u16,
        mask: u16,
    ) {
        let mut l = *left as i32;
        let mut lt = *left_top as i32;
        let m = mask as i32;
        for ((d, &t_u16), &s) in dst.iter_mut().zip(above.iter()).zip(diff.iter()) {
            let t = t_u16 as i32;
            l = (Self::median(l, t, l.wrapping_add(t).wrapping_sub(lt) & m) + s as i32) & m;
            lt = t;
            *d = l as u16;
        }
        *left = l as u16;
        *left_top = lt as u16;
    }

    fn read_pairs(
        &self,
        r: &mut BitReader<'_>,
        count: usize,
        ys: &mut [u16],
        us: &mut [u16],
        vs: &mut [u16],
    ) {
        for i in 0..(count / 2) {
            ys[2 * i] = self.symbol(r, 0);
            us[i] = self.symbol(r, 1);
            ys[2 * i + 1] = self.symbol(r, 0);
            vs[i] = self.symbol(r, 2);
        }
    }

    fn read_gray(&self, r: &mut BitReader<'_>, count: usize, ys: &mut [u16]) {
        for slot in ys.iter_mut().take(count) {
            *slot = self.symbol(r, 0);
        }
    }

    fn decode_classic_yuv(&mut self, r: &mut BitReader<'_>) -> bool {
        let mask: u16 = 255;
        let w = self.width;
        let h = self.height;
        let w2 = w >> 1;
        let ch = self.plane_height(1);
        let mut ys = vec![0u16; w];
        let mut us = vec![0u16; w2];
        let mut vs = vec![0u16; w2];
        let y_step = if self.interlaced { 2 * w } else { w };
        let c_step = if self.interlaced { 2 * w2 } else { w2 };

        let mut left_v = r.read(8) as u16;
        self.planes[2][0] = left_v;
        let mut left_y = r.read(8) as u16;
        self.planes[0][1] = left_y;
        let mut left_u = r.read(8) as u16;
        self.planes[1][0] = left_u;
        self.planes[0][0] = r.read(8) as u16;

        match self.predictor {
            Predictor::Left | Predictor::Plane => {
                self.read_pairs(r, w - 2, &mut ys, &mut us, &mut vs);
                left_y = Self::add_left(&mut self.planes[0][2..w], &ys[..w - 2], left_y, mask);
                left_u = Self::add_left(&mut self.planes[1][1..w2], &us[..w2 - 1], left_u, mask);
                left_v = Self::add_left(&mut self.planes[2][1..w2], &vs[..w2 - 1], left_v, mask);
                let mut y = 1usize;
                let mut cy = 1usize;
                while y < h {
                    if self.classic_bits == 12 {
                        self.read_gray(r, w, &mut ys);
                        let row_start = y * w;
                        left_y = Self::add_left(
                            &mut self.planes[0][row_start..row_start + w],
                            &ys,
                            left_y,
                            mask,
                        );
                        if self.predictor == Predictor::Plane && y > usize::from(self.interlaced) {
                            let above = row_start - y_step;
                            for x in 0..w {
                                let av = self.planes[0][above + x];
                                let cur = &mut self.planes[0][row_start + x];
                                *cur = cur.wrapping_add(av) & mask;
                            }
                        }
                        y += 1;
                        if y >= h {
                            break;
                        }
                    }
                    if cy >= ch {
                        return true;
                    }
                    self.read_pairs(r, w, &mut ys, &mut us, &mut vs);
                    let y_off = y * w;
                    let c_off = cy * w2;
                    left_y = Self::add_left(&mut self.planes[0][y_off..y_off + w], &ys, left_y, mask);
                    left_u =
                        Self::add_left(&mut self.planes[1][c_off..c_off + w2], &us, left_u, mask);
                    left_v =
                        Self::add_left(&mut self.planes[2][c_off..c_off + w2], &vs, left_v, mask);
                    if self.predictor == Predictor::Plane && cy > usize::from(self.interlaced) {
                        let y_above = y_off - y_step;
                        let c_above = c_off - c_step;
                        for x in 0..w {
                            let av = self.planes[0][y_above + x];
                            let cur = &mut self.planes[0][y_off + x];
                            *cur = cur.wrapping_add(av) & mask;
                        }
                        for x in 0..w2 {
                            let au = self.planes[1][c_above + x];
                            let av = self.planes[2][c_above + x];
                            self.planes[1][c_off + x] =
                                self.planes[1][c_off + x].wrapping_add(au) & mask;
                            self.planes[2][c_off + x] =
                                self.planes[2][c_off + x].wrapping_add(av) & mask;
                        }
                    }
                    y += 1;
                    cy += 1;
                }
            }
            Predictor::Median => {
                self.read_pairs(r, w - 2, &mut ys, &mut us, &mut vs);
                left_y = Self::add_left(&mut self.planes[0][2..w], &ys[..w - 2], left_y, mask);
                left_u = Self::add_left(&mut self.planes[1][1..w2], &us[..w2 - 1], left_u, mask);
                left_v = Self::add_left(&mut self.planes[2][1..w2], &vs[..w2 - 1], left_v, mask);
                let mut y = 1usize;
                let mut cy = 1usize;
                if y >= h {
                    return true;
                }
                if self.interlaced {
                    self.read_pairs(r, w, &mut ys, &mut us, &mut vs);
                    left_y = Self::add_left(&mut self.planes[0][w..2 * w], &ys, left_y, mask);
                    if ch <= 1 {
                        return true;
                    }
                    left_u = Self::add_left(&mut self.planes[1][w2..2 * w2], &us, left_u, mask);
                    left_v = Self::add_left(&mut self.planes[2][w2..2 * w2], &vs, left_v, mask);
                    y += 1;
                    cy += 1;
                    if y >= h {
                        return true;
                    }
                }
                // Next line's first four luma samples are left-predicted, the rest median.
                if y_step + w > self.planes[0].len() || c_step + w2 > self.planes[1].len() {
                    return true;
                }
                self.read_pairs(r, 4, &mut ys, &mut us, &mut vs);
                left_y = Self::add_left(
                    &mut self.planes[0][y_step..y_step + 4],
                    &ys[..4],
                    left_y,
                    mask,
                );
                left_u = Self::add_left(
                    &mut self.planes[1][c_step..c_step + 2],
                    &us[..2],
                    left_u,
                    mask,
                );
                left_v = Self::add_left(
                    &mut self.planes[2][c_step..c_step + 2],
                    &vs[..2],
                    left_v,
                    mask,
                );
                let mut top_y = self.planes[0][3];
                let mut top_u = self.planes[1][1];
                let mut top_v = self.planes[2][1];
                self.read_pairs(r, w - 4, &mut ys, &mut us, &mut vs);
                {
                    let (head, tail) = self.planes[0].split_at_mut(y_step + 4);
                    Self::add_median(
                        &mut tail[..w - 4],
                        &head[4..w],
                        &ys[..w - 4],
                        &mut left_y,
                        &mut top_y,
                        mask,
                    );
                }
                {
                    let (head, tail) = self.planes[1].split_at_mut(c_step + 2);
                    Self::add_median(
                        &mut tail[..w2 - 2],
                        &head[2..w2],
                        &us[..w2 - 2],
                        &mut left_u,
                        &mut top_u,
                        mask,
                    );
                }
                {
                    let (head, tail) = self.planes[2].split_at_mut(c_step + 2);
                    Self::add_median(
                        &mut tail[..w2 - 2],
                        &head[2..w2],
                        &vs[..w2 - 2],
                        &mut left_v,
                        &mut top_v,
                        mask,
                    );
                }
                y += 1;
                cy += 1;
                while y < h {
                    if self.classic_bits == 12 {
                        while 2 * cy > y {
                            self.read_gray(r, w, &mut ys);
                            let y_off = y * w;
                            let (head, tail) = self.planes[0].split_at_mut(y_off);
                            Self::add_median(
                                &mut tail[..w],
                                &head[y_off - y_step..y_off - y_step + w],
                                &ys,
                                &mut left_y,
                                &mut top_y,
                                mask,
                            );
                            y += 1;
                            if y >= h {
                                return true;
                            }
                        }
                    }
                    if cy >= ch {
                        return true;
                    }
                    self.read_pairs(r, w, &mut ys, &mut us, &mut vs);
                    let y_off = y * w;
                    let c_off = cy * w2;
                    {
                        let (head, tail) = self.planes[0].split_at_mut(y_off);
                        Self::add_median(
                            &mut tail[..w],
                            &head[y_off - y_step..y_off - y_step + w],
                            &ys,
                            &mut left_y,
                            &mut top_y,
                            mask,
                        );
                    }
                    {
                        let (head, tail) = self.planes[1].split_at_mut(c_off);
                        Self::add_median(
                            &mut tail[..w2],
                            &head[c_off - c_step..c_off - c_step + w2],
                            &us,
                            &mut left_u,
                            &mut top_u,
                            mask,
                        );
                    }
                    {
                        let (head, tail) = self.planes[2].split_at_mut(c_off);
                        Self::add_median(
                            &mut tail[..w2],
                            &head[c_off - c_step..c_off - c_step + w2],
                            &vs,
                            &mut left_v,
                            &mut top_v,
                            mask,
                        );
                    }
                    y += 1;
                    cy += 1;
                }
            }
        }
        true
    }

    /// Bottom-up RGB(A): left prediction per channel (plane adds the line below in storage order).
    fn decode_rgb(&mut self, r: &mut BitReader<'_>) -> bool {
        if self.predictor == Predictor::Median {
            return false;
        }
        let mask: u16 = 255;
        let (mut b, mut g, mut red, mut a) = if self.classic_bits == 32 {
            let a = r.read(8) as u16;
            let red = r.read(8) as u16;
            let g = r.read(8) as u16;
            let b = r.read(8) as u16;
            (b, g, red, a)
        } else {
            let red = r.read(8) as u16;
            let g = r.read(8) as u16;
            let b = r.read(8) as u16;
            r.skip(8);
            (b, g, red, 255u16)
        };
        let last = (self.height - 1) * self.width;
        self.planes[0][last] = b;
        self.planes[1][last] = g;
        self.planes[2][last] = red;
        if self.alpha {
            self.planes[3][last] = a;
        }
        let step = if self.interlaced { 2 } else { 1 };
        for line in 0..self.height {
            let y = self.height - 1 - line;
            let first = usize::from(line == 0);
            for x in first..self.width {
                let (db, dg, dr) = if self.decorrelate {
                    let dg = self.symbol(r, 1);
                    let db = self.symbol(r, 0).wrapping_add(dg) & mask;
                    let dr = self.symbol(r, 2).wrapping_add(dg) & mask;
                    (db, dg, dr)
                } else {
                    (self.symbol(r, 0), self.symbol(r, 1), self.symbol(r, 2))
                };
                let da = if self.alpha { self.symbol(r, 2) } else { 0 };
                b = b.wrapping_add(db) & mask;
                g = g.wrapping_add(dg) & mask;
                red = red.wrapping_add(dr) & mask;
                a = a.wrapping_add(da) & mask;
                let i = y * self.width + x;
                self.planes[0][i] = b;
                self.planes[1][i] = g;
                self.planes[2][i] = red;
                if self.alpha {
                    self.planes[3][i] = a;
                }
            }
            if self.predictor == Predictor::Plane {
                if self.classic_bits != 32 {
                    a = 0;
                }
                if line >= step {
                    let i = y * self.width;
                    let below = (y + step) * self.width;
                    for plane in self.planes.iter_mut() {
                        for x in 0..self.width {
                            let bv = plane[below + x];
                            plane[i + x] = plane[i + x].wrapping_add(bv) & mask;
                        }
                    }
                }
            }
        }
        true
    }
}

impl FrameCodec for HuffYuvDecoder {
    fn reset_codec(&mut self) {}

    fn decode_frame(&mut self, packet: &[u8], _keyframe: bool) -> Option<DecodedFrame> {
        if packet.len() < (self.width * self.height).div_ceil(8) {
            return None;
        }
        // 32-bit little-endian words: swap each word to read bits MSB-first.
        let mut swapped = vec![0u8; packet.len() + BIT_PADDING];
        let words = packet.len() / 4;
        for w in 0..words {
            for k in 0..4 {
                swapped[w * 4 + k] = packet[w * 4 + 3 - k];
            }
        }
        let mut start = 0usize;
        if self.per_frame_tables && !self.read_tables(&swapped[..packet.len()], &mut start) {
            return None;
        }
        let plane_count = if self.version > 2 {
            1 + if self.chroma { 2 } else { 0 } + usize::from(self.alpha)
        } else if self.yuv {
            3
        } else if self.alpha {
            4
        } else {
            3
        };
        if self.planes.len() != plane_count {
            self.planes = (0..plane_count)
                .map(|p| vec![0u16; self.plane_width(p) * self.plane_height(p)])
                .collect();
        }
        let start = start.min(packet.len());
        let mut r = BitReader::new(&swapped[start..], packet.len() - start);
        let ok = if self.version > 2 {
            self.decode_planes(&mut r)
        } else if self.yuv {
            self.decode_classic_yuv(&mut r)
        } else {
            self.decode_rgb(&mut r)
        };
        if !ok {
            return None;
        }
        Some(self.output())
    }
}

/// Big-endian bit reader over a zero-padded slice (`payload_len + BIT_PADDING` bytes).
struct BitReader<'a> {
    bytes: &'a [u8],
    count: usize,
    position: usize,
}

impl<'a> BitReader<'a> {
    fn new(bytes: &'a [u8], count: usize) -> Self {
        Self {
            bytes,
            count,
            position: 0,
        }
    }

    #[inline]
    fn window(&self) -> u64 {
        let byte = (self.position >> 3).min(self.count);
        let raw = u64::from_be_bytes(self.bytes[byte..byte + 8].try_into().unwrap_or([0; 8]));
        raw << (self.position & 7)
    }

    #[inline]
    fn peek(&self, n: usize) -> usize {
        (self.window() >> (64 - n)) as usize
    }

    #[inline]
    fn read(&mut self, n: usize) -> usize {
        if n == 0 {
            return 0;
        }
        let v = self.peek(n);
        self.position += n;
        v
    }

    #[inline]
    fn skip(&mut self, n: usize) {
        self.position += n;
    }

    #[inline]
    fn vlc(&mut self, table: &VlcTable) -> i32 {
        let mut bits = table.root_bits;
        let mut index = self.peek(bits);
        let mut entry = table.entries[index];
        while entry < 0 {
            self.position += bits;
            bits = ((entry >> 24) & 0x7F) as usize;
            index = ((entry & 0x00FF_FFFF) as usize) + self.peek(bits);
            entry = table.entries[index];
        }
        let length = (entry & 0xFF) as usize;
        if length == 0 {
            return -1;
        }
        self.position += length;
        entry >> 8
    }
}

/// Multi-level prefix-code lookup table.
struct VlcTable {
    root_bits: usize,
    entries: Vec<i32>,
}

impl VlcTable {
    fn new(codes: &[u32], lengths: &[u8], root_bits: usize) -> Self {
        let mut list = Vec::new();
        for (i, (&code, &len)) in codes.iter().zip(lengths.iter()).enumerate() {
            if len > 0 {
                list.push((code, len as usize, i));
            }
        }
        let mut entries = Vec::new();
        Self::build(&list, 0, 0, root_bits, &mut entries);
        Self { root_bits, entries }
    }

    fn build(
        codes: &[(u32, usize, usize)],
        prefix: u32,
        prefix_len: usize,
        bits: usize,
        table: &mut Vec<i32>,
    ) {
        let start = table.len();
        table.resize(start + (1usize << bits), 0);
        let mut longer: std::collections::BTreeMap<usize, Vec<(u32, usize, usize)>> =
            std::collections::BTreeMap::new();
        for &(code, length, symbol) in codes {
            let Some(rest) = length.checked_sub(prefix_len) else {
                continue;
            };
            if rest == 0 {
                continue;
            }
            if prefix_len > 0 && (code >> rest) != prefix {
                continue;
            }
            let tail = if rest >= 32 {
                code
            } else {
                code & ((1u32 << rest) - 1)
            };
            if rest <= bits {
                let first = (tail as usize) << (bits - rest);
                let value = ((symbol as i32) << 8) | (rest as i32);
                for k in 0..(1usize << (bits - rest)) {
                    if table[start + first + k] == 0 {
                        table[start + first + k] = value;
                    }
                }
            } else {
                let slot = (tail >> (rest - bits)) as usize;
                longer.entry(slot).or_default().push((code, length, symbol));
            }
        }
        for (slot, group) in longer {
            let sub_prefix_len = prefix_len + bits;
            let max_rest = group
                .iter()
                .map(|c| c.1.saturating_sub(sub_prefix_len))
                .max()
                .unwrap_or(1)
                .max(1);
            let sub_bits = max_rest.min(bits.max(6));
            let sub_prefix = if prefix_len > 0 {
                (prefix << bits) | (slot as u32)
            } else {
                slot as u32
            };
            let offset = table.len();
            Self::build(&group, sub_prefix, sub_prefix_len, sub_bits, table);
            table[start + slot] =
                (0x8000_0000u32 | ((sub_bits as u32) << 24) | (offset as u32)) as i32;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoders::video::{FieldOrder, VideoColour};
    use crate::decoders::video::classic::ClassicVideoCodec;

    /// Minimal valid classic v2 extra data: Left predictor, 16-bit YUV 4:2:2, flat 8-bit tables.
    fn minimal_v2_extra() -> Vec<u8> {
        // Each table: 256 symbols all of length 8 -> encoded as two runs of 128:
        // byte 0 = 0x08 (runs=0, len=8), byte 1 = 128, repeated twice per table, 3 tables.
        let mut extra = vec![0u8, 16, 0, 0];
        for _ in 0..3 {
            extra.extend_from_slice(&[8, 128, 8, 128]);
        }
        extra
    }

    fn test_config(width: usize, height: usize, extra: Vec<u8>) -> ClassicVideoConfig {
        ClassicVideoConfig {
            codec: ClassicVideoCodec::Huffyuv,
            tag: "HFYU".to_string(),
            width,
            height,
            bit_count: 16,
            extra,
            palette: None,
            default_duration_ns: None,
            colour: VideoColour::default(),
            sar: None,
            field_order: FieldOrder::Progressive,
        }
    }

    #[test]
    fn open_validates_extra_and_dimensions() {
        assert!(HuffYuvDecoder::new(&test_config(0, 16, minimal_v2_extra()), false).is_none());
        assert!(HuffYuvDecoder::new(&test_config(16, 16, Vec::new()), false).is_none());
        assert!(HuffYuvDecoder::new(&test_config(15, 16, minimal_v2_extra()), false).is_none());
        assert!(HuffYuvDecoder::new(&test_config(16, 16, minimal_v2_extra()), false).is_some());
    }

    #[test]
    fn empty_and_truncated_packets_return_none() {
        let mut dec =
            HuffYuvDecoder::new(&test_config(16, 16, minimal_v2_extra()), false).unwrap();
        assert!(dec.decode_frame(&[], true).is_none());
        assert!(dec.decode_frame(&[0u8; 4], true).is_none());
    }
}
