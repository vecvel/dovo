//! Vorbis header parsing for container readers (Ogg): identification header, setup header mode
//! block-size flags, and `ilog` (Vorbis I §4.2, §9.2.1).

use std::collections::HashSet;

#[derive(Clone, Copy, Debug)]
pub struct VorbisIdentification {
    pub channels: i64,
    pub sample_rate: i64,
    pub blocksize0: usize,
    pub blocksize1: usize,
}

impl VorbisIdentification {
    pub fn parse(packet: &[u8]) -> Option<VorbisIdentification> {
        if packet.len() < 30 || packet[0] != 1 || &packet[1..7] != b"vorbis" {
            return None;
        }
        let u32_le = |i: usize| -> usize { u32::from_le_bytes([packet[i], packet[i + 1], packet[i + 2], packet[i + 3]]) as usize };
        if u32_le(7) != 0 {
            return None;
        }
        let channels = packet[11] as i64;
        let sample_rate = u32_le(12) as i64;
        let blocksize0 = 1usize.checked_shl((packet[28] & 0x0F) as u32)?;
        let blocksize1 = 1usize.checked_shl((packet[28] >> 4) as u32)?;
        if channels <= 0 || sample_rate <= 0 || blocksize0 < 64 || blocksize1 > 8192 || blocksize0 > blocksize1 || (packet[29] & 1) != 1 {
            return None;
        }
        Some(VorbisIdentification { channels, sample_rate, blocksize0, blocksize1 })
    }
}

#[inline]
pub fn ilog(x: i64) -> i64 {
    if x <= 0 { 0 } else { (64 - x.leading_zeros()) as i64 }
}

struct LsbBits<'a> {
    bytes: &'a [u8],
    position: usize,
}

