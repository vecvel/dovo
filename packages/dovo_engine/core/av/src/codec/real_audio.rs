//! RealMedia stream headers and RealAudio block deinterleaving (shared by the RealMedia reader
//! and the Matroska reader for `A_REAL/*` tracks).

use dovo_base::io;

pub const METADATA_NAMES: [&str; 4] = ["title", "author", "copyright", "comment"];

/// UTF-8 when valid, else Latin-1, without trailing NULs.
pub fn decode_text(d: &[u8]) -> String {
    let end = d.iter().position(|&b| b == 0).unwrap_or(d.len());
    let trimmed = &d[..end];
    match std::str::from_utf8(trimmed) {
        Ok(s) => s.to_string(),
        Err(_) => trimmed.iter().map(|&b| b as char).collect(),
    }
}

/// `count` bytes at `offset` of `d` as a big-endian u32.
#[inline]
pub fn be(d: &[u8], offset: usize, count: usize) -> u32 {
    io::be(d, offset, count)
}

#[derive(Clone, Debug)]
pub struct RealVideoHeader {
    pub four_cc: String,
    pub width: i64,
    pub height: i64,
    /// Frames per second in 16.16 fixed point (0: unknown).
    pub fps: i64,
    pub config: Vec<u8>,
}

impl RealVideoHeader {
    pub fn parse(d: &[u8]) -> Option<RealVideoHeader> {
        if d.len() < 26 || be(d, 4, 4) != 0x5649_444F {
            return None;
        }
        let fcc_bytes = &d[8..12];
        let four_cc = if fcc_bytes.iter().all(|b| b.is_ascii()) {
            fcc_bytes.iter().map(|&b| b as char).collect()
        } else {
            String::new()
        };
        let width = be(d, 12, 2) as i64;
        let height = be(d, 14, 2) as i64;
        let fps = be(d, 22, 4) as i64;
        let stated = be(d, 0, 4) as usize;
        let end = if stated >= 26 && stated <= d.len() { stated } else { d.len() };
        Some(RealVideoHeader { four_cc, width, height, fps, config: d[26..end].to_vec() })
    }

    pub fn codec_id(&self) -> String {
        match self.four_cc.as_str() {
            "RVTR" => "V_REAL/RV20".to_string(),
            _ => format!("V_REAL/{}", self.four_cc),
        }
    }
}

#[derive(Clone, Debug)]
pub struct RealAudioHeader {
    pub version: i64,
    pub four_cc: String,
    pub interleaver: String,
    pub flavor: usize,
    pub coded_frame_size: usize,
    pub sub_packet_height: usize,
    pub frame_size: usize,
    pub sub_packet_size: usize,
    pub sample_rate: i64,
    pub sample_bits: i64,
    pub channels: i64,
    pub config: Vec<u8>,
    pub length: usize,
}

const SIPRO_FRAME_BYTES: [usize; 4] = [29, 19, 37, 20];

struct HeaderReader<'a> {
    d: &'a [u8],
    offset: usize,
    failed: bool,
}

impl<'a> HeaderReader<'a> {
    fn new(d: &'a [u8]) -> HeaderReader<'a> {
        HeaderReader { d, offset: 0, failed: false }
    }

    fn take(&mut self, n: usize) -> bool {
        if self.offset + n > self.d.len() {
            self.failed = true;
            return false;
        }
        self.offset += n;
        true
    }

    fn skip(&mut self, n: usize) {
        let _ = self.take(n);
    }

    fn u16(&mut self) -> Option<usize> {
        self.take(2).then(|| be(self.d, self.offset - 2, 2) as usize)
    }

    fn u32(&mut self) -> Option<u32> {
        self.take(4).then(|| be(self.d, self.offset - 4, 4))
    }

    fn bytes(&mut self, n: usize) -> Option<&'a [u8]> {
        self.take(n).then(|| &self.d[self.offset - n..self.offset])
    }

    fn four_cc(&mut self) -> Option<String> {
        self.bytes(4).map(|b| String::from_utf8_lossy(b).into_owned())
    }

    fn string8(&mut self) -> Option<String> {
        if !self.take(1) {
            return None;
        }
        let n = self.d[self.offset - 1] as usize;
        self.bytes(n).map(decode_text)
    }
}

