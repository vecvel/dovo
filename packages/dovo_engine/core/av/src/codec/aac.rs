//! AAC AudioSpecificConfig fields (ISO/IEC 14496-3 §1.6.2.1).

use super::bits::BitReader;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AscInfo {
    pub object_type: i64,
    pub sample_rate: i64,
    pub channels: i64,
}

pub const RATES: [i64; 13] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];

/// The object type, sample rate and channel count an AudioSpecificConfig names first.
pub fn asc_info(asc: &[u8]) -> Option<AscInfo> {
    let mut bits = BitReader::new(asc);
    let mut object_type = bits.read(5)?;
    if object_type == 31 {
        object_type = 32 + bits.read(6).unwrap_or(0);
    }
    let index = bits.read(4)?;
    let rate = if index == 15 {
        bits.read(24)?
    } else {
        if index as usize >= RATES.len() {
            return None;
        }
        RATES[index as usize]
    };
    let config = bits.read(4).unwrap_or(0);
    let mut channels = if config == 7 { 8 } else { config };
    // Channel configuration 0: a program config element after the GA specific config counts them.
    if config == 0 && [1, 2, 3, 4, 6, 7].contains(&object_type) {
        let _ = bits.read(1);
        if bits.read(1) == Some(1) {
            let _ = bits.read(14);
        }
        let _ = bits.read(1);
        channels = pce_channels(&mut bits).unwrap_or(0);
    }
    Some(AscInfo { object_type, sample_rate: rate, channels })
}

/// The channels of a program config element (ISO/IEC 14496-3 4.4.1.1).
fn pce_channels(bits: &mut BitReader) -> Option<i64> {
    bits.read(4)?;
    bits.read(2)?;
    bits.read(4)?;
    let front = bits.read(4)?;
    let side = bits.read(4)?;
    let back = bits.read(4)?;
    let lfe = bits.read(2)?;
    bits.read(3)?;
    bits.read(4)?;
    if bits.read(1) == Some(1) {
        let _ = bits.read(4);
    }
    if bits.read(1) == Some(1) {
        let _ = bits.read(4);
    }
    if bits.read(1) == Some(1) {
        let _ = bits.read(3);
    }
    let mut count = lfe;
    for _ in 0..(front + side + back) {
        let pair = bits.read(1)?;
        bits.read(4)?;
        count += if pair == 1 { 2 } else { 1 };
    }
    (count > 0).then_some(count)
}
