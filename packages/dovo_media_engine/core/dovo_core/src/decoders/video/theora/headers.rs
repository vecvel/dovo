//! Theora header parsing (identification, comment, setup), Xiph lacing split, VP3 fixed setup,
//! and MSB-first bit reader.

use std::collections::BTreeMap;

use super::tables::ZIGZAG;
use super::vp3_tables;

/// Reads MSB-first bit fields; past the end it reads zeros so corrupt data never reads out of bounds.
pub(crate) struct TheoraBitReader<'a> {
    data: &'a [u8],
    position: usize,
    cache: u64,
    available: isize,
}

impl<'a> TheoraBitReader<'a> {
    #[inline]
    pub(crate) fn new(data: &'a [u8]) -> Self {
        Self {
            data,
            position: 0,
            cache: 0,
            available: 0,
        }
    }

    /// Whether more bits were read than the packet holds.
    #[inline]
    pub(crate) fn overrun(&self) -> bool {
        (self.position as isize) * 8 - self.available > (self.data.len() as isize) * 8
    }

    #[inline]
    fn fill(&mut self) {
        while self.available <= 56 {
            let byte: u64 = if self.position < self.data.len() {
                self.data[self.position] as u64
            } else {
                0
            };
            self.position += 1;
            self.cache |= byte << (56 - self.available);
            self.available += 8;
        }
    }

    /// The next `n` bits (`1..=32`) without consuming them.
    #[inline]
    pub(crate) fn peek(&mut self, n: usize) -> i32 {
        if n == 0 {
            return 0;
        }
        if self.available < n as isize {
            self.fill();
        }
        (self.cache >> (64 - n)) as i32
    }

    #[inline]
    pub(crate) fn skip(&mut self, n: usize) {
        self.cache = if n >= 64 { 0 } else { self.cache << n };
        self.available -= n as isize;
    }

    #[inline]
    pub(crate) fn read(&mut self, n: usize) -> i32 {
        if n == 0 {
            return 0;
        }
        if n > 32 {
            self.skip(n - 32);
            return self.read(32);
        }
        let value = self.peek(n);
        self.skip(n);
        value
    }
}

/// Identification header fields.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct TheoraInfo {
    pub(crate) frame_width_mbs: usize,
    pub(crate) frame_height_mbs: usize,
    pub(crate) picture_width: usize,
    pub(crate) picture_height: usize,
    pub(crate) picture_x: usize,
    /// Counted from the bottom of the frame.
    pub(crate) picture_y: usize,
    pub(crate) aspect_numerator: u32,
    pub(crate) aspect_denominator: u32,
    pub(crate) color_space: i32,
    /// `0`: 4:2:0, `2`: 4:2:2, `3`: 4:4:4.
    pub(crate) pixel_format: i32,
}

impl TheoraInfo {
    #[inline]
    pub(crate) fn chroma_shift_x(&self) -> usize {
        if self.pixel_format == 3 { 0 } else { 1 }
    }

    #[inline]
    pub(crate) fn chroma_shift_y(&self) -> usize {
        if self.pixel_format == 0 { 1 } else { 0 }
    }
}

/// Setup header expanded into dequantization matrices, loop filter limits, and 80 Huffman tables.
pub(crate) struct TheoraSetup {
    pub(crate) loop_limits: [i32; 64],
    /// Dequantization factors, `[qti][pli][qi][zig-zag index]`.
    pub(crate) dequant: Vec<u16>,
    /// 80 flattened Huffman tables: leaf `token | length << 8`, link `0x8000_0000 | offset << 4 | bits`.
    pub(crate) huffman: Vec<u32>,
    pub(crate) huffman_root: [usize; 80],
    pub(crate) huffman_root_bits: [usize; 80],
}

impl TheoraSetup {
    #[inline]
    pub(crate) fn dequant_index(qti: usize, pli: usize, qi: usize) -> usize {
        ((qti * 3 + pli) * 64 + qi) * 64
    }
}

