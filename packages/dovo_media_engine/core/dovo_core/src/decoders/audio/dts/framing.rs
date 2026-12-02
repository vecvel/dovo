//! DTS core frame header (ETSI TS 102 114 §5.3.1), speaker masks, and CRC-16/CCITT.

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::speakers::speaker;

/// The core frame header (ETSI TS 102 114 §5.3.1).
#[derive(Clone, Debug)]
pub struct DtsCoreHeader {
    /// 32-sample blocks in the frame (NBLKS + 1).
    pub blocks: usize,
    /// Bytes in the core frame (FSIZE + 1).
    pub frame_size: usize,
    /// AMODE: the channel arrangement of the main channels.
    pub amode: usize,
    pub sample_rate: u32,
    /// RATE: the transmission bit rate index.
    pub rate_index: usize,
    pub lfe: bool,
    pub crc_present: bool,
    /// An extension in the core (XCH, X96, XXCH; EXT_AUDIO_ID).
    pub extension_id: Option<usize>,
    /// TIMEF / AUXF: a time code stamp or auxiliary data follows the audio data.
    pub time_stamp: bool,
    pub auxiliary: bool,
    /// HFLAG: the ADPCM predictors carry their history over from the previous frame.
    pub predictor_history: bool,
    /// The extended surround (ES) mastering flag (odd PCMR): an XCH channel is folded into the
    /// surrounds.
    pub extended_surround: bool,
    /// PCMR: the source PCM resolution (16, 20 or 24 bits).
    pub source_bits: usize,
    /// LFF: 0 no LFE, 1 LFE decimated 128x, 2 decimated 64x.
    pub lfe_flag: usize,
    /// DYNF: each subframe carries a dynamic range coefficient.
    pub dynamic_range: bool,
    /// ASPF: a DSYNC word ends every subsubframe, not only every subframe.
    pub sync_every_subsubframe: bool,
    /// FILTS: the perfect-reconstruction QMF.
    pub perfect_filter: bool,
    /// SUMF / SUMS: the front or surround pairs are sum/difference coded.
    pub front_sum_difference: bool,
    pub surround_sum_difference: bool,
    /// Where the primary audio coding header starts, in bits.
    pub header_bits: usize,
}

impl DtsCoreHeader {
    pub const SYNC: u32 = 0x7FFE_8001;

    /// Main channels per AMODE (ETSI TS 102 114 table 5-4).
    pub const AMODE_CHANNELS: [usize; 16] = [1, 2, 2, 2, 2, 3, 3, 4, 4, 5, 6, 6, 6, 7, 8, 8];

    const RATES: [u32; 16] = [
        0, 8000, 16000, 32000, 0, 0, 11025, 22050, 44100, 0, 0, 12000, 24000, 48000, 0, 0,
    ];
    const RESOLUTIONS: [usize; 8] = [16, 16, 20, 20, 0, 24, 24, 0];

    pub fn samples(&self) -> usize {
        self.blocks * 32
    }

    /// The speakers of `amode` (with the LFE last when present), in the core's channel order.
    pub fn speakers(amode: usize, lfe: bool) -> Option<Vec<u32>> {
        let mut main: Vec<u32> = match amode {
            0 => vec![speaker::CENTER],
            1..=4 => vec![speaker::LEFT, speaker::RIGHT],
            5 => vec![speaker::CENTER, speaker::LEFT, speaker::RIGHT],
            6 => vec![speaker::LEFT, speaker::RIGHT, speaker::CENTER_SURROUND],
            7 => vec![speaker::CENTER, speaker::LEFT, speaker::RIGHT, speaker::CENTER_SURROUND],
            8 => vec![
                speaker::LEFT,
                speaker::RIGHT,
                speaker::LEFT_SURROUND,
                speaker::RIGHT_SURROUND,
            ],
            9 => vec![
                speaker::CENTER,
                speaker::LEFT,
                speaker::RIGHT,
                speaker::LEFT_SURROUND,
                speaker::RIGHT_SURROUND,
            ],
            _ => return None,
        };
        if lfe {
            main.push(speaker::LFE);
        }
        Some(main)
    }

