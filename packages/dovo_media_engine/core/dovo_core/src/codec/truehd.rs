//! Dolby TrueHD (and MLP) major sync header parsing used by container readers.

use super::bits::BitReader;

pub const TRUEHD_SYNC: u32 = 0xF872_6FBA;
pub const MLP_SYNC: u32 = 0xF872_6FBB;

/// MLP's 5-bit channel assignment counts in decoded channel order (`TrueHdMajorSync.mlpAssignments`).
const MLP_CHANNEL_COUNTS: [i64; 21] = [
    1, 2, 3, 4, 3, 4, 5, 3, 4, 5, 4, 5, 6, 4, 5, 4, 5, 6, 5, 5, 6,
];

/// Counts speakers in TrueHD's 13-bit channel arrangement bitmap (bits 1, 2, 7, 8, 11, 12 carry 1 speaker;
/// bits 0, 3, 4, 5, 6, 9, 10 carry 2 speakers).
fn arrangement_channels(arrangement: i64, bits: usize) -> i64 {
    const GROUP_COUNTS: [i64; 13] = [2, 1, 1, 2, 2, 2, 2, 1, 1, 2, 2, 1, 1];
    let mut n = 0;
    for (i, &c) in GROUP_COUNTS.iter().enumerate().take(bits) {
        if (arrangement & (1 << i)) != 0 {
            n += c;
        }
    }
    n
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TrueHdMajorSync {
    pub sample_rate: i64,
    pub rate_code: i64,
    pub channels_6: i64,
    pub channels_8: i64,
    pub substreams: i64,
    pub substream_info: i64,
    pub length: usize,
}

impl TrueHdMajorSync {
    pub fn best_channels(&self) -> i64 {
        if self.channels_8 == 0 { self.channels_6 } else { self.channels_8 }
    }

    fn rate(bits: i64) -> i64 {
        match bits {
            0..=2 => 48000 << bits,
            8..=10 => 44100 << (bits - 8),
            _ => 0,
        }
    }

    /// The major sync at `offset` in `data` (just after a 4-byte access unit header), or `None`.
    pub fn parse(data: &[u8], offset: usize) -> Option<TrueHdMajorSync> {
        if offset + 28 > data.len() {
            return None;
        }
        let mut b = BitReader::new(&data[offset..]);
        let word = b.read(32)? as u32;
        if word != TRUEHD_SYNC && word != MLP_SYNC {
            return None;
        }
        let rate_code: i64;
        let channels_6: i64;
        let mut channels_8 = 0i64;
        if word == TRUEHD_SYNC {
            rate_code = b.read(4)?;
            b.skip(4);
            b.skip(2);
            b.skip(2);
            channels_6 = arrangement_channels(b.read(5)?, 5);
            b.skip(2);
            channels_8 = arrangement_channels(b.read(13)?, 13);
        } else {
            b.skip(8);
            rate_code = b.read(4)?;
            let rate2 = b.read(4)?;
            if rate2 != rate_code && rate2 != 15 {
                return None;
            }
            b.skip(11);
            let assignment = b.read(5)? as usize;
            channels_6 = *MLP_CHANNEL_COUNTS.get(assignment)?;
        }
        let rate = Self::rate(rate_code);
        if b.read(16)? != 0xB752 || rate <= 0 {
            return None;
        }
        b.skip(16); // flags
        b.skip(16); // reserved
        b.skip(1); // variable rate
        b.skip(15); // peak data rate
        let substreams = b.read(4)?;
        b.skip(2); // reserved
        b.skip(2); // extended substream info
        let substream_info = b.read(8)?;
        let has_extension = (data[offset + 25] & 1) == 1;
        let extensions = (data[offset + 26] >> 4) as usize;
        let length = 28 + if word == TRUEHD_SYNC && has_extension { 2 + extensions * 2 } else { 0 };
        if offset + length > data.len() {
            return None;
        }
        Some(TrueHdMajorSync {
            sample_rate: rate,
            rate_code,
            channels_6,
            channels_8,
            substreams: substreams.max(1),
            substream_info,
            length,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_truehd_major_sync() {
        // 48 kHz, 8-ch 7.1 (L/R + C + LFE + Ls/Rs + Lrs/Rrs -> 8), 28-byte major sync.
        let mut buf = vec![0u8; 32];
        // offset 4: F8 72 6F BA
        buf[4..8].copy_from_slice(&TRUEHD_SYNC.to_be_bytes());
        // rate=0 (bits 0..4), reserved=0, mod=0, ch6 (bits 12..17): say 0b01111 = 6ch, mod=0, ch8 = 0b000_0001001111
        // Place ch8 bit at bytes 9..11:
        buf[8] = 0x00;
        // bit 44..49 (ch6 = 0b01111): bits 12..17 of sync -> buf[9] high nibble 0b1111? Exact bit math:
        // bits 0..32 = sync; bits 32..36 = rate (0); 36..40 = res (0); 40..42 = mod2; 42..44 = mod6; 44..49 = ch6 (5 bits); 49..51 = mod8; 51..64 = ch8 (13 bits)
        // buf[9]: bits 40..48 -> ch6 top 4 bits at low 4 bits of buf[9]
        // buf[10]: bit 48 (msb), bits 49..51, ch8 top 5 bits (bits 51..56)
        // buf[11]: ch8 low 8 bits (bits 56..64)
        let ch6 = 0b01111u8; // 2+1+1+2 = 6ch
        let ch8 = 0b0_0000_0100_1111u16; // 2+1+1+2 + 2 = 8ch (bits 0,1,2,3,6)
        buf[9] = ch6 >> 1;
        buf[10] = ((ch6 & 1) << 7) | ((ch8 >> 8) as u8 & 0x1F);
        buf[11] = (ch8 & 0xFF) as u8;
        buf[12] = 0xB7;
        buf[13] = 0x52;
        buf[20] = 3 << 4; // substreams = 3 (byte 16 of major sync, offset 4 + 16 = 20)
        let sync = TrueHdMajorSync::parse(&buf, 4).unwrap();
        assert_eq!(sync.sample_rate, 48000);
        assert_eq!(sync.channels_6, 6);
        assert_eq!(sync.channels_8, 8);
        assert_eq!(sync.best_channels(), 8);
        assert_eq!(sync.substreams, 3);
        assert_eq!(sync.length, 28);
    }
}