/// Splits a Matroska Xiph-laced `CodecPrivate` into the three Theora header packets.
pub(crate) fn split_xiph_laced(data: &[u8]) -> Option<Vec<Vec<u8>>> {
    if data.len() < 3 || data[0] != 2 {
        return None;
    }
    let mut index = 1usize;
    let mut sizes = [0usize; 3];
    for slot in &mut sizes[..2] {
        let mut size = 0usize;
        loop {
            if index >= data.len() {
                return None;
            }
            let b = data[index] as usize;
            index += 1;
            size += b;
            if b < 255 {
                break;
            }
        }
        *slot = size;
    }
    let used = index.checked_add(sizes[0])?.checked_add(sizes[1])?;
    if used >= data.len() {
        return None;
    }
    sizes[2] = data.len() - used;
    let mut out = Vec::with_capacity(3);
    for size in sizes {
        out.push(data[index..index + size].to_vec());
        index += size;
    }
    Some(out)
}

pub(crate) fn parse_headers(headers: &[Vec<u8>]) -> Option<(TheoraInfo, TheoraSetup)> {
    if headers.len() < 3 {
        return None;
    }
    let mut info = None;
    let mut setup = None;
    for packet in headers {
        if packet.len() < 7 {
            continue;
        }
        let kind = packet[0];
        if &packet[1..7] != b"theora" {
            continue;
        }
        let mut r = TheoraBitReader::new(&packet[7..]);
        match kind {
            0x80 => info = identification(&mut r),
            0x82 => setup = setup_header(&mut r),
            _ => {}
        }
    }
    Some((info?, setup?))
}

fn identification(r: &mut TheoraBitReader<'_>) -> Option<TheoraInfo> {
    let major = r.read(8);
    let minor = r.read(8);
    let _ = r.read(8);
    if major != 3 || minor != 2 {
        return None;
    }
    let mut i = TheoraInfo {
        frame_width_mbs: r.read(16) as usize,
        frame_height_mbs: r.read(16) as usize,
        picture_width: r.read(24) as usize,
        picture_height: r.read(24) as usize,
        picture_x: r.read(8) as usize,
        picture_y: r.read(8) as usize,
        ..Default::default()
    };
    let _ = r.read(32); // frame rate numerator
    let _ = r.read(32); // frame rate denominator
    i.aspect_numerator = r.read(24) as u32;
    i.aspect_denominator = r.read(24) as u32;
    i.color_space = r.read(8);
    let _ = r.read(24); // nominal bitrate
    let _ = r.read(6); // quality
    let _ = r.read(5); // keyframe granule shift
    i.pixel_format = r.read(2);

    if r.overrun()
        || i.pixel_format == 1
        || i.frame_width_mbs == 0
        || i.frame_height_mbs == 0
        || i.frame_width_mbs > 1024
        || i.frame_height_mbs > 1024
        || i.picture_width == 0
        || i.picture_height == 0
        || i.picture_x + i.picture_width > i.frame_width_mbs * 16
        || i.picture_y + i.picture_height > i.frame_height_mbs * 16
    {
        return None;
    }
    Some(i)
}

#[inline]
fn ilog(mut v: usize) -> usize {
    let mut n = 0usize;
    while v > 0 {
        n += 1;
        v >>= 1;
    }
    n
}

