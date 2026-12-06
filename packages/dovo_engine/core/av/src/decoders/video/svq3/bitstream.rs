//! MSB-first bitstream reader, interleaved Exp-Golomb decoding, `SEQH` extradata parser,
//! and watermark key derivation for `SVQ3`.

use dovo_base::compress::inflate::inflate_zlib;

const PRESET_DIMENSIONS: [(usize, usize); 7] = [
    (160, 120),
    (128, 96),
    (176, 144),
    (352, 288),
    (704, 576),
    (240, 180),
    (320, 240),
];

/// Bounds-checked MSB-first bitstream reader.
#[derive(Clone)]
pub(crate) struct Svq3BitReader<'a> {
    bytes: &'a [u8],
    pub(crate) bit_pos: usize,
    total_bits: usize,
}

impl<'a> Svq3BitReader<'a> {
    pub(crate) fn new(bytes: &'a [u8]) -> Self {
        Self {
            bytes,
            bit_pos: 0,
            total_bits: bytes.len().saturating_mul(8),
        }
    }

    pub(crate) fn with_bit_len(bytes: &'a [u8], total_bits: usize) -> Self {
        Self {
            bytes,
            bit_pos: 0,
            total_bits: total_bits.min(bytes.len().saturating_mul(8)),
        }
    }

    #[inline]
    pub(crate) fn bits_left(&self) -> usize {
        self.total_bits.saturating_sub(self.bit_pos)
    }

    #[inline]
    pub(crate) fn read_bit(&mut self) -> Option<u32> {
        if self.bit_pos >= self.total_bits {
            return None;
        }
        let byte_idx = self.bit_pos >> 3;
        let shift = 7 - (self.bit_pos & 7);
        self.bit_pos += 1;
        Some(((self.bytes[byte_idx] >> shift) & 1) as u32)
    }

    pub(crate) fn read_bits(&mut self, n: usize) -> Option<u32> {
        if n == 0 {
            return Some(0);
        }
        if n > 32 || self.bits_left() < n {
            return None;
        }
        let mut val = 0u32;
        for _ in 0..n {
            val = (val << 1) | self.read_bit()?;
        }
        Some(val)
    }

    /// Peeks `n` (`<= 32`) bits without advancing, zero-padding past the end.
    pub(crate) fn show_bits(&self, n: usize) -> u32 {
        if n == 0 || n > 32 {
            return 0;
        }
        let mut val = 0u32;
        for i in 0..n {
            let pos = self.bit_pos + i;
            let bit = if pos < self.total_bits {
                ((self.bytes[pos >> 3] >> (7 - (pos & 7))) & 1) as u32
            } else {
                0
            };
            val = (val << 1) | bit;
        }
        val
    }

    pub(crate) fn skip_bits(&mut self, n: usize) -> bool {
        if self.bits_left() < n {
            return false;
        }
        self.bit_pos += n;
        true
    }

    /// Skips variable-length `1 + 8-bit` extension chunks terminated by a `0` bit.
    pub(crate) fn skip_1stop_8data_bits(&mut self) -> bool {
        if self.bits_left() == 0 {
            return false;
        }
        loop {
            let Some(flag) = self.read_bit() else {
                return false;
            };
            if flag == 0 {
                return true;
            }
            if !self.skip_bits(8) || self.bits_left() == 0 {
                return false;
            }
        }
    }

    /// Reads an unsigned interleaved Exp-Golomb symbol.
    pub(crate) fn read_interleaved_ue(&mut self) -> Option<u32> {
        if self.read_bit()? == 1 {
            return Some(0);
        }
        let mut code = 1u32;
        for _ in 0..30 {
            let data = self.read_bit()?;
            code = (code << 1) | data;
            if self.read_bit()? == 1 {
                return Some(code - 1);
            }
        }
        None
    }

    /// Reads a signed interleaved Exp-Golomb symbol.
    pub(crate) fn read_interleaved_se(&mut self) -> Option<i32> {
        let k = self.read_interleaved_ue()?;
        if k > i32::MAX as u32 {
            return None;
        }
        if k & 1 == 1 {
            Some(((k + 1) >> 1) as i32)
        } else {
            Some(-((k >> 1) as i32))
        }
    }
}

/// The largest picture side: the sequence header codes sizes in 12 bits, so no stream is larger,
/// and a size taken from the container is held to the same limit.
pub(crate) const MAX_SIDE: usize = 4095;