impl RealAudioHeader {
    pub fn codec_id(&self) -> String {
        match self.four_cc.as_str() {
            "lpcJ" => "A_REAL/14_4".to_string(),
            "28_8" => "A_REAL/28_8".to_string(),
            "cook" => "A_REAL/COOK".to_string(),
            "atrc" => "A_REAL/ATRC".to_string(),
            "sipr" => "A_REAL/SIPR".to_string(),
            "raac" | "racp" => "A_AAC".to_string(),
            "dnet" => "A_AC3".to_string(),
            _ => format!("A_REAL/{}", self.four_cc),
        }
    }

    pub fn codec_frame_size(&self) -> usize {
        match self.four_cc.as_str() {
            "lpcJ" => 20,
            "28_8" => self.coded_frame_size,
            "sipr" => SIPRO_FRAME_BYTES.get(self.flavor).copied().unwrap_or(0),
            "cook" | "atrc" => self.sub_packet_size,
            _ => 0,
        }
    }

    pub fn samples_per_frame(&self) -> i64 {
        match self.four_cc.as_str() {
            "lpcJ" | "28_8" => 160,
            "atrc" => 1024,
            "cook" => {
                if self.config.len() < 8 || self.channels <= 0 {
                    return 0;
                }
                let total = be(&self.config, 4, 2) as i64;
                Self::cook_samples(total, &self.config, self.channels)
            }
            "sipr" => match self.codec_frame_size() {
                20 => 160,
                19 => 144,
                29 => 288,
                37 => 480,
                _ => 0,
            },
            "raac" | "racp" => 1024,
            _ => 0,
        }
    }

    fn cook_samples(total: i64, config: &[u8], channels: i64) -> i64 {
        let version = be(config, 0, 4) >> 24;
        if version != 2 {
            return total / channels;
        }
        if config.len() < 20 {
            return total;
        }
        if be(config, 16, 4).count_ones() > 1 { total / 2 } else { total }
    }

    pub fn frame_duration_ns(&self) -> i64 {
        let samples = self.samples_per_frame();
        if samples <= 0 || self.sample_rate <= 0 {
            return 0;
        }
        samples * 1_000_000_000 / self.sample_rate
    }

    pub fn is_block_interleaved(&self) -> bool {
        matches!(self.interleaver.as_str(), "Int4" | "genr" | "sipr") && self.sub_packet_height > 0 && self.frame_size > 0
    }

    pub fn is_length_prefixed(&self) -> bool {
        self.interleaver == "vbrs" || self.interleaver == "vbrf"
    }

    pub fn parse(d: &[u8], standalone: bool) -> Option<RealAudioHeader> {
        let mut r = HeaderReader::new(d);
        if r.u32() != Some(0x2E72_61FD) {
            return None;
        }
        let version = r.u16()? as i64;
        let mut h = RealAudioHeader {
            version,
            four_cc: String::new(),
            interleaver: "Int0".to_string(),
            flavor: 0,
            coded_frame_size: 0,
            sub_packet_height: 1,
            frame_size: 0,
            sub_packet_size: 0,
            sample_rate: 0,
            sample_bits: 16,
            channels: 1,
            config: Vec::new(),
            length: 0,
        };
        if version == 3 {
            let header_size = r.u16()?;
            let start = r.offset;
            r.skip(8);
            let _ = r.u16();
            r.skip(4);
            for _ in METADATA_NAMES {
                let _ = r.string8();
            }
            h.four_cc = "lpcJ".to_string();
            h.sample_rate = 8000;
            h.channels = 1;
            h.interleaver = "Int0".to_string();
            h.length = r.offset.max(start + header_size);
            return (!r.failed && h.length <= d.len()).then_some(h);
        }
        if version != 4 && version != 5 {
            return None;
        }
        r.skip(2);
        let _ = r.u32();
        let _ = r.u32();
        let _ = r.u16();
        let _ = r.u32();
        h.flavor = r.u16().unwrap_or(0);
        h.coded_frame_size = r.u32().unwrap_or(0) as usize;
        r.skip(12);
        h.sub_packet_height = r.u16().unwrap_or(0);
        h.frame_size = r.u16().unwrap_or(0);
        h.sub_packet_size = r.u16().unwrap_or(0);
        r.skip(2);
        if version == 5 {
            r.skip(6);
        }
        h.sample_rate = r.u16().unwrap_or(0) as i64;
        r.skip(2);
        h.sample_bits = r.u16().unwrap_or(16) as i64;
        h.channels = r.u16().unwrap_or(0) as i64;
        if version == 5 {
            h.interleaver = r.four_cc().unwrap_or_default();
            h.four_cc = r.four_cc().unwrap_or_default();
        } else {
            h.interleaver = r.string8().unwrap_or_default();
            h.four_cc = r.string8().unwrap_or_default();
        }
        if r.failed {
            return None;
        }
        if standalone {
            r.skip(3);
            for _ in METADATA_NAMES {
                let _ = r.string8();
            }
        } else if matches!(h.four_cc.as_str(), "cook" | "atrc" | "sipr" | "raac" | "racp") {
            r.skip(if version == 5 { 4 } else { 3 });
            if let Some(length) = r.u32()
                && length > 0 && length < (1 << 20)
                    && let Some(bytes) = r.bytes(length as usize) {
                        h.config = if h.four_cc.starts_with("ra") { bytes[1..].to_vec() } else { bytes.to_vec() };
                    }
        }
        h.length = r.offset.min(d.len());
        (h.channels > 0 && h.sample_rate > 0 && h.is_valid()).then_some(h)
    }

