//! MPEG-4 Part 2 (ISO/IEC 14496-2) header reading the readers need: start codes and the video
//! object layer (§6.2.3), whose size, pixel aspect and time base describe a track.

/// Big-endian bits over a byte slice; past the end it reads zeros, and `overrun` tells.
pub struct M4vBits<'a> {
    bytes: &'a [u8],
    end_bit: i64,
    pub position: i64,
}

impl<'a> M4vBits<'a> {
    pub fn new(bytes: &'a [u8], from_byte: usize) -> M4vBits<'a> {
        M4vBits { bytes, end_bit: bytes.len() as i64 * 8, position: from_byte as i64 * 8 }
    }

    pub fn overrun(&self) -> bool {
        self.position > self.end_bit
    }

    /// The next `n` bits (n ≤ 32) without moving.
    pub fn peek(&self, n: i64) -> u32 {
        let byte = (self.position >> 3) as usize;
        let mut word: u64 = 0;
        for k in 0..8 {
            word = word << 8 | *self.bytes.get(byte + k).unwrap_or(&0) as u64;
        }
        ((word << (self.position & 7)) >> (64 - n)) as u32
    }

    pub fn read(&mut self, n: i64) -> i64 {
        if n <= 0 {
            return 0;
        }
        let v = self.peek(n) as i64;
        self.position += n;
        v
    }

    pub fn flag(&mut self) -> bool {
        self.read(1) == 1
    }

    pub fn skip(&mut self, n: i64) {
        self.position += n;
    }

    /// A marker bit (not checked: damaged streams still decode).
    pub fn marker(&mut self) {
        self.position += 1;
    }
}

/// Offsets of the bytes after each 0x000001 prefix (the start code value's position).
pub fn start_codes(bytes: &[u8]) -> Vec<usize> {
    let mut out = Vec::new();
    let mut i = 0;
    while i + 3 <= bytes.len() {
        if bytes[i + 2] > 1 {
            i += 3;
        } else if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
            out.push(i + 3);
            i += 3;
        } else {
            i += 1;
        }
    }
    out
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Sprite {
    None = 0,
    Static = 1,
    Gmc = 2,
}

/// What a video object layer header says (the scalar fields; the quantiser matrices are read past).
#[derive(Clone, Debug, PartialEq)]
pub struct Vol {
    pub verid: i64,
    pub object_type: i64,
    pub par_width: i64,
    pub par_height: i64,
    pub low_delay: bool,
    pub control_parameters: bool,
    pub shape: i64,
    pub time_resolution: i64,
    pub time_increment_bits: i64,
    pub fixed_rate: bool,
    pub fixed_increment: i64,
    pub width: i64,
    pub height: i64,
    pub interlaced: bool,
    pub sprite: Sprite,
    pub warping_points: i64,
    pub quarter_sample: bool,
    pub mpeg_quant: bool,
    pub bits_per_pixel: i64,
    pub has_complexity: bool,
    pub data_partitioned: bool,
    pub reversible_vlc: bool,
    pub newpred: bool,
    pub reduced_resolution: bool,
    pub scalable: bool,
}

impl Default for Vol {
    fn default() -> Vol {
        Vol {
            verid: 1,
            object_type: 1,
            par_width: 1,
            par_height: 1,
            low_delay: false,
            control_parameters: false,
            shape: 0,
            time_resolution: 0,
            time_increment_bits: 1,
            fixed_rate: false,
            fixed_increment: 0,
            width: 0,
            height: 0,
            interlaced: false,
            sprite: Sprite::None,
            warping_points: 0,
            quarter_sample: false,
            mpeg_quant: false,
            bits_per_pixel: 8,
            has_complexity: false,
            data_partitioned: false,
            reversible_vlc: false,
            newpred: false,
            reduced_resolution: false,
            scalable: false,
        }
    }
}

impl Vol {
    /// The first video object layer in `config` (a run of start-code headers), with the version a
    /// visual object header before it names.
    pub fn first_in(config: &[u8]) -> Option<Vol> {
        let mut verid = 1;
        for at in start_codes(config) {
            if at >= config.len() {
                continue;
            }
            let mut r = M4vBits::new(config, at + 1);
            match config[at] {
                0xB5 => {
                    if r.flag() {
                        verid = r.read(4);
                    }
                }
                0x20..=0x2F => return Vol::parse(&mut r, verid),
                _ => {}
            }
        }
        None
    }