fn setup_header(r: &mut TheoraBitReader<'_>) -> Option<TheoraSetup> {
    let lf_bits = r.read(3) as usize;
    let mut loop_limits = [0i32; 64];
    for slot in &mut loop_limits {
        *slot = r.read(lf_bits);
    }
    let ac_bits = r.read(4) as usize + 1;
    let mut ac_scale = [0usize; 64];
    for slot in &mut ac_scale {
        *slot = r.read(ac_bits) as usize;
    }
    let dc_bits = r.read(4) as usize + 1;
    let mut dc_scale = [0usize; 64];
    for slot in &mut dc_scale {
        *slot = r.read(dc_bits) as usize;
    }
    let matrix_count = r.read(9) as usize + 1;
    let mut bases = vec![0usize; matrix_count * 64];
    for slot in &mut bases {
        *slot = r.read(8) as usize;
    }
    let mut sizes: [Vec<usize>; 6] = Default::default();
    let mut matrices: [Vec<usize>; 6] = Default::default();
    let index_bits = ilog(matrix_count - 1);
    for qti in 0..2usize {
        for pli in 0..3usize {
            let k = qti * 3 + pli;
            let fresh = if qti == 0 && pli == 0 { 1 } else { r.read(1) };
            if fresh == 0 {
                let repeat_previous = if qti > 0 { r.read(1) } else { 0 };
                let (qtj, plj) = if repeat_previous == 1 {
                    (qti - 1, pli)
                } else {
                    ((3 * qti + pli - 1) / 3, (pli + 2) % 3)
                };
                let j = qtj * 3 + plj;
                sizes[k] = sizes[j].clone();
                matrices[k] = matrices[j].clone();
            } else {
                let mut qi = 0usize;
                let first_bmi = r.read(index_bits) as usize;
                if first_bmi >= matrix_count {
                    return None;
                }
                let mut m = vec![first_bmi];
                let mut z = Vec::new();
                while qi < 63 {
                    let size = r.read(ilog(62 - qi)) as usize + 1;
                    qi += size;
                    z.push(size);
                    let bmi = r.read(index_bits) as usize;
                    if bmi >= matrix_count {
                        return None;
                    }
                    m.push(bmi);
                }
                if qi != 63 {
                    return None;
                }
                sizes[k] = z;
                matrices[k] = m;
            }
        }
    }

    let mut trees = Vec::with_capacity(80);
    for _ in 0..80 {
        let mut codes = Vec::new();
        if !read_tree(r, 0, 0, &mut codes) || codes.is_empty() {
            return None;
        }
        trees.push(codes);
    }
    if r.overrun() {
        return None;
    }

    Some(make_setup(
        loop_limits,
        &ac_scale,
        &dc_scale,
        &bases,
        &sizes,
        &matrices,
        &trees,
    ))
}

fn make_setup(
    loop_limits: [i32; 64],
    ac_scale: &[usize; 64],
    dc_scale: &[usize; 64],
    bases: &[usize],
    sizes: &[Vec<usize>; 6],
    matrices: &[Vec<usize>; 6],
    trees: &[Vec<TheoraCode>],
) -> TheoraSetup {
    let mut huffman = Vec::new();
    let mut huffman_root = [0usize; 80];
    let mut huffman_root_bits = [1usize; 80];
    for (hti, codes) in trees.iter().enumerate() {
        let (offset, bits) = build_table(codes, &mut huffman);
        huffman_root[hti] = offset;
        huffman_root_bits[hti] = bits;
    }

    let mut dequant = vec![0u16; 2 * 3 * 64 * 64];
    for qti in 0..2usize {
        for pli in 0..3usize {
            let k = qti * 3 + pli;
            for qi in 0..64usize {
                let mut start = 0usize;
                let mut qri = 0usize;
                while qri < sizes[k].len() - 1 && qi > start + sizes[k][qri] {
                    start += sizes[k][qri];
                    qri += 1;
                }
                let size = sizes[k][qri];
                let end = start + size;
                let bmi = matrices[k][qri];
                let bmj = matrices[k][qri + 1];
                let out = TheoraSetup::dequant_index(qti, pli, qi);
                for zz in 0..64usize {
                    let ci = ZIGZAG[zz];
                    let bm = (2 * (end - qi) * bases[bmi * 64 + ci]
                        + 2 * (qi - start) * bases[bmj * 64 + ci]
                        + size)
                        / (2 * size);
                    let qmin = if ci == 0 {
                        if qti == 0 { 16 } else { 32 }
                    } else if qti == 0 {
                        8
                    } else {
                        16
                    };
                    let scale = if ci == 0 { dc_scale[qi] } else { ac_scale[qi] };
                    dequant[out + zz] = (((scale * bm) / 100) * 4).clamp(qmin, 4096) as u16;
                }
            }
        }
    }

    TheoraSetup {
        loop_limits,
        dequant,
        huffman,
        huffman_root,
        huffman_root_bits,
    }
}