    fn is_valid(&self) -> bool {
        match self.interleaver.as_str() {
            "Int4" => {
                self.coded_frame_size > 0
                    && self.sub_packet_height > 1
                    && self.coded_frame_size <= self.frame_size
                    && self.coded_frame_size * self.sub_packet_height == 2 * self.frame_size
            }
            "genr" => {
                self.sub_packet_size > 0
                    && self.sub_packet_size <= self.frame_size
                    && self.frame_size.is_multiple_of(self.sub_packet_size)
                    && self.sub_packet_height > 0
            }
            "sipr" => self.codec_frame_size() > 0 && self.frame_size > 0 && self.sub_packet_height > 0,
            "Int0" | "vbrs" | "vbrf" => true,
            _ => false,
        }
    }

    /// Matroska `A_REAL/*`: the codec id selects the interleaving.
    pub fn matroska(codec_id: &str, codec_private: Option<&[u8]>) -> Option<RealAudioHeader> {
        let data = codec_private?;
        let mut h = RealAudioHeader::parse(data, false)?;
        h.interleaver = match codec_id {
            "A_REAL/28_8" => "Int4",
            "A_REAL/COOK" | "A_REAL/ATRC" => "genr",
            "A_REAL/SIPR" => "sipr",
            _ => return None,
        }
        .to_string();
        if h.coded_frame_size == 0 || h.sub_packet_height == 0 || h.frame_size == 0 {
            return None;
        }
        let ok = match h.interleaver.as_str() {
            "Int4" => (h.sub_packet_height & 1) == 0 && 2 * h.frame_size == h.sub_packet_height * h.coded_frame_size,
            "genr" => h.sub_packet_size > 0 && h.frame_size % h.sub_packet_size == 0,
            _ => h.codec_frame_size() > 0,
        };
        ok.then_some(h)
    }
}

/// Reassembles a RealAudio interleave block from its rows and hands out the codec frames in it.
///
/// A block cut short (the stream ends, or the next block starts, before all its rows arrived in
/// full) still hands out every frame at its time: those whose bytes all arrived as they are, the
/// others empty, the decoders' sign of a lost frame.
#[derive(Clone)]
pub struct RealAudioDeinterleaver {
    pub header: RealAudioHeader,
    block: Vec<u8>,
    /// Rows of the current block received so far.
    rows: usize,
    /// Bytes received of each row of the current block.
    received: Vec<usize>,
    block_time_ns: i64,
}

const SIPRO_SWAPS: [(u8, u8); 38] = [
    (0, 63), (1, 22), (2, 44), (3, 90), (5, 81), (7, 31), (8, 86), (9, 58), (10, 36), (12, 68), (13, 39), (14, 73), (15, 53),
    (16, 69), (17, 57), (19, 88), (20, 34), (21, 71), (24, 46), (25, 94), (26, 54), (28, 75), (29, 50), (32, 70), (33, 92), (35, 74),
    (38, 85), (40, 56), (42, 87), (43, 65), (45, 59), (48, 79), (49, 93), (51, 89), (55, 95), (61, 76), (67, 83), (77, 80),
];