/// Parsed `SEQH` sequence header from QuickTime `SMI ` extradata.
#[derive(Clone, Copy, Debug)]
pub(crate) struct SeqHeader {
    pub(crate) width: usize,
    pub(crate) height: usize,
    pub(crate) halfpel_flag: bool,
    pub(crate) thirdpel_flag: bool,
    pub(crate) low_delay: bool,
    pub(crate) has_watermark: bool,
    pub(crate) watermark_key: u32,
}

impl SeqHeader {
    /// Parses `SEQH` from `extra` if present, falling back to container dimensions otherwise.
    pub(crate) fn parse(extra: &[u8], fallback_w: usize, fallback_h: usize) -> Option<Self> {
        let mut out = Self {
            width: fallback_w,
            height: fallback_h,
            halfpel_flag: true,
            thirdpel_flag: true,
            low_delay: false,
            has_watermark: false,
            watermark_key: 0,
        };

        let valid = |w: usize, h: usize| (1..=MAX_SIDE).contains(&w) && (1..=MAX_SIDE).contains(&h);
        let Some(pos) = extra.windows(4).position(|w| w == b"SEQH") else {
            return valid(out.width, out.height).then_some(out);
        };
        if pos + 8 > extra.len() {
            return None;
        }
        let size = u32::from_be_bytes(extra[pos + 4..pos + 8].try_into().ok()?) as usize;
        if size > extra.len() - pos - 8 {
            return None;
        }
        let payload = &extra[pos + 8..pos + 8 + size];
        let mut gb = Svq3BitReader::new(payload);

        let size_code = gb.read_bits(3)? as usize;
        let (w, h) = if size_code < 7 {
            PRESET_DIMENSIONS[size_code]
        } else {
            (gb.read_bits(12)? as usize, gb.read_bits(12)? as usize)
        };
        if !valid(w, h) {
            return None;
        }
        out.width = w;
        out.height = h;
        out.halfpel_flag = gb.read_bit()? != 0;
        out.thirdpel_flag = gb.read_bit()? != 0;
        if !gb.skip_bits(4) {
            return None;
        }
        out.low_delay = gb.read_bit()? != 0;
        if !gb.skip_bits(1) || !gb.skip_1stop_8data_bits() {
            return None;
        }
        out.has_watermark = gb.read_bit()? != 0;
        if !out.has_watermark {
            return Some(out);
        }

        let wm_w = gb.read_interleaved_ue()? as usize;
        let wm_h = gb.read_interleaved_ue()? as usize;
        let _u1 = gb.read_interleaved_ue()?;
        let _u2 = gb.read_bits(8)?;
        let _u3 = gb.read_bits(2)?;
        let _u4 = gb.read_interleaved_ue()?;
        // The logo's sides are held to the picture's limit, which bounds what is inflated.
        if wm_w > MAX_SIDE || wm_h > MAX_SIDE {
            return None;
        }
        let wm_len = wm_w * wm_h * 4;
        if wm_len == 0 || gb.bits_left() == 0 {
            return None;
        }
        let offset = (gb.bit_pos + 7) >> 3;
        if offset >= payload.len() {
            return None;
        }
        let logo = inflate_zlib(&payload[offset..], wm_len.max(64 * 1024))?;
        let crc = crc16_ccitt_swapped(&logo);
        out.watermark_key = ((crc as u32) << 16) | (crc as u32);
        Some(out)
    }
}

/// Computes the 16-bit CCITT CRC (`0x1021`, zero initial value) and byte-swaps the result,
/// matching SVQ3 watermark slice header XOR key derivation.
pub(crate) fn crc16_ccitt_swapped(data: &[u8]) -> u16 {
    const TABLE: [u32; 256] = {
        let mut tbl = [0u32; 256];
        let mut i = 0usize;
        while i < 256 {
            let mut c = (i as u32) << 24;
            let mut j = 0;
            while j < 8 {
                if (c & 0x8000_0000) != 0 {
                    c = (c << 1) ^ (0x1021u32 << 16);
                } else {
                    c <<= 1;
                }
                j += 1;
            }
            tbl[i] = c.swap_bytes();
            i += 1;
        }
        tbl
    };

    let mut crc = 0u32;
    for &b in data {
        crc = TABLE[((crc as u8) ^ b) as usize] ^ (crc >> 8);
    }
    (crc as u16).swap_bytes()
}