/// Stream description and fixed setup of a VP3.1 stream (`width` x `height`).
pub(crate) fn vp3(width: usize, height: usize) -> Option<(TheoraInfo, TheoraSetup)> {
    if width == 0 || height == 0 || width > 16384 || height > 16384 {
        return None;
    }
    let frame_width_mbs = width.div_ceil(16);
    let frame_height_mbs = height.div_ceil(16);
    let info = TheoraInfo {
        frame_width_mbs,
        frame_height_mbs,
        picture_width: width,
        picture_height: height,
        picture_x: 0,
        picture_y: frame_height_mbs * 16 - height,
        aspect_numerator: 1,
        aspect_denominator: 1,
        color_space: 0,
        pixel_format: 0,
    };

    let mut bases = Vec::with_capacity(192);
    bases.extend(vp3_tables::INTRA_LUMA.iter().map(|&v| v as usize));
    bases.extend(vp3_tables::INTRA_CHROMA.iter().map(|&v| v as usize));
    bases.extend(vp3_tables::INTER.iter().map(|&v| v as usize));

    let matrices = [
        vec![0, 0],
        vec![1, 1],
        vec![1, 1],
        vec![2, 2],
        vec![2, 2],
        vec![2, 2],
    ];
    let sizes: [Vec<usize>; 6] = [vec![63], vec![63], vec![63], vec![63], vec![63], vec![63]];

    let mut trees = Vec::with_capacity(80);
    for table in 0..80usize {
        let mut next: u64 = 0;
        let mut codes = Vec::with_capacity(32);
        for i in 0..32usize {
            let idx = (table * 32 + i) * 2;
            let token = vp3_tables::CODES[idx] as usize;
            let length = vp3_tables::CODES[idx + 1] as usize;
            codes.push(TheoraCode {
                value: next >> (32 - length),
                length,
                token,
            });
            next += 1u64 << (32 - length);
        }
        trees.push(codes);
    }

    let mut loop_limits = [0i32; 64];
    for (i, &v) in vp3_tables::LOOP_LIMITS.iter().enumerate() {
        loop_limits[i] = v as i32;
    }
    let mut ac_scale = [0usize; 64];
    for (i, &v) in vp3_tables::AC_SCALE.iter().enumerate() {
        ac_scale[i] = v as usize;
    }
    let mut dc_scale = [0usize; 64];
    for (i, &v) in vp3_tables::DC_SCALE.iter().enumerate() {
        dc_scale[i] = v as usize;
    }

    let setup = make_setup(
        loop_limits,
        &ac_scale,
        &dc_scale,
        &bases,
        &sizes,
        &matrices,
        &trees,
    );
    Some((info, setup))
}

#[derive(Clone, Copy)]
struct TheoraCode {
    value: u64,
    length: usize,
    token: usize,
}

fn read_tree(
    r: &mut TheoraBitReader<'_>,
    code: u64,
    length: usize,
    codes: &mut Vec<TheoraCode>,
) -> bool {
    if length > 32 {
        return false;
    }
    if r.read(1) == 1 {
        if codes.len() >= 32 {
            return false;
        }
        let token = r.read(5) as usize;
        codes.push(TheoraCode {
            value: code,
            length,
            token,
        });
        return true;
    }
    read_tree(r, code << 1, length + 1, codes) && read_tree(r, (code << 1) | 1, length + 1, codes)
}

fn build_table(codes: &[TheoraCode], out: &mut Vec<u32>) -> (usize, usize) {
    let longest = codes.iter().map(|c| c.length).max().unwrap_or(0);
    let bits = longest.clamp(1, 8);
    let start = out.len();
    out.resize(start + (1usize << bits), 0);
    let mut longer: BTreeMap<usize, Vec<TheoraCode>> = BTreeMap::new();

    for &c in codes {
        if c.length <= bits {
            let shift = bits - c.length;
            let first = (c.value as usize) << shift;
            let entry = (c.token as u32) | ((c.length as u32) << 8);
            for i in 0..(1usize << shift) {
                out[start + first + i] = entry;
            }
        } else {
            let rest = c.length - bits;
            let prefix = (c.value >> rest) as usize;
            let mask = (1u64 << rest) - 1;
            longer.entry(prefix).or_default().push(TheoraCode {
                value: c.value & mask,
                length: rest,
                token: c.token,
            });
        }
    }

    for (prefix, sub_codes) in longer {
        let (offset, sub_bits) = build_table(&sub_codes, out);
        out[start + prefix] = 0x8000_0000 | ((offset as u32) << 4) | (sub_bits as u32);
    }

    (start, bits)
}