impl RealAudioDeinterleaver {
    pub fn new(header: RealAudioHeader) -> Option<RealAudioDeinterleaver> {
        let block_bytes = header.frame_size.checked_mul(header.sub_packet_height)?;
        if !header.is_block_interleaved()
            || header.codec_frame_size() == 0
            || block_bytes == 0
            || block_bytes > (1 << 24)
            || block_bytes < header.codec_frame_size()
        {
            return None;
        }
        let rows = header.sub_packet_height;
        Some(RealAudioDeinterleaver { header, block: vec![0u8; block_bytes], rows: 0, received: vec![0; rows], block_time_ns: 0 })
    }

    /// Drops a partly received block (a seek).
    pub fn reset(&mut self) {
        self.rows = 0;
    }

    /// Takes one row (`starts_block`: the container marks it the first of its block) and returns
    /// the frames (data, time) of each block it completes or interrupts.
    pub fn add(&mut self, data: &[u8], time_ns: i64, starts_block: bool) -> Vec<(Vec<u8>, i64)> {
        let mut out = Vec::new();
        if starts_block && self.rows > 0 {
            self.finish(&mut out);
        }
        if self.rows == 0 {
            self.block_time_ns = time_ns;
        }
        let y = self.rows;
        self.received[y] = data.len().min(self.header.frame_size);
        let block = &mut self.block;
        Self::spans(&self.header, y, |from, to, n| {
            if let Some(bytes) = data.get(from..data.len().min(from + n)) {
                block[to..to + bytes.len()].copy_from_slice(bytes);
            }
        });
        self.rows += 1;
        if self.rows == self.header.sub_packet_height {
            self.finish(&mut out);
        }
        out
    }

    /// At the end of the stream: the frames of a block not completed.
    pub fn flush(&mut self) -> Vec<(Vec<u8>, i64)> {
        let mut out = Vec::new();
        if self.rows > 0 {
            self.finish(&mut out);
        }
        out
    }

    fn finish(&mut self, out: &mut Vec<(Vec<u8>, i64)>) {
        let h = self.header.sub_packet_height;
        let w = self.header.frame_size;
        let received = self.rows;
        self.rows = 0;
        let complete = received == h && self.received.iter().all(|&n| n == w);
        // For a block cut short, which bytes arrived (0xFF each, so the nibble swaps below move
        // the marks with the data); the rest of the block holds stale bytes, never handed out.
        let mut present = Vec::new();
        if !complete {
            present = vec![0u8; self.block.len()];
            for (y, &got) in self.received.iter().enumerate().take(received) {
                Self::spans(&self.header, y, |from, to, n| {
                    present[to..to + got.saturating_sub(from).min(n)].fill(0xFF);
                });
            }
        }
        if self.header.interleaver == "sipr" {
            Self::unswap_sipro(&mut self.block, h, w);
            if !complete {
                Self::unswap_sipro(&mut present, h, w);
            }
        }
        let size = self.header.codec_frame_size();
        let frame_ns = self.header.frame_duration_ns();
        let mut ns = self.block_time_ns;
        for (k, frame) in self.block.chunks_exact(size).enumerate() {
            let whole = complete || present[k * size..(k + 1) * size].iter().all(|&b| b == 0xFF);
            out.push((if whole { frame.to_vec() } else { Vec::new() }, ns));
            ns = io::add(ns, frame_ns);
        }
    }

    /// Where row `y`'s bytes go in the block, as `(from, to, count)` runs inside the row and the
    /// block.
    fn spans(header: &RealAudioHeader, y: usize, mut run: impl FnMut(usize, usize, usize)) {
        let h = header.sub_packet_height;
        let w = header.frame_size;
        let mut put = |from: usize, to: usize, n: usize| {
            if n > 0 && from + n <= w && to + n <= w * h {
                run(from, to, n);
            }
        };
        match header.interleaver.as_str() {
            "Int4" => {
                let size = header.coded_frame_size;
                for x in 0..(h / 2) {
                    put(x * size, x * 2 * w + y * size, size);
                }
            }
            "genr" => {
                let size = header.sub_packet_size;
                for x in 0..(w / size) {
                    put(x * size, size * (h * x + h.div_ceil(2) * (y & 1) + (y >> 1)), size);
                }
            }
            _ => put(0, y * w, w),
        }
    }