    /// The header at the start of `data`, or `None` when there is no valid core frame there.
    pub fn parse(data: &[u8]) -> Option<Self> {
        if data.len() < 16 {
            return None;
        }
        let mut b = MsbBits::new(data);
        if b.read(32) != Self::SYNC {
            return None;
        }
        b.skip(1); // FTYPE
        b.skip(5); // SHORT
        let cpf = b.bit();
        let nblks = b.int(7);
        let fsize = b.int(14);
        let amode = b.int(6);
        let sfreq = b.int(4);
        let rate = b.int(5);
        b.skip(1); // fixed bit
        let dynf = b.bit();
        let timef = b.bit();
        let auxf = b.bit();
        b.skip(1); // HDCD
        let ext_id = b.int(3);
        let ext = b.bit();
        let aspf = b.bit();
        let lff = b.int(2);
        let hflag = b.bit();
        if cpf {
            b.skip(16); // HCRC
        }
        let filts = b.bit();
        b.skip(4); // VERNUM
        b.skip(2); // CHIST
        let pcmr = b.int(3);
        let sumf = b.bit();
        let sums = b.bit();
        b.skip(4); // DIALNORM
        if nblks < 5
            || fsize < 95
            || sfreq >= Self::RATES.len()
            || Self::RATES[sfreq] == 0
            || amode >= Self::AMODE_CHANNELS.len()
        {
            return None;
        }
        Some(Self {
            blocks: nblks + 1,
            frame_size: fsize + 1,
            amode,
            sample_rate: Self::RATES[sfreq],
            rate_index: rate,
            lfe: lff == 1 || lff == 2,
            crc_present: cpf,
            extension_id: if ext { Some(ext_id) } else { None },
            time_stamp: timef,
            auxiliary: auxf,
            predictor_history: hflag,
            extended_surround: (pcmr & 1) == 1,
            source_bits: Self::RESOLUTIONS[pcmr],
            lfe_flag: if lff == 3 { 0 } else { lff },
            dynamic_range: dynf,
            sync_every_subsubframe: aspf,
            perfect_filter: filts,
            front_sum_difference: sumf,
            surround_sum_difference: sums,
            header_bits: b.position,
        })
    }
}

/// DTS speaker positions: bit n of an ETSI TS 102 114 table 6-22 / 7-10 speaker mask.
pub mod dts_speaker_mask {
    use super::speaker;

    pub const CENTER: usize = 0;
    pub const LEFT: usize = 1;
    pub const RIGHT: usize = 2;
    pub const LEFT_SURROUND: usize = 3;
    pub const RIGHT_SURROUND: usize = 4;
    pub const LFE: usize = 5;
    pub const CENTER_SURROUND: usize = 6;
    pub const LEFT_REAR: usize = 7;
    pub const RIGHT_REAR: usize = 8;
    pub const LEFT_SIDE: usize = 9;
    pub const RIGHT_SIDE: usize = 10;
    pub const LEFT_HEIGHT: usize = 13;
    pub const RIGHT_HEIGHT: usize = 15;
    pub const LEFT_REAR_HEIGHT: usize = 23;
    pub const RIGHT_REAR_HEIGHT: usize = 24;

