//! Vorbis identification and setup headers (Vorbis I specification, section 4.2).

use super::codebook::{ilog, VorbisCodebook};
use super::floor::VorbisFloor;
use crate::decoders::audio::bits::LsbBits;

pub struct VorbisIdentification {
    pub channels: usize,
    pub sample_rate: usize,
    pub blocksize0: usize,
    pub blocksize1: usize,
}

impl VorbisIdentification {
    pub fn parse(packet: &[u8]) -> Option<Self> {
        if packet.len() < 30 || packet[0] != 1 || &packet[1..7] != b"vorbis" {
            return None;
        }
        let u32_le = |i: usize| -> usize {
            u32::from_le_bytes([packet[i], packet[i + 1], packet[i + 2], packet[i + 3]]) as usize
        };
        if u32_le(7) != 0 {
            return None;
        }
        let channels = packet[11] as usize;
        let sample_rate = u32_le(12);
        let exp0 = (packet[28] & 0x0F) as u32;
        let exp1 = (packet[28] >> 4) as u32;
        if exp0 > 13 || exp1 > 13 {
            return None;
        }
        let blocksize0 = 1usize << exp0;
        let blocksize1 = 1usize << exp1;
        if channels == 0
            || sample_rate == 0
            || blocksize0 < 64
            || blocksize1 > 8192
            || blocksize0 > blocksize1
            || (packet[29] & 1) != 1
        {
            return None;
        }
        Some(Self { channels, sample_rate, blocksize0, blocksize1 })
    }
}

pub struct VorbisResidue {
    pub kind: usize,
    pub begin: usize,
    pub end: usize,
    pub partition_size: usize,
    pub classifications: usize,
    pub classbook: usize,
    pub books: Vec<[isize; 8]>,
}

impl VorbisResidue {
    fn from_bits(b: &mut LsbBits<'_>, codebooks: usize) -> Option<Self> {
        let kind = b.read(16) as usize;
        let begin = b.read(24) as usize;
        let end = b.read(24) as usize;
        let partition_size = b.read(24) as usize + 1;
        let classifications = b.read(6) as usize + 1;
        let classbook = b.read(8) as usize;
        let mut cascade = Vec::with_capacity(classifications);
        for _ in 0..classifications {
            let mut bits = b.read(3) as usize;
            if b.bit() {
                bits |= (b.read(5) as usize) << 3;
            }
            cascade.push(bits);
        }
        let mut books = Vec::with_capacity(classifications);
        for c in cascade {
            let mut passes = [-1isize; 8];
            for (pass, slot) in passes.iter_mut().enumerate() {
                if (c & (1 << pass)) != 0 {
                    *slot = b.read(8) as isize;
                }
            }
            books.push(passes);
        }
        if kind > 2
            || classbook >= codebooks
            || books
                .iter()
                .any(|p| p.iter().any(|&bk| bk >= codebooks as isize))
        {
            return None;
        }
        Some(Self {
            kind,
            begin,
            end,
            partition_size,
            classifications,
            classbook,
            books,
        })
    }
}

pub struct VorbisMapping {
    pub coupling: Vec<(usize, usize)>,
    pub mux: Vec<usize>,
    pub submap_floor: Vec<usize>,
    pub submap_residue: Vec<usize>,
}

impl VorbisMapping {
    fn from_bits(
        b: &mut LsbBits<'_>,
        channels: usize,
        floors: usize,
        residues: usize,
    ) -> Option<Self> {
        if b.read(16) != 0 {
            return None;
        }
        let submaps = if b.bit() { b.read(4) as usize + 1 } else { 1 };
        let mut coupling = Vec::new();
        if b.bit() {
            let steps = b.read(8) as usize + 1;
            let bits = ilog(channels - 1);
            for _ in 0..steps {
                let m = b.read(bits) as usize;
                let a = b.read(bits) as usize;
                if m == a || m >= channels || a >= channels {
                    return None;
                }
                coupling.push((m, a));
            }
        }
        if b.read(2) != 0 {
            return None;
        }
        let mut mux = vec![0usize; channels];
        if submaps > 1 {
            for slot in &mut mux {
                let v = b.read(4) as usize;
                if v >= submaps {
                    return None;
                }
                *slot = v;
            }
        }
        let mut submap_floor = Vec::with_capacity(submaps);
        let mut submap_residue = Vec::with_capacity(submaps);
        for _ in 0..submaps {
            b.skip(8);
            let f = b.read(8) as usize;
            let r = b.read(8) as usize;
            if f >= floors || r >= residues {
                return None;
            }
            submap_floor.push(f);
            submap_residue.push(r);
        }
        Some(Self { coupling, mux, submap_floor, submap_residue })
    }
}