    fn unswap_sipro(b: &mut [u8], rows: usize, row_bytes: usize) {
        let run = rows * row_bytes * 2 / 96;
        if run == 0 || run * 96 > b.len() * 2 {
            return;
        }
        let nibble = |b: &[u8], n: usize| -> u8 { (b[n >> 1] >> (4 * (n & 1))) & 0xF };
        let set = |b: &mut [u8], n: usize, v: u8| {
            let shift = 4 * (n & 1);
            b[n >> 1] = (b[n >> 1] & !(0xF << shift)) | (v << shift);
        };
        for &(p, q) in &SIPRO_SWAPS {
            let a = (p as usize) * run;
            let c = (q as usize) * run;
            for k in 0..run {
                let x = nibble(b, a + k);
                let y = nibble(b, c + k);
                set(b, a + k, y);
                set(b, c + k, x);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A 16 kbit/s Sipro stream's geometry: 6 rows of 320 bytes, 20-byte frames of 10 ms.
    fn sipro_16k() -> RealAudioDeinterleaver {
        let header = RealAudioHeader {
            version: 4,
            four_cc: "sipr".into(),
            interleaver: "sipr".into(),
            flavor: 3,
            coded_frame_size: 0,
            sub_packet_height: 6,
            frame_size: 320,
            sub_packet_size: 0,
            sample_rate: 16000,
            sample_bits: 16,
            channels: 1,
            config: Vec::new(),
            length: 0,
        };
        RealAudioDeinterleaver::new(header).unwrap()
    }

    fn row(y: usize) -> Vec<u8> {
        (0..320).map(|k| (y * 320 + k).wrapping_mul(97) as u8).collect()
    }

    #[test]
    fn a_block_cut_short_hands_out_every_frame_and_marks_the_lost() {
        let mut whole = sipro_16k();
        let mut complete = Vec::new();
        for y in 0..6 {
            complete.extend(whole.add(&row(y), 1_000_000_000, y == 0));
        }
        assert_eq!(complete.len(), 96);
        assert!(complete.iter().all(|(f, _)| f.len() == 20));

        // The stream ends after four rows: the end hands the block out.
        let mut ended = sipro_16k();
        for y in 0..4 {
            assert!(ended.add(&row(y), 1_000_000_000, y == 0).is_empty());
        }
        assert_eq!(ended.flush().len(), 96);

        // The file ends 63 bytes into the last row (the cut sample's case): that row closes the
        // block.
        let mut cut = sipro_16k();
        for y in 0..5 {
            assert!(cut.add(&row(y), 1_000_000_000, y == 0).is_empty());
        }
        let frames = cut.add(&row(5)[..63], 1_000_000_000, false);
        assert_eq!(frames.len(), 96);
        assert_eq!(frames.iter().filter(|(f, _)| f.is_empty()).count(), 13);
        for (k, ((got, at), (want, want_at))) in frames.iter().zip(&complete).enumerate() {
            assert_eq!(at, want_at);
            assert_eq!(*at, 1_000_000_000 + k as i64 * 10_000_000);
            assert!(got.is_empty() || got == want, "frame {k} handed out with other bytes");
        }
        assert!(cut.flush().is_empty(), "a flushed block is gone");
    }

    #[test]
    fn a_block_interrupted_by_the_next_one_is_handed_out_first() {
        let mut d = sipro_16k();
        for y in 0..3 {
            assert!(d.add(&row(y), 0, y == 0).is_empty());
        }
        let frames = d.add(&row(0), 960_000_000, true);
        assert_eq!(frames.len(), 96);
        assert_eq!(frames[0].1, 0);
        assert!(frames.iter().any(|(f, _)| f.is_empty()));
        for y in 1..6 {
            let out = d.add(&row(y), 960_000_000, false);
            assert_eq!(out.len(), if y == 5 { 96 } else { 0 });
        }

        // A seek drops a partial block.
        d.add(&row(0), 0, true);
        d.reset();
        assert!(d.flush().is_empty());
    }
}