    /// Parses a video_object_layer() whose start code `r` has just passed.
    pub fn parse(r: &mut M4vBits, visual_verid: i64) -> Option<Vol> {
        let mut v = Vol { verid: visual_verid, ..Default::default() };
        r.skip(1);
        v.object_type = r.read(8);
        if r.flag() {
            v.verid = r.read(4);
            r.skip(3);
        }
        match r.read(4) {
            2 => (v.par_width, v.par_height) = (12, 11),
            3 => (v.par_width, v.par_height) = (10, 11),
            4 => (v.par_width, v.par_height) = (16, 11),
            5 => (v.par_width, v.par_height) = (40, 33),
            15 => {
                v.par_width = r.read(8).max(1);
                v.par_height = r.read(8).max(1);
            }
            _ => {}
        }
        if r.flag() {
            v.control_parameters = true;
            r.skip(2);
            v.low_delay = r.flag();
            if r.flag() {
                r.skip(15 + 1 + 15 + 1 + 15 + 1 + 3 + 11 + 1 + 15 + 1);
            }
        }
        v.shape = r.read(2);
        if v.shape == 3 && v.verid != 1 {
            r.skip(4);
        }
        r.marker();
        v.time_resolution = r.read(16);
        r.marker();
        let mut bits = 1;
        while (1i64 << bits) < v.time_resolution {
            bits += 1;
        }
        v.time_increment_bits = bits;
        v.fixed_rate = r.flag();
        if v.fixed_rate {
            v.fixed_increment = r.read(bits);
        }
        if v.shape == 2 {
            return Some(v);
        }
        if v.shape == 0 {
            r.marker();
            v.width = r.read(13);
            r.marker();
            v.height = r.read(13);
            r.marker();
        }
        v.interlaced = r.flag();
        r.skip(1);
        v.sprite = match r.read(if v.verid == 1 { 1 } else { 2 }) {
            1 => Sprite::Static,
            2 => Sprite::Gmc,
            _ => Sprite::None,
        };
        if v.sprite != Sprite::None {
            if v.sprite != Sprite::Gmc {
                r.skip(13 + 1 + 13 + 1 + 13 + 1 + 13 + 1);
            }
            v.warping_points = r.read(6);
            r.skip(2);
            r.skip(1);
            if v.sprite != Sprite::Gmc {
                r.skip(1);
            }
        }
        if v.verid != 1 && v.shape != 0 {
            r.skip(1);
        }
        if r.flag() {
            r.skip(4);
            v.bits_per_pixel = r.read(4);
        }
        if v.shape == 3 {
            r.skip(3);
        }
        v.mpeg_quant = r.flag();
        if v.mpeg_quant {
            if r.flag() {
                skip_matrix(r);
            }
            if r.flag() {
                skip_matrix(r);
            }
            if v.shape == 3 {
                return None;
            }
        }
        if v.verid != 1 {
            v.quarter_sample = r.flag();
        }
        if !r.flag() {
            v.has_complexity = true;
            skip_complexity(r);
        }
        r.skip(1);
        v.data_partitioned = r.flag();
        if v.data_partitioned {
            v.reversible_vlc = r.flag();
        }
        if v.verid != 1 {
            v.newpred = r.flag();
            if v.newpred {
                r.skip(3);
            }
            v.reduced_resolution = r.flag();
        }
        v.scalable = r.flag();
        if r.overrun() { None } else { Some(v) }
    }
}

/// A quantiser matrix: up to 64 values, ended early by a 0.
fn skip_matrix(r: &mut M4vBits) {
    for _ in 0..64 {
        if r.read(8) == 0 {
            break;
        }
    }
}

/// define_vop_complexity_estimation_header(): read past.
fn skip_complexity(r: &mut M4vBits) {
    let method = r.read(2);
    if method < 2 {
        if !r.flag() {
            r.skip(6);
        }
        if !r.flag() {
            r.skip(4);
        }
        r.marker();
        if !r.flag() {
            r.skip(4);
        }
        if !r.flag() {
            r.skip(6);
        }
        r.marker();
        if method == 1 && !r.flag() {
            r.skip(2);
        }
    }
}