pub struct VorbisMode {
    pub long: bool,
    pub mapping: usize,
}

pub struct VorbisSetup {
    pub codebooks: Vec<VorbisCodebook>,
    pub floors: Vec<VorbisFloor>,
    pub residues: Vec<VorbisResidue>,
    pub mappings: Vec<VorbisMapping>,
    pub modes: Vec<VorbisMode>,
}

impl VorbisSetup {
    pub fn parse(packet: &[u8], id: &VorbisIdentification) -> Option<Self> {
        if packet.len() <= 7 || packet[0] != 5 || &packet[1..7] != b"vorbis" {
            return None;
        }
        let mut b = LsbBits::new(&packet[7..]);
        let book_count = b.read(8) as usize + 1;
        let mut codebooks = Vec::with_capacity(book_count);
        for _ in 0..book_count {
            codebooks.push(VorbisCodebook::from_bits(&mut b)?);
        }
        let time_count = b.read(6) as usize + 1;
        for _ in 0..time_count {
            if b.read(16) != 0 {
                return None;
            }
        }
        let floor_count = b.read(6) as usize + 1;
        let mut floors = Vec::with_capacity(floor_count);
        for _ in 0..floor_count {
            floors.push(VorbisFloor::read(&mut b, codebooks.len(), id)?);
        }
        let residue_count = b.read(6) as usize + 1;
        let mut residues = Vec::with_capacity(residue_count);
        for _ in 0..residue_count {
            residues.push(VorbisResidue::from_bits(&mut b, codebooks.len())?);
        }
        let mapping_count = b.read(6) as usize + 1;
        let mut mappings = Vec::with_capacity(mapping_count);
        for _ in 0..mapping_count {
            mappings.push(VorbisMapping::from_bits(
                &mut b,
                id.channels,
                floors.len(),
                residues.len(),
            )?);
        }
        let mode_count = b.read(6) as usize + 1;
        let mut modes = Vec::with_capacity(mode_count);
        for _ in 0..mode_count {
            let long = b.bit();
            if b.read(16) != 0 || b.read(16) != 0 {
                return None;
            }
            let mapping = b.read(8) as usize;
            if mapping >= mappings.len() {
                return None;
            }
            modes.push(VorbisMode { long, mapping });
        }
        if !b.bit() || b.exhausted() {
            return None;
        }
        Some(Self { codebooks, floors, residues, mappings, modes })
    }

    /// Unpacks the three Xiph-laced header packets from Matroska `CodecPrivate`.
    pub fn headers(data: &[u8]) -> Option<[&[u8]; 3]> {
        if data.len() <= 3 || data[0] != 2 {
            return None;
        }
        let mut offset = 1usize;
        let mut sizes = [0usize; 2];
        for slot in &mut sizes {
            let mut size = 0usize;
            while offset < data.len() {
                let v = data[offset] as usize;
                offset += 1;
                size += v;
                if v < 255 {
                    break;
                }
            }
            *slot = size;
        }
        let total_first_two = offset.checked_add(sizes[0])?.checked_add(sizes[1])?;
        if total_first_two > data.len() {
            return None;
        }
        let first = &data[offset..offset + sizes[0]];
        let second = &data[offset + sizes[0]..total_first_two];
        let third = &data[total_first_two..];
        Some([first, second, third])
    }
}
