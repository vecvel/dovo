//! AAC in LATM inside LOAS (ISO/IEC 14496-3 §1.7), the framing of MPEG-TS stream type 0x11 used
//! by DVB broadcasts: AudioSyncStream frames (0x2B7 sync, 13-bit length) carry AudioMuxElements
//! whose StreamMuxConfig holds the AudioSpecificConfig. Hands out raw AAC access units with that
//! configuration, as Matroska stores AAC.
//!
//! Supported: audioMuxVersion 0 and 1 (not 1/1), one programme and one layer, frameLengthType 0
//! (byte-counted payloads), any number of subframes; configurations with a program config element.

use std::collections::VecDeque;

#[derive(Clone, Debug, PartialEq)]
pub struct LatmFrame {
    pub data: Vec<u8>,
    pub pts_ns: Option<i64>,
    /// The AudioSpecificConfig in force.
    pub config: Vec<u8>,
    pub sample_rate: f64,
    pub channels: i64,
}

impl LatmFrame {
    pub fn duration_ns(&self) -> i64 {
        if self.sample_rate > 0.0 {
            (1024.0 / self.sample_rate * 1_000_000_000.0) as i64
        } else {
            0
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct LatmFramer {
    buffer: Vec<u8>,
    marks: VecDeque<(usize, i64)>,
    consumed: usize,
    next_pts_ns: Option<i64>,
    ready: VecDeque<LatmFrame>,
    config: Option<Vec<u8>>,
    sample_rate: f64,
    channels: i64,
    mux_version: i64,
    subframes: i64,
    frame_length_type: i64,
}

impl LatmFramer {
    pub fn new() -> LatmFramer {
        LatmFramer {
            subframes: 1,
            ..Default::default()
        }
    }

    pub fn reset(&mut self) {
        self.buffer.clear();
        self.marks.clear();
        self.consumed = 0;
        self.next_pts_ns = None;
        self.ready.clear();
    }

    pub fn push(&mut self, bytes: &[u8], pts_ns: Option<i64>) {
        if let Some(pts) = pts_ns {
            self.marks.push_back((self.consumed + self.buffer.len(), pts));
        }
        self.buffer.extend_from_slice(bytes);
        self.split();
    }

    pub fn next_frame(&mut self) -> Option<LatmFrame> {
        self.ready.pop_front()
    }

    /// Every whole AudioSyncStream frame in the buffer.
    fn split(&mut self) {
        let mut i = 0usize;
        while i + 3 <= self.buffer.len() {
            if self.buffer[i] != 0x56 || (self.buffer[i + 1] & 0xE0) != 0xE0 {
                i += 1;
                continue;
            }
            let length = ((self.buffer[i + 1] & 0x1F) as usize) << 8 | self.buffer[i + 2] as usize;
            if i + 3 + length > self.buffer.len() {
                break;
            }
            let start = self.consumed + i;
            let mut pts = None;
            while let Some(&(offset, p)) = self.marks.front() {
                if offset <= start {
                    pts = Some(p);
                    self.marks.pop_front();
                } else {
                    break;
                }
            }
            if let Some(p) = pts {
                self.next_pts_ns = Some(p);
            }
            let elem = self.buffer[i + 3..i + 3 + length].to_vec();
            self.element(&elem);
            i += 3 + length;
        }
        if i > 0 {
            self.buffer.drain(..i);
            self.consumed += i;
        }
    }

    /// One AudioMuxElement with muxConfigPresent = 1.
    fn element(&mut self, bytes: &[u8]) {
        let mut r = BitCursor::new(bytes);
        if !r.flag() && !self.read_stream_mux_config(&mut r) {
            self.config = None;
            return;
        }
        let Some(config) = self.config.clone() else { return };
        if !matches!(self.mux_version, 0 | 1) || self.frame_length_type != 0 {
            return;
        }
        for _ in 0..self.subframes {
            let mut length = 0usize;
            loop {
                let b = r.read(8) as usize;
                length += b;
                if b != 255 || r.overrun() {
                    break;
                }
            }
            if length == 0 || r.remaining() < length as isize * 8 {
                return;
            }
            let mut payload = vec![0u8; length];
            for slot in &mut payload {
                *slot = r.read(8) as u8;
            }
            let frame = LatmFrame {
                data: payload,
                pts_ns: self.next_pts_ns,
                config: config.clone(),
                sample_rate: self.sample_rate,
                channels: self.channels,
            };
            if let Some(pts) = self.next_pts_ns {
                self.next_pts_ns = Some(pts + frame.duration_ns());
            }
            self.ready.push_back(frame);
        }
    }

    fn latm_value(r: &mut BitCursor) -> i64 {
        let bytes = r.read(2);
        let mut v = 0i64;
        for _ in 0..=bytes {
            v = v << 8 | r.read(8);
        }
        v
    }

    fn read_stream_mux_config(&mut self, r: &mut BitCursor) -> bool {
        self.mux_version = r.read(1);
        if self.mux_version == 1 {
            if r.read(1) != 0 {
                return false;
            }
            let _ = Self::latm_value(r);
        }
        r.skip(1);
        self.subframes = r.read(6) + 1;
        if r.read(4) != 0 || r.read(3) != 0 {
            return false;
        }
        let asc_start: usize;
        let asc_end: usize;
        if self.mux_version == 0 {
            asc_start = r.position;
            let Some((rate, channels)) = Self::parse_asc(r) else { return false };
            asc_end = r.position;
            self.sample_rate = rate;
            self.channels = channels;
        } else {
            let length = Self::latm_value(r).max(0) as usize;
            asc_start = r.position;
            let mut probe = *r;
            let Some((rate, channels)) = Self::parse_asc(&mut probe) else { return false };
            asc_end = probe.position.min(asc_start + length);
            self.sample_rate = rate;
            self.channels = channels;
            r.skip(length);
        }
        self.config = Some(r.bits(asc_start, asc_end));
        self.frame_length_type = r.read(3);
        match self.frame_length_type {
            0 => r.skip(8),
            1 => r.skip(9),
            _ => return false,
        }
        if r.flag() {
            if self.mux_version == 1 {
                let _ = Self::latm_value(r);
            } else {
                let mut more = true;
                while more && !r.overrun() {
                    more = r.flag();
                    r.skip(8);
                }
            }
        }
        if r.flag() {
            r.skip(8);
        }
        !r.overrun()
    }

    const RATES: [f64; 13] = [96000.0, 88200.0, 64000.0, 48000.0, 44100.0, 32000.0, 24000.0, 22050.0, 16000.0, 12000.0, 11025.0, 8000.0, 7350.0];

    /// An AudioSpecificConfig: the core rate and the channel count (the reader ends past it).
    pub fn parse_asc(r: &mut BitCursor) -> Option<(f64, i64)> {
        let start = r.position;
        fn object_type(r: &mut BitCursor) -> i64 {
            let t = r.read(5);
            if t == 31 { 32 + r.read(6) } else { t }
        }
        fn rate(r: &mut BitCursor) -> Option<f64> {
            let index = r.read(4) as usize;
            if index == 15 {
                return Some(r.read(24) as f64);
            }
            LatmFramer::RATES.get(index).copied()
        }
        let mut aot = object_type(r);
        let core = rate(r)?;
        let mut channel_config = r.read(4);
        if aot == 5 || aot == 29 {
            let _ = rate(r);
            aot = object_type(r);
            if aot == 22 {
                channel_config = r.read(4);
            }
        }
        let mut channels = if channel_config == 7 { 8 } else { channel_config };
        match aot {
            1 | 2 | 3 | 4 | 6 | 7 | 17 | 19 | 20 | 21 | 22 | 23 => {
                r.skip(1);
                if r.flag() {
                    r.skip(14);
                }
                let extension_flag = r.flag();
                if channel_config == 0 {
                    channels = Self::program_config(r, start);
                }
                if aot == 6 || aot == 20 {
                    r.skip(3);
                }
                if extension_flag {
                    if aot == 22 {
                        r.skip(5 + 11);
                    }
                    if matches!(aot, 17 | 19 | 20 | 23) {
                        r.skip(3);
                    }
                    r.skip(1);
                }
            }
            _ => return None,
        }
        if matches!(aot, 17 | 19 | 20 | 21 | 22 | 23 | 24 | 25 | 26 | 27 | 39) && r.read(2) >= 2 {
            return None;
        }
        if r.overrun() || channels <= 0 {
            return None;
        }
        Some((core, channels))
    }

    fn program_config(r: &mut BitCursor, asc_start: usize) -> i64 {
        r.skip(4 + 2 + 4);
        let front = r.read(4);
        let side = r.read(4);
        let back = r.read(4);
        let lfe = r.read(2);
        let assoc = r.read(3);
        let cc = r.read(4);
        if r.flag() {
            r.skip(4);
        }
        if r.flag() {
            r.skip(4);
        }
        if r.flag() {
            r.skip(3);
        }
        let mut channels = 0;
        for _ in 0..(front + side + back) {
            channels += if r.flag() { 2 } else { 1 };
            r.skip(4);
        }
        channels += lfe;
        r.skip((lfe * 4 + assoc * 4 + cc * 5).max(0) as usize);
        let offset = (r.position - asc_start) & 7;
        if offset != 0 {
            r.skip(8 - offset);
        }
        let comment = r.read(8).max(0) as usize;
        r.skip(comment * 8);
        channels
    }
}

/// Big-endian bit reads over bytes (zeros past the end).
#[derive(Clone, Copy)]
pub struct BitCursor<'a> {
    bytes: &'a [u8],
    pub position: usize,
}

impl<'a> BitCursor<'a> {
    pub fn new(bytes: &'a [u8]) -> BitCursor<'a> {
        BitCursor { bytes, position: 0 }
    }

    pub fn remaining(&self) -> isize {
        self.bytes.len() as isize * 8 - self.position as isize
    }

    pub fn overrun(&self) -> bool {
        self.position > self.bytes.len() * 8
    }

    pub fn skip(&mut self, n: usize) {
        self.position += n;
    }

    pub fn flag(&mut self) -> bool {
        self.read(1) == 1
    }

    pub fn read(&mut self, n: usize) -> i64 {
        let mut v = 0i64;
        for _ in 0..n {
            let byte = self.position >> 3;
            let bit = if byte < self.bytes.len() {
                ((self.bytes[byte] >> (7 - (self.position & 7) as u8)) & 1) as i64
            } else {
                0
            };
            v = v << 1 | bit;
            self.position += 1;
        }
        v
    }

    /// The bits [from, to) packed into bytes (the last one zero-padded).
    pub fn bits(&self, from: usize, to: usize) -> Vec<u8> {
        let mut copy = *self;
        copy.position = from;
        let mut out = Vec::new();
        let mut left = to.saturating_sub(from);
        while left > 0 {
            let n = left.min(8);
            out.push((copy.read(n) << (8 - n)) as u8);
            left -= n;
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pack(bits: &[u8]) -> Vec<u8> {
        let mut out = vec![0u8; bits.len().div_ceil(8)];
        for (i, &b) in bits.iter().enumerate() {
            if b != 0 {
                out[i >> 3] |= 1 << (7 - (i & 7));
            }
        }
        out
    }

    fn push_bits(dst: &mut Vec<u8>, v: u64, n: usize) {
        for i in (0..n).rev() {
            dst.push(((v >> i) & 1) as u8);
        }
    }

    #[test]
    fn loas_aac_lc_stereo_48k() {
        // StreamMuxConfig: useSameStreamMux=0, version=0, allSame=1, numSubFrames=0, numProgram=0, numLayer=0,
        // ASC = AOT 2 (AAC-LC), freqIdx 3 (48kHz), ch 2, frameLengthFlag=0, depends=0, ext=0 (16 bits: 0x11, 0x90)
        // frameLengthType=0, latmBufferFullness=0xff (8 bits), otherData=0, crc=0, payloadLength=3, payload=[0xaa,0xbb,0xcc]
        let mut b = Vec::new();
        push_bits(&mut b, 0, 1); // useSameStreamMux = 0
        push_bits(&mut b, 0, 1); // audioMuxVersion = 0
        push_bits(&mut b, 1, 1); // allStreamsSameTimeFraming = 1
        push_bits(&mut b, 0, 6); // numSubFrames = 0 (1 subframe)
        push_bits(&mut b, 0, 4); // numProgram = 0
        push_bits(&mut b, 0, 3); // numLayer = 0
        push_bits(&mut b, 2, 5); // AOT = 2
        push_bits(&mut b, 3, 4); // 48000
        push_bits(&mut b, 2, 4); // 2 channels
        push_bits(&mut b, 0, 3); // GASpecificConfig (3 zeros)
        push_bits(&mut b, 0, 3); // frameLengthType = 0
        push_bits(&mut b, 0xff, 8); // bufferFullness
        push_bits(&mut b, 0, 1); // otherDataPresent
        push_bits(&mut b, 0, 1); // crcCheckPresent
        push_bits(&mut b, 3, 8); // payloadLengthInfo = 3
        push_bits(&mut b, 0xaa, 8);
        push_bits(&mut b, 0xbb, 8);
        push_bits(&mut b, 0xcc, 8);
        let elem = pack(&b);
        let mut loas = vec![0x56, 0xE0 | ((elem.len() >> 8) as u8 & 0x1F), elem.len() as u8];
        loas.extend_from_slice(&elem);

        let mut f = LatmFramer::new();
        f.push(&loas, Some(100_000));
        let frame = f.next_frame().unwrap();
        assert_eq!(frame.data, vec![0xaa, 0xbb, 0xcc]);
        assert_eq!(frame.config, vec![0x11, 0x90]);
        assert_eq!(frame.sample_rate, 48000.0);
        assert_eq!(frame.channels, 2);
        assert_eq!(frame.pts_ns, Some(100_000));
        assert!(f.next_frame().is_none());
    }
}