impl<'a> LsbBits<'a> {
    fn new(bytes: &'a [u8]) -> LsbBits<'a> {
        LsbBits { bytes, position: 0 }
    }

    fn exhausted(&self) -> bool {
        self.position > self.bytes.len() * 8
    }

    fn window(&self, byte: usize) -> u64 {
        if byte + 8 <= self.bytes.len() {
            u64::from_le_bytes(self.bytes[byte..byte + 8].try_into().unwrap())
        } else {
            let mut w = 0u64;
            for k in 0..8 {
                if byte + k >= self.bytes.len() {
                    break;
                }
                w |= (self.bytes[byte + k] as u64) << (8 * k);
            }
            w
        }
    }

    fn peek(&self, n: usize) -> u32 {
        let byte = self.position >> 3;
        if n == 0 || byte >= self.bytes.len() {
            return 0;
        }
        let w = self.window(byte) >> (self.position & 7);
        let mask = if n >= 32 { u32::MAX as u64 } else { (1u64 << n) - 1 };
        (w & mask) as u32
    }

    fn read(&mut self, n: usize) -> u32 {
        let v = self.peek(n);
        self.position += n;
        v
    }

    fn bit(&mut self) -> bool {
        self.read(1) == 1
    }

    fn skip(&mut self, n: usize) {
        self.position += n;
    }
}

fn lookup1_values(entries: usize, dimensions: usize) -> usize {
    if dimensions == 0 {
        return 0;
    }
    let mut r = (entries as f64).powf(1.0 / dimensions as f64) as usize;
    let fits = |v: usize| -> bool {
        let mut p = 1usize;
        for _ in 0..dimensions {
            let Some(next) = p.checked_mul(v) else { return false };
            p = next;
            if p > entries {
                return false;
            }
        }
        true
    };
    while fits(r + 1) {
        r += 1;
    }
    while r > 0 && !fits(r) {
        r -= 1;
    }
    r
}

fn validate_codebook(b: &mut LsbBits<'_>) -> bool {
    if b.read(24) != 0x564342 {
        return false;
    }
    let dimensions = b.read(16) as usize;
    let entries = b.read(24) as usize;
    if entries == 0 {
        return false;
    }
    let mut lengths = vec![0u8; entries];
    if b.bit() {
        let mut entry = 0usize;
        let mut length = b.read(5) as usize + 1;
        while entry < entries {
            let count = b.read(ilog((entries - entry) as i64) as usize) as usize;
            if entry + count > entries || length > 32 {
                return false;
            }
            lengths[entry..entry + count].fill(length as u8);
            entry += count;
            length += 1;
        }
    } else {
        let sparse = b.bit();
        for l in &mut lengths {
            if !sparse || b.bit() {
                *l = (b.read(5) + 1) as u8;
            }
        }
    }
    let lookup = b.read(4);
    if lookup == 1 || lookup == 2 {
        let _ = b.read(32);
        let _ = b.read(32);
        let value_bits = b.read(4) as usize + 1;
        let _ = b.bit();
        let values = if lookup == 1 { lookup1_values(entries, dimensions) } else { entries.saturating_mul(dimensions) };
        if values > (1 << 24) || dimensions == 0 || entries.saturating_mul(dimensions) > (1 << 22) {
            return false;
        }
        for _ in 0..values {
            let _ = b.read(value_bits);
            if b.exhausted() {
                return false;
            }
        }
    } else if lookup != 0 {
        return false;
    }
    if b.exhausted() {
        return false;
    }
    // Validate canonical Huffman code assignment matches VorbisCodebook.buildDecoder.
    let used: Vec<usize> = (0..entries).filter(|&i| lengths[i] > 0).collect();
    if used.len() > 1 {
        let mut available = [0u32; 33];
        let mut first = true;
        for entry in used {
            let length = lengths[entry] as usize;
            if first {
                for (l, slot) in available.iter_mut().enumerate().take(length + 1).skip(1) {
                    *slot = if l == 32 { 1 } else { 1u32 << (32 - l) };
                }
                first = false;
            } else {
                let mut z = length;
                while z > 0 && available[z] == 0 {
                    z -= 1;
                }
                if z == 0 {
                    return false;
                }
                let code = available[z];
                available[z] = 0;
                if z != length {
                    for y in ((z + 1)..=length).rev() {
                        available[y] = code.wrapping_add(if y == 32 { 1 } else { 1u32 << (32 - y) });
                    }
                }
            }
        }
    }
    true
}

fn validate_floor(b: &mut LsbBits<'_>, codebooks: usize) -> bool {
    match b.read(16) {
        0 => {
            let order = b.read(8);
            let rate = b.read(16);
            let bark_map_size = b.read(16);
            let _ = b.read(6);
            let _ = b.read(8);
            let count = b.read(4) as usize + 1;
            for _ in 0..count {
                if b.read(8) as usize >= codebooks {
                    return false;
                }
            }
            order > 0 && bark_map_size > 0 && rate > 0
        }
        1 => {
            let partitions = b.read(5) as usize;
            let mut classes = Vec::with_capacity(partitions);
            for _ in 0..partitions {
                classes.push(b.read(4) as usize);
            }
            let class_count = classes.iter().copied().max().map_or(0, |m| m + 1);
            let mut dims = Vec::with_capacity(class_count);
            for _ in 0..class_count {
                dims.push(b.read(3) as usize + 1);
                let sub = b.read(2) as usize;
                let master = if sub != 0 { b.read(8) as usize } else { 0 };
                if master >= codebooks {
                    return false;
                }
                for _ in 0..(1usize << sub) {
                    let sb = b.read(8) as i32 - 1;
                    if sb >= codebooks as i32 {
                        return false;
                    }
                }
            }
            let _ = b.read(2);
            let range_bits = b.read(4) as usize;
            let mut x = vec![0usize, 1usize << range_bits];
            for c in classes {
                for _ in 0..dims[c] {
                    x.push(b.read(range_bits) as usize);
                }
            }
            if x.len() > 65 * 4 || b.exhausted() {
                return false;
            }
            let uniq: HashSet<usize> = x.iter().copied().collect();
            uniq.len() == x.len()
        }
        _ => false,
    }
}

fn validate_residue(b: &mut LsbBits<'_>, codebooks: usize) -> bool {
    let rtype = b.read(16);
    let _ = b.read(24);
    let _ = b.read(24);
    let _ = b.read(24);
    let classifications = b.read(6) as usize + 1;
    let classbook = b.read(8) as usize;
    if rtype > 2 || classbook >= codebooks {
        return false;
    }
    let mut cascade = Vec::with_capacity(classifications);
    for _ in 0..classifications {
        let mut bits = b.read(3);
        if b.bit() {
            bits |= b.read(5) << 3;
        }
        cascade.push(bits);
    }
    for c in cascade {
        for pass in 0..8 {
            if c & (1 << pass) != 0 && b.read(8) as usize >= codebooks {
                return false;
            }
        }
    }
    true
}

fn validate_mapping(b: &mut LsbBits<'_>, channels: i64, floors: usize, residues: usize) -> bool {
    if b.read(16) != 0 {
        return false;
    }
    let submaps = if b.bit() { b.read(4) as usize + 1 } else { 1 };
    if b.bit() {
        let steps = b.read(8) as usize + 1;
        let bits = ilog(channels - 1) as usize;
        for _ in 0..steps {
            let m = b.read(bits) as i64;
            let a = b.read(bits) as i64;
            if m == a || m >= channels || a >= channels {
                return false;
            }
        }
    }
    if b.read(2) != 0 {
        return false;
    }
    if submaps > 1 {
        for _ in 0..channels {
            if b.read(4) as usize >= submaps {
                return false;
            }
        }
    }
    for _ in 0..submaps {
        b.skip(8);
        let floor = b.read(8) as usize;
        let residue = b.read(8) as usize;
        if floor >= floors || residue >= residues {
            return false;
        }
    }
    true
}

/// The `long` flag of each Vorbis mode in the setup packet (`type == 5`), or None if invalid.
pub fn setup_mode_longs(packet: &[u8], id: &VorbisIdentification) -> Option<Vec<bool>> {
    if packet.len() <= 7 || packet[0] != 5 || &packet[1..7] != b"vorbis" {
        return None;
    }
    let mut b = LsbBits::new(&packet[7..]);
    let book_count = b.read(8) as usize + 1;
    for _ in 0..book_count {
        if !validate_codebook(&mut b) {
            return None;
        }
    }
    let time_count = b.read(6) as usize + 1;
    for _ in 0..time_count {
        if b.read(16) != 0 {
            return None;
        }
    }
    let floor_count = b.read(6) as usize + 1;
    for _ in 0..floor_count {
        if !validate_floor(&mut b, book_count) {
            return None;
        }
    }
    let residue_count = b.read(6) as usize + 1;
    for _ in 0..residue_count {
        if !validate_residue(&mut b, book_count) {
            return None;
        }
    }
    let mapping_count = b.read(6) as usize + 1;
    for _ in 0..mapping_count {
        if !validate_mapping(&mut b, id.channels, floor_count, residue_count) {
            return None;
        }
    }
    let mode_count = b.read(6) as usize + 1;
    let mut modes = Vec::with_capacity(mode_count);
    for _ in 0..mode_count {
        let long = b.bit();
        if b.read(16) != 0 || b.read(16) != 0 {
            return None;
        }
        let mapping = b.read(8) as usize;
        if mapping >= mapping_count {
            return None;
        }
        modes.push(long);
    }
    if !b.bit() || b.exhausted() {
        return None;
    }
    Some(modes)
}