    /// Speaker positions of the core's main channels by AMODE (0..=9), in coding order.
    pub fn core(amode: usize) -> &'static [usize] {
        match amode {
            0 => &[0],
            1..=4 => &[1, 2],
            5 => &[0, 1, 2],
            6 => &[1, 2, 6],
            7 => &[0, 1, 2, 6],
            8 => &[1, 2, 3, 4],
            9 => &[0, 1, 2, 3, 4],
            _ => &[],
        }
    }

    /// The mask of AMODE `amode`'s main channels.
    pub fn core_mask(amode: usize) -> usize {
        core(amode).iter().fold(0usize, |m, &b| m | (1usize << b))
    }

    /// The output speaker of position `bit` (`None` for positions the output has no speaker for).
    pub fn speaker_for_bit(bit: usize) -> Option<u32> {
        match bit {
            0 => Some(speaker::CENTER),
            1 => Some(speaker::LEFT),
            2 => Some(speaker::RIGHT),
            3 => Some(speaker::LEFT_SURROUND),
            4 => Some(speaker::RIGHT_SURROUND),
            5 => Some(speaker::LFE),
            6 => Some(speaker::CENTER_SURROUND),
            7 => Some(speaker::REAR_SURROUND_LEFT),
            8 => Some(speaker::REAR_SURROUND_RIGHT),
            9 => Some(speaker::LEFT_SURROUND_DIRECT),
            10 => Some(speaker::RIGHT_SURROUND_DIRECT),
            11 => Some(speaker::LEFT_CENTER),
            12 => Some(speaker::RIGHT_CENTER),
            13 => Some(speaker::VERTICAL_HEIGHT_LEFT),
            14 => Some(speaker::VERTICAL_HEIGHT_CENTER),
            15 => Some(speaker::VERTICAL_HEIGHT_RIGHT),
            16 => Some(speaker::LFE2),
            17 => Some(speaker::LEFT_WIDE),
            18 => Some(speaker::RIGHT_WIDE),
            19 => Some(speaker::TOP_CENTER_SURROUND),
            22 => Some(speaker::TOP_BACK_CENTER),
            23 => Some(speaker::TOP_BACK_LEFT),
            24 => Some(speaker::TOP_BACK_RIGHT),
            _ => None,
        }
    }

    /// The positions of `mask` that have an output speaker, lowest bit first (the output order).
    pub fn positions(mask: usize) -> Vec<usize> {
        (0..32)
            .filter(|&b| ((mask >> b) & 1) == 1 && speaker_for_bit(b).is_some())
            .collect()
    }

    /// The output speakers of `mask`'s positions, lowest bit first, placed as the reference
    /// decoders place them: the side pair (Lss / Rss) is the surround pair of a layout without
    /// Ls / Rs; in the 7.1 (and 7.0) wide layout, surround and wide pairs beside the front three
    /// and LFE only, the wide pair sits at the sides and the surround pair behind.
    pub fn speakers(mask: usize) -> Vec<u32> {
        const SURROUND: usize = 1 << LEFT_SURROUND | 1 << RIGHT_SURROUND;
        const WIDE_LAYOUT: usize = 1 << LEFT | 1 << RIGHT | SURROUND | 1 << 17 | 1 << 18;
        let wide = mask & WIDE_LAYOUT == WIDE_LAYOUT && mask & !(WIDE_LAYOUT | 1 << CENTER | 1 << LFE) == 0;
        let sides_surround = mask & SURROUND == 0;
        positions(mask)
            .into_iter()
            .filter_map(|bit| match bit {
                LEFT_SURROUND if wide => Some(speaker::REAR_SURROUND_LEFT),
                RIGHT_SURROUND if wide => Some(speaker::REAR_SURROUND_RIGHT),
                17 if wide => Some(speaker::LEFT_SURROUND),
                18 if wide => Some(speaker::RIGHT_SURROUND),
                LEFT_SIDE if sides_surround => Some(speaker::LEFT_SURROUND),
                RIGHT_SIDE if sides_surround => Some(speaker::RIGHT_SURROUND),
                _ => speaker_for_bit(bit),
            })
            .collect()
    }
}

/// The CRC16 of DTS headers (CCITT polynomial, initial value 0xFFFF).
pub mod dts_crc {
    const TABLE: [u16; 256] = {
        let mut t = [0u16; 256];
        let mut i = 0;
        while i < 256 {
            let mut c = (i as u16) << 8;
            let mut b = 0;
            while b < 8 {
                c = if (c & 0x8000) != 0 {
                    (c << 1) ^ 0x1021
                } else {
                    c << 1
                };
                b += 1;
            }
            t[i] = c;
            i += 1;
        }
        t
    };

    /// Whether bytes `[from, to)` of `bytes`, which end with their CRC16, check out.
    pub fn valid(bytes: &[u8], from: usize, to: usize) -> bool {
        if from > to || to > bytes.len() {
            return false;
        }
        let mut crc: u16 = 0xFFFF;
        for &byte in &bytes[from..to] {
            let idx = ((crc >> 8) as u8 ^ byte) as usize;
            crc = (crc << 8) ^ TABLE[idx];
        }
        crc == 0
    }

    /// `valid` over a bit range that must sit on byte boundaries.
    pub fn valid_bits(bytes: &[u8], from_bit: usize, to_bit: usize) -> bool {
        (from_bit & 7) == 0 && (to_bit & 7) == 0 && valid(bytes, from_bit >> 3, to_bit >> 3)
    }
}
