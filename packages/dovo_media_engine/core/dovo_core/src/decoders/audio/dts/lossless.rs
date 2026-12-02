//! DTS-HD Master Audio lossless (XLL) decoder (ETSI TS 102 114 V1.6.1 §8), peak bit rate
//! smoothing buffer (§7.5.3), and DTS-UHD XLL audio chunks (ETSI TS 103 491).

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::dts::core::fixed;
use crate::decoders::audio::dts::framing::{dts_crc, dts_speaker_mask};
use crate::decoders::audio::dts::substream::LosslessComponent;
use crate::decoders::audio::dts::tables;
use crate::decoders::audio::dts::uhd_metadata::bits_align;

/// LAR index -> reflection coefficient (Q16), §8.5.4 (shared with the DTS-UHD LFE predictor).
pub const REFLECTION_TABLE: [i32; 128] = [
    0, 3070, 5110, 7140, 9156, 11154, 13132, 15085, 17010, 18904, 20764, 22588, 24373, 26117, 27818, 29474,
    31085, 32648, 34164, 35631, 37049, 38418, 39738, 41008, 42230, 43404, 44530, 45609, 46642, 47630, 48575,
    49477, 50337, 51157, 51937, 52681, 53387, 54059, 54697, 55302, 55876, 56421, 56937, 57426, 57888, 58326,
    58741, 59132, 59502, 59852, 60182, 60494, 60789, 61066, 61328, 61576, 61809, 62029, 62236, 62431, 62615,
    62788, 62951, 63105, 63250, 63386, 63514, 63635, 63749, 63855, 63956, 64051, 64140, 64224, 64302, 64376,
    64446, 64512, 64573, 64631, 64686, 64737, 64785, 64830, 64873, 64913, 64950, 64986, 65019, 65050, 65079,
    65107, 65133, 65157, 65180, 65202, 65222, 65241, 65259, 65275, 65291, 65306, 65320, 65333, 65345, 65357,
    65368, 65378, 65387, 65396, 65405, 65413, 65420, 65427, 65434, 65440, 65446, 65451, 65456, 65461, 65466,
    65470, 65474, 65478, 65481, 65485, 65488, 65491,
];

#[derive(Clone, Debug)]
pub struct DtsLosslessBand {
    pub msb: Vec<Vec<i32>>,
    pub lsb: Vec<Vec<i32>>,
    pub lsb_bits: Vec<usize>,
    pub width_adjust: Vec<usize>,
    pub downmix_embedded: bool,
}

#[derive(Clone, Debug)]
pub struct DtsLosslessChannelSet {
    pub positions: Vec<isize>,
    pub residual: Vec<bool>,
    pub bands: Vec<DtsLosslessBand>,
    pub history: Vec<Vec<Vec<i32>>>,
    pub sample_rate: usize,
    pub pcm_bits: usize,
    pub storage_bits: usize,
    pub primary: bool,
    pub hierarchical: bool,
    pub downmix_embedded: bool,
    pub hierarchy_offset: usize,
    pub downmix_scale: Vec<i32>,
    pub downmix_inverse: Vec<i32>,
    pub downmix_coefficients: Vec<i32>,
    pub fixed_lsb_width: usize,
}

impl DtsLosslessChannelSet {
    pub const HISTORY_LENGTH: usize = 8;

    #[inline]
    pub fn channel_count(&self) -> usize {
        self.positions.len()
    }

    #[inline]
    pub fn is_hierarchical_downmix(&self) -> bool {
        !self.primary && self.downmix_embedded && self.hierarchical
    }

    pub fn lsb_width(&self, band: usize, channel: usize) -> usize {
        if self.fixed_lsb_width > 0 {
            return self.fixed_lsb_width;
        }
        let bits = self.bands[band].lsb_bits[channel];
        let adjust = self.bands[band].width_adjust[channel];
        if bits > 0 && adjust > 0 {
            bits + adjust - 1
        } else {
            bits + adjust
        }
    }

    pub fn assemble(&mut self, band: usize) {
        let ch_count = self.channel_count();
        for ch in 0..ch_count {
            let shift = self.lsb_width(band, ch);
            if shift == 0 {
                continue;
            }
            let adjust = self.bands[band].width_adjust[ch] as u32;
            let with_lsb = self.bands[band].lsb_bits[ch] > 0;
            let shift_u = shift as u32;
            let b = &mut self.bands[band];
            let lsb = &b.lsb[ch];
            let msb = &mut b.msb[ch];
            for n in 0..msb.len() {
                msb[n] = if with_lsb {
                    msb[n].wrapping_shl(shift_u).wrapping_add(lsb[n].wrapping_shl(adjust))
                } else {
                    msb[n].wrapping_shl(shift_u)
                };
            }
        }
    }

    pub fn clear(&mut self) {
        let ch_count = self.channel_count();
        for b in &mut self.bands {
            for ch in 0..ch_count {
                b.msb[ch].fill(0);
                b.lsb[ch].fill(0);
                b.lsb_bits[ch] = 0;
                b.width_adjust[ch] = 0;
            }
        }
        for pair in &mut self.history {
            for ch in pair {
                ch.fill(0);
            }
        }
    }

    pub fn assemble_frequency_bands(&mut self, carry: &mut Vec<Vec<i32>>) {
        if self.bands.len() <= 1 {
            return;
        }
        let ch_count = self.channel_count();
        let four = self.bands.len() >= 4;
        if four && carry.len() != ch_count {
            *carry = vec![vec![0i32; Self::HISTORY_LENGTH]; ch_count];
        }
        if four && self.history.len() > 1 {
            for (ch, carry_ch) in carry.iter_mut().enumerate().take(ch_count) {
                let low = Self::lattice(
                    &self.history[0][ch],
                    &self.bands[0].msb[ch],
                    &self.bands[1].msb[ch],
                );
                let high = Self::lattice(
                    &self.history[1][ch],
                    &self.bands[2].msb[ch],
                    &self.bands[3].msb[ch],
                );
                self.bands[0].msb[ch] = Self::lattice(carry_ch, &low, &high);
                let start = low.len().saturating_sub(Self::HISTORY_LENGTH);
                carry_ch.clear();
                carry_ch.extend_from_slice(&low[start..]);
            }
        } else {
            for (ch, hist0) in self.history[0].iter().enumerate().take(ch_count) {
                self.bands[0].msb[ch] =
                    Self::lattice(hist0, &self.bands[0].msb[ch], &self.bands[1].msb[ch]);
            }
        }
        self.bands.truncate(1);
    }

    pub fn lattice(history: &[i32], low_band: &[i32], high_band: &[i32]) -> Vec<i32> {
        let c = &tables::XLL_BAND_ASSEMBLY;
        let lead = Self::HISTORY_LENGTH;
        let mut low = Vec::with_capacity(lead + low_band.len());
        low.extend_from_slice(history);
        low.extend_from_slice(low_band);
        let mut high = high_band.to_vec();
        let n = high.len().min(low_band.len());
        let mut out = vec![0i32; 2 * n];

        let lift = |dst: &mut [i32], src: &[i32], k: i32, bits: usize| {
            for i in 0..n {
                dst[i] = dst[i].wrapping_sub(fixed::mul(src[i], k, bits));
            }
        };

        lift(&mut low[lead..lead + n], &high[..n], c[0], 22);
        lift(&mut high[..n], &low[lead..lead + n], c[1], 22);
        lift(&mut low[lead..lead + n], &high[..n], c[2], 22);
        lift(&mut high[..n], &low[lead..lead + n], c[3], 22);
        for i in 0..8 {
            let off = lead - i;
            lift(&mut low[off..off + n], &high[..n], c[i + 4], 23);
            lift(&mut high[..n], &low[off..off + n], c[i + 12], 23);
            lift(&mut low[off..off + n], &high[..n], c[i + 4], 23);
        }
        for i in 0..n {
            out[2 * i] = high[i];
            out[2 * i + 1] = low[lead + i - 7];
        }
        out
    }
}

#[derive(Clone, Debug)]
pub struct DtsLosslessFrame {
    pub sets: Vec<DtsLosslessChannelSet>,
    pub heights: Option<DtsLosslessChannelSet>,
    pub heights_present: bool,
    pub scalable_lsbs: bool,
    pub size: usize,
}

#[derive(Clone, Default)]
struct BandParams {
    decorrelation: bool,
    order: Vec<usize>,
    pair_coefficients: Vec<isize>,
    adaptive_order: Vec<usize>,
    highest_order: usize,
    fixed_order: Vec<usize>,
    reflection_indexes: Vec<Vec<isize>>,
    downmix_embedded: bool,
    lsb_size: usize,
    scalable_lsbs: Vec<usize>,
    width_adjust: Vec<usize>,
}

#[derive(Clone)]
struct ChannelSetParams {
    channels: usize,
    residual_mask: usize,
    bit_resolution: usize,
    bit_width: usize,
    sample_rate: usize,
    skip: bool,
    primary: bool,
    hierarchical: bool,
    downmix_embedded: bool,
    downmix_type: Option<usize>,
    hierarchy_offset: usize,
    downmix_scale: Vec<i32>,
    downmix_inverse: Vec<i32>,
    downmix_coefficients: Vec<i32>,
    positions: Vec<isize>,
    band_count: usize,
    abit_bits: usize,
    bands: Vec<BandParams>,
}

impl Default for ChannelSetParams {
    fn default() -> Self {
        Self {
            channels: 0,
            residual_mask: 0,
            bit_resolution: 24,
            bit_width: 24,
            sample_rate: 48000,
            skip: false,
            primary: true,
            hierarchical: true,
            downmix_embedded: false,
            downmix_type: None,
            hierarchy_offset: 0,
            downmix_scale: Vec::new(),
            downmix_inverse: Vec::new(),
            downmix_coefficients: Vec::new(),
            positions: Vec::new(),
            band_count: 1,
            abit_bits: 5,
            bands: Vec::new(),
        }
    }
}

#[derive(Clone, Default)]
struct CodingState {
    segment_type: usize,
    rice: Vec<bool>,
    aux_bits: Vec<usize>,
    abit0: Vec<usize>,
    abit: Vec<usize>,
}

#[derive(Clone, Copy)]
pub(crate) struct XllLayout {
    pub segments: usize,
    pub segment_samples: usize,
    pub segment_bits: usize,
    pub size_bits: usize,
    pub band_crc: usize,
    pub scalable_lsbs: bool,
    pub mask_bits: usize,
    pub fixed_lsb_width: usize,
    pub set_count: usize,
    pub frame_end: usize,
}

impl Default for XllLayout {
    fn default() -> Self {
        Self {
            segments: 1,
            segment_samples: 1,
            segment_bits: 0,
            size_bits: 1,
            band_crc: 0,
            scalable_lsbs: false,
            mask_bits: 1,
            fixed_lsb_width: 0,
            set_count: 1,
            frame_end: 0,
        }
    }
}

impl XllLayout {
    #[inline]
    pub fn frame_samples(&self) -> usize {
        self.segments * self.segment_samples
    }
}

#[derive(Clone, Copy)]
pub struct DtsUhdXllHeader {
    layout: XllLayout,
}

impl DtsUhdXllHeader {
    pub fn frame_samples(&self) -> usize {
        self.layout.frame_samples()
    }
}

#[derive(Default)]
pub struct DtsLosslessDecoder;

impl DtsLosslessDecoder {
    pub const SYNC: u32 = 0x41A2_9547;
    const HEIGHTS_SYNC: u32 = 0x0200_0850;
    const HEIGHTS_HEADER_BYTES: usize = 22;

    const RATES: [usize; 16] = [
        8000, 16000, 32000, 64000, 128000, 22050, 44100, 88200, 176400, 352800, 12000, 24000,
        48000, 96000, 192000, 384000,
    ];

    pub fn new() -> Self {
        Self
    }

    pub fn decode(
        &self,
        bytes: &[u8],
        offset: usize,
        limit: usize,
        one_to_one: bool,
    ) -> Option<DtsLosslessFrame> {
        if offset >= bytes.len() {
            return None;
        }
        let mut b = MsbBits::with_bounds(bytes, None, offset * 8);
        if b.read(32) != Self::SYNC {
            return None;
        }
        let version = b.int(4) + 1;
        if version > 1 {
            return None;
        }
        let header_size = b.int(8) + 1;
        let frame_size_bits = b.int(5) + 1;
        let frame_size = b.int(frame_size_bits) + 1;
        if frame_size > limit
            || offset + frame_size > bytes.len()
            || header_size > frame_size
            || !dts_crc::valid(bytes, offset + 4, offset + header_size)
        {
            return None;
        }
        let mut layout = XllLayout {
            set_count: b.int(4) + 1,
            segments: 1usize << b.int(4),
            segment_bits: b.int(4),
            ..Default::default()
        };
        layout.segment_samples = 1usize << layout.segment_bits;
        layout.size_bits = b.int(5) + 1;
        layout.band_crc = b.int(2);
        layout.scalable_lsbs = b.bit();
        layout.mask_bits = b.int(5) + 1;
        layout.fixed_lsb_width = if layout.scalable_lsbs { b.int(4) } else { 0 };
        layout.frame_end = (offset + frame_size) * 8;
        if layout.segment_bits == 0
            || layout.segment_samples > 512
            || layout.frame_samples() > 65536
        {
            return None;
        }
        b.seek_to_bit((offset + header_size) * 8);

        let mut sets = Vec::with_capacity(layout.set_count);
        let mut hierarchy_channels = 0usize;
        for _ in 0..layout.set_count {
            let start = b.position;
            let (set, size) =
                Self::parse_channel_set(&mut b, layout, hierarchy_channels, one_to_one, false)?;
            if !dts_crc::valid_bits(bytes, start, start + size * 8) {
                return None;
            }
            if set.hierarchical {
                hierarchy_channels += set.channels;
            }
            sets.push(set);
            b.seek_to_bit(start + size * 8);
        }

        for k in (1..layout.set_count).rev() {
            if Self::is_hierarchical_downmix(&sets[k])
                && sets[k].hierarchical
                && let Some(o) = ((k + 1)..layout.set_count)
                    .find(|&idx| Self::is_hierarchical_downmix(&sets[idx]))
            {
                let upper = sets[o].clone();
                Self::prescale(&mut sets[k], &upper);
            }
        }

        let band_count = sets.iter().map(|s| s.band_count).max().unwrap_or(1);
        let navi = b.position;
        let mut sizes = vec![0usize; band_count * layout.segments * layout.set_count];
        for band in 0..band_count {
            for seg in 0..layout.segments {
                for k in 0..layout.set_count {
                    if sets[k].band_count > band {
                        sizes[(band * layout.segments + seg) * layout.set_count + k] =
                            b.int(layout.size_bits) + 1;
                    }
                }
            }
        }
        bits_align(&mut b);
        b.skip(16);
        if !dts_crc::valid_bits(bytes, navi, b.position) {
            return None;
        }

        let mut out: Vec<DtsLosslessChannelSet> = sets
            .iter()
            .map(|set| DtsLosslessChannelSet {
                positions: set.positions.clone(),
                residual: (0..set.channels)
                    .map(|c| ((set.residual_mask >> c) & 1) == 0)
                    .collect(),
                bands: (0..set.band_count)
                    .map(|band| Self::empty_band(set, band, layout.frame_samples()))
                    .collect(),
                history: vec![
                    vec![vec![0i32; DtsLosslessChannelSet::HISTORY_LENGTH]; set.channels];
                    set.band_count / 2
                ],
                sample_rate: set.sample_rate / set.band_count,
                pcm_bits: set.bit_resolution,
                storage_bits: set.bit_width,
                primary: set.primary,
                hierarchical: set.hierarchical,
                downmix_embedded: set.downmix_embedded,
                hierarchy_offset: set.hierarchy_offset,
                downmix_scale: set.downmix_scale.clone(),
                downmix_inverse: set.downmix_inverse.clone(),
                downmix_coefficients: set.downmix_coefficients.clone(),
                fixed_lsb_width: layout.fixed_lsb_width,
            })
            .collect();

        let mut coding = vec![CodingState::default(); layout.set_count];
        let mut cursor = b.position;
        for band in 0..band_count {
            for seg in 0..layout.segments {
                for k in 0..layout.set_count {
                    if sets[k].band_count <= band {
                        continue;
                    }
                    let start = cursor;
                    cursor += sizes[(band * layout.segments + seg) * layout.set_count + k] * 8;
                    if cursor > layout.frame_end {
                        return None;
                    }
                    if sets[k].skip {
                        continue;
                    }
                    b.seek_to_bit(start);
                    if !Self::decode_segment(
                        &mut b,
                        &sets[k],
                        band,
                        seg,
                        cursor,
                        layout,
                        &mut coding[k],
                        &mut out[k],
                    ) {
                        Self::clear_segment(&mut out[k], band, seg, layout.segment_samples);
                    }
                }
            }
        }

        for k in 0..layout.set_count {
            for band in 0..out[k].bands.len() {
                Self::reconstruct(&mut out[k].bands[band].msb, &sets[k].bands[band]);
            }
        }

        let mut heights = None;
        let mut heights_present = false;
        let aligned = (cursor - offset * 8 + 31) & !31;
        if layout.frame_end > offset * 8 + aligned {
            b.seek_to_bit(offset * 8 + aligned);
            if b.peek(32) == Self::HEIGHTS_SYNC {
                heights_present = true;
                if band_count == 1 {
                    heights = Self::decode_heights(&mut b, layout, one_to_one);
                }
            }
        }

        let kept_sets: Vec<DtsLosslessChannelSet> = sets
            .into_iter()
            .zip(out)
            .filter_map(|(s, o)| if s.skip { None } else { Some(o) })
            .collect();

        Some(DtsLosslessFrame {
            sets: kept_sets,
            heights,
            heights_present,
            scalable_lsbs: layout.scalable_lsbs,
            size: frame_size,
        })
    }

    fn empty_band(set: &ChannelSetParams, band: usize, samples: usize) -> DtsLosslessBand {
        let p = &set.bands[band];
        let zeros = vec![vec![0i32; samples]; set.channels];
        let lsb = if p.lsb_size > 0 {
            zeros.clone()
        } else {
            vec![Vec::new(); set.channels]
        };
        DtsLosslessBand {
            msb: zeros,
            lsb,
            lsb_bits: p.scalable_lsbs.clone(),
            width_adjust: p.width_adjust.clone(),
            downmix_embedded: p.downmix_embedded,
        }
    }

    fn clear_segment(
        set: &mut DtsLosslessChannelSet,
        band: usize,
        segment: usize,
        samples: usize,
    ) {
        let start = segment * samples;
        let end = (segment + 1) * samples;
        for ch in 0..set.channel_count() {
            set.bands[band].msb[ch][start..end].fill(0);
            if !set.bands[band].lsb[ch].is_empty() {
                set.bands[band].lsb[ch][start..end].fill(0);
            }
        }
        if segment == 0 && (band & 1) == 1 && band / 2 < set.history.len() {
            for ch in &mut set.history[band / 2] {
                ch.fill(0);
            }
        }
    }

    fn decode_heights(
        b: &mut MsbBits<'_>,
        layout: XllLayout,
        one_to_one: bool,
    ) -> Option<DtsLosslessChannelSet> {
        b.skip(Self::HEIGHTS_HEADER_BYTES * 8);
        let start = b.position;
        if start >= layout.frame_end {
            return None;
        }
        let (set, parsed_size) = Self::parse_channel_set(b, layout, 0, one_to_one, true)?;
        if set.residual_mask != (1usize << set.channels) - 1 {
            return None;
        }
        b.seek_to_bit(start + parsed_size * 8);
        let sizes: Vec<usize> = (0..layout.segments)
            .map(|_| b.int(layout.size_bits) + 1)
            .collect();
        bits_align(b);
        b.skip(16); // NAVI CRC
        let mut out = DtsLosslessChannelSet {
            positions: set.positions.clone(),
            residual: vec![false; set.channels],
            bands: vec![Self::empty_band(&set, 0, layout.frame_samples())],
            history: Vec::new(),
            sample_rate: set.sample_rate,
            pcm_bits: set.bit_resolution,
            storage_bits: set.bit_width,
            primary: true,
            hierarchical: false,
            downmix_embedded: false,
            hierarchy_offset: 0,
            downmix_scale: Vec::new(),
            downmix_inverse: Vec::new(),
            downmix_coefficients: Vec::new(),
            fixed_lsb_width: layout.fixed_lsb_width,
        };
        let mut coding = CodingState::default();
        let mut cursor = b.position;
        for (seg, &size) in sizes.iter().enumerate().take(layout.segments) {
            let segment_start = cursor;
            cursor += size * 8;
            if cursor > layout.frame_end {
                return None;
            }
            b.seek_to_bit(segment_start);
            if !Self::decode_segment(b, &set, 0, seg, cursor, layout, &mut coding, &mut out) {
                return None;
            }
        }
        if layout.frame_end - cursor > 5 * 8 {
            return None;
        }
        Self::reconstruct(&mut out.bands[0].msb, &set.bands[0]);
        Some(out)
    }

    fn is_hierarchical_downmix(c: &ChannelSetParams) -> bool {
        !c.primary && c.downmix_embedded && c.hierarchical
    }

    fn prescale(c: &mut ChannelSetParams, o: &ChannelSetParams) {
        for i in 0..c.hierarchy_offset.min(o.downmix_scale.len()) {
            c.downmix_scale[i] = fixed::mul(c.downmix_scale[i], o.downmix_scale[i], 15);
            c.downmix_inverse[i] = fixed::mul(c.downmix_inverse[i], o.downmix_inverse[i], 16);
            for j in 0..c.channels {
                let k = i * c.channels + j;
                let coefficient = fixed::mul(c.downmix_coefficients[k], o.downmix_inverse[i], 16);
                c.downmix_coefficients[k] =
                    fixed::mul(coefficient, o.downmix_scale[c.hierarchy_offset + j], 15);
            }
        }
    }

    #[inline]
    fn signed_rice(v: u32) -> isize {
        if (v & 1) == 1 {
            -((v >> 1) as isize) - 1
        } else {
            (v >> 1) as isize
        }
    }

    fn parse_channel_set(
        b: &mut MsbBits<'_>,
        layout: XllLayout,
        hierarchy_offset: usize,
        one_to_one: bool,
        heights: bool,
    ) -> Option<(ChannelSetParams, usize)> {
        let mut c = ChannelSetParams {
            hierarchy_offset,
            ..Default::default()
        };
        let size = b.int(10) + 1;
        c.channels = b.int(4) + 1;
        if heights && c.channels != 4 {
            return None;
        }
        c.residual_mask = b.int(c.channels);
        c.bit_resolution = b.int(5) + 1;
        c.bit_width = b.int(5) + 1;
        c.sample_rate = Self::RATES[b.int(4)];
        let interpolation = b.int(2);
        let replacement = b.int(2);
        if heights {
            if interpolation != 0 || replacement != 0 || b.bit() {
                return None;
            }
            c.primary = true;
            c.hierarchical = false;
            c.positions = vec![
                dts_speaker_mask::LEFT_HEIGHT as isize,
                dts_speaker_mask::RIGHT_HEIGHT as isize,
                dts_speaker_mask::LEFT_REAR_HEIGHT as isize,
                dts_speaker_mask::RIGHT_REAR_HEIGHT as isize,
            ];
        } else if one_to_one {
            if replacement > 0 && !b.bit() {
                c.skip = true;
            }
            c.primary = b.bit();
            let coefficients_embedded = b.bit();
            if coefficients_embedded {
                c.downmix_embedded = b.bit();
            }
            if coefficients_embedded && c.primary {
                c.downmix_type = Some(b.int(3));
            }
            c.hierarchical = b.bit();
            if coefficients_embedded && !Self::parse_downmix(b, &mut c) {
                return None;
            }
            if b.bit() {
                let mask = b.int(layout.mask_bits.min(32));
                c.positions = (0..layout.mask_bits)
                    .filter(|&bit| ((mask >> bit) & 1) == 1)
                    .map(|bit| bit as isize)
                    .collect();
            } else {
                b.skip(25 * c.channels);
            }
        } else {
            if replacement > 0 && !b.bit() {
                c.skip = true;
            }
            c.primary = true;
            c.hierarchical = true;
            if b.bit() {
                let bits = 6 + 2 * b.int(3);
                let maps = b.int(2) + 1;
                for _ in 0..maps {
                    let active = b.int(c.channels);
                    let speakers = b.int(6) + 1;
                    let mask_enabled = b.bit();
                    if mask_enabled {
                        b.skip(layout.mask_bits);
                    }
                    for _ in 0..speakers {
                        if !mask_enabled {
                            b.skip(25);
                        }
                        b.skip(active.count_ones() as usize * bits);
                    }
                }
            }
            if c.channels == 2 {
                c.positions = vec![
                    dts_speaker_mask::LEFT as isize,
                    dts_speaker_mask::RIGHT as isize,
                ];
            }
        }
        c.positions.truncate(c.channels);
        while c.positions.len() < c.channels {
            c.positions.push(-1);
        }

        c.band_count = 1;
        if c.sample_rate > 96000 {
            c.band_count = if b.bit() { 4 } else { 2 };
        }
        c.abit_bits = if c.bit_width > 16 {
            5
        } else if c.bit_width > 8 {
            4
        } else {
            3
        };
        if (layout.set_count > 1 || c.band_count > 1) && c.abit_bits < 5 {
            c.abit_bits += 1;
        }

        let mut order_bits = 0usize;
        while (1usize << order_bits) < c.channels {
            order_bits += 1;
        }
        for band_index in 0..c.band_count {
            let mut band = BandParams {
                decorrelation: b.bit(),
                order: (0..c.channels).collect(),
                pair_coefficients: vec![0; c.channels / 2],
                ..Default::default()
            };
            if band.decorrelation && c.channels > 1 {
                for ch in 0..c.channels {
                    band.order[ch] = b.int(order_bits);
                    if band.order[ch] >= c.channels {
                        return None;
                    }
                }
                for pair in 0..(c.channels / 2) {
                    band.pair_coefficients[pair] = if b.bit() {
                        Self::signed_rice(b.read(7))
                    } else {
                        0
                    };
                }
            }
            for _ in 0..c.channels {
                let order = b.int(4);
                band.adaptive_order.push(order);
                band.highest_order = band.highest_order.max(order);
            }
            if band.highest_order > layout.segment_samples {
                return None;
            }
            for ch in 0..c.channels {
                band.fixed_order.push(if band.adaptive_order[ch] == 0 {
                    b.int(2)
                } else {
                    0
                });
            }
            for ch in 0..c.channels {
                let refs = (0..band.adaptive_order[ch])
                    .map(|_| Self::signed_rice(b.read(8)))
                    .collect();
                band.reflection_indexes.push(refs);
            }
            band.downmix_embedded = c.downmix_embedded && (band_index == 0 || b.bit());
            if (band_index == 0 && layout.scalable_lsbs) || (band_index > 0 && b.bit()) {
                band.lsb_size = b.int(layout.size_bits);
                if band.lsb_size > 0
                    && (layout.band_crc > 2 || (band_index == 0 && layout.band_crc > 1))
                {
                    band.lsb_size += 2;
                }
                band.scalable_lsbs = (0..c.channels).map(|_| b.int(4)).collect();
                if band.lsb_size == 0 && band.scalable_lsbs.iter().any(|&v| v > 0) {
                    return None;
                }
            } else {
                band.scalable_lsbs = vec![0; c.channels];
            }
            if (band_index == 0 && layout.scalable_lsbs) || (band_index > 0 && b.bit()) {
                band.width_adjust = (0..c.channels).map(|_| b.int(4)).collect();
            } else {
                band.width_adjust = vec![0; c.channels];
            }
            c.bands.push(band);
        }
        Some((c, size))
    }

    fn parse_downmix(b: &mut MsbBits<'_>, c: &mut ChannelSetParams) -> bool {
        let rows = if c.primary {
            [1, 2, 2, 3, 3, 4, 4, 0][c.downmix_type.unwrap_or(7)]
        } else {
            c.hierarchy_offset
        };
        for _ in 0..rows {
            let mut inverse = 0i32;
            if !c.primary {
                let code = b.int(9);
                let index = (code & 0xFF) as isize - 41;
                if index < 0 || (index as usize) >= tables::INVERSE_DOWNMIX.len() {
                    return false;
                }
                let idx = index as usize;
                let sign = if (code & 0x100) != 0 { 1i32 } else { -1i32 };
                inverse = tables::INVERSE_DOWNMIX[idx];
                c.downmix_scale.push(sign * tables::DOWNMIX[idx + 40]);
                c.downmix_inverse.push(sign * inverse);
            }
            for _ in 0..c.channels {
                let code = b.int(9);
                let index = code & 0xFF;
                if index > tables::DOWNMIX.len() {
                    return false;
                }
                let mut coefficient = if index == 0 {
                    0
                } else {
                    tables::DOWNMIX[index - 1]
                };
                if !c.primary {
                    coefficient = fixed::mul(inverse, coefficient, 16);
                }
                c.downmix_coefficients.push(if (code & 0x100) != 0 {
                    coefficient
                } else {
                    -coefficient
                });
            }
        }
        true
    }

    #[allow(clippy::too_many_arguments)]
    fn decode_segment(
        b: &mut MsbBits<'_>,
        set: &ChannelSetParams,
        band_index: usize,
        segment: usize,
        end: usize,
        layout: XllLayout,
        c: &mut CodingState,
        out: &mut DtsLosslessChannelSet,
    ) -> bool {
        let band = &set.bands[band_index];
        let keep = segment != 0 && b.bit();
        if !keep {
            c.segment_type = b.int(1);
            let sets = if c.segment_type == 0 { set.channels } else { 1 };
            c.rice.clear();
            c.aux_bits.clear();
            for _ in 0..sets {
                let rice = b.bit();
                c.rice.push(rice);
                let aux = if c.segment_type == 0 && rice && b.bit() {
                    b.int(set.abit_bits) + 1
                } else {
                    0
                };
                c.aux_bits.push(aux);
            }
            c.abit0.clear();
            c.abit.clear();
            for p in 0..sets {
                let mut a0 = 0usize;
                if segment == 0 {
                    a0 = b.int(set.abit_bits);
                    if !c.rice[p] && a0 > 0 {
                        a0 += 1;
                    }
                }
                let mut a = b.int(set.abit_bits);
                if !c.rice[p] && a > 0 {
                    a += 1;
                }
                c.abit0.push(a0);
                c.abit.push(a);
            }
        }
        if c.rice.is_empty() {
            return false;
        }
        let samples = layout.segment_samples;
        if samples > 512 {
            return false;
        }
        let base = segment * samples;
        let mut isolated = [false; 512];
        for ch in 0..set.channels {
            let p = if c.segment_type == 0 { ch } else { 0 };
            let part0 = if segment == 0 {
                if c.segment_type == 0 {
                    band.adaptive_order[ch]
                } else {
                    band.highest_order
                }
            } else {
                0
            };
            let a0 = c.abit0[p];
            let a = c.abit[p];
            if b.position > end {
                return false;
            }
            let msb = &mut out.bands[band_index].msb[ch];
            let mut n = 0usize;
            while n < part0 {
                msb[base + n] = if c.rice[p] {
                    Self::rice(b, a0)
                } else {
                    Self::linear(b, a0)
                };
                n += 1;
            }
            if !c.rice[p] {
                while n < samples {
                    msb[base + n] = Self::linear(b, a);
                    n += 1;
                }
            } else {
                let aux = c.aux_bits[p];
                if aux > 0 {
                    isolated.fill(false);
                    let count = b.int(layout.segment_bits);
                    for _ in 0..count {
                        let k = b.int(layout.segment_bits);
                        if k >= samples - part0 {
                            return false;
                        }
                        isolated[k] = true;
                    }
                }
                let mut k = 0usize;
                while n < samples {
                    msb[base + n] = if aux > 0 && isolated[k] {
                        Self::signed_rice(b.read(aux)) as i32
                    } else {
                        Self::rice(b, a)
                    };
                    n += 1;
                    k += 1;
                }
            }
            if b.position > end {
                return false;
            }
        }

        if segment == 0 && (band_index & 1) == 1 && band_index / 2 < out.history.len() {
            let pair = band_index / 2;
            let bits = b.int(5) + 1;
            for ch in 0..set.channels {
                for j in 1..DtsLosslessChannelSet::HISTORY_LENGTH {
                    out.history[pair][ch][j] = b.read_signed(bits);
                }
            }
        }

        if band.lsb_size > 0 {
            let lsb_start = end.saturating_sub(band.lsb_size * 8);
            if lsb_start < b.position {
                return false;
            }
            b.seek_to_bit(lsb_start);
            for ch in 0..set.channels {
                if band.scalable_lsbs[ch] > 0 {
                    let bits = band.scalable_lsbs[ch];
                    let lsb = &mut out.bands[band_index].lsb[ch];
                    for n in 0..samples {
                        lsb[base + n] = b.read(bits) as i32;
                    }
                }
            }
        }
        b.position <= end
    }

    #[inline]
    fn linear(b: &mut MsbBits<'_>, bits: usize) -> i32 {
        if bits == 0 {
            0
        } else {
            Self::signed_rice(b.read(bits)) as i32
        }
    }

    #[inline]
    fn rice(b: &mut MsbBits<'_>, bits: usize) -> i32 {
        let mut unary: u32 = 0;
        while !b.bit() {
            unary += 1;
            if unary > 4096 || b.bits_left() <= 0 {
                return 0;
            }
        }
        let value = if bits == 0 || bits >= 32 {
            unary
        } else {
            (unary << bits) | b.read(bits)
        };
        Self::signed_rice(value) as i32
    }

    fn reconstruct(ch: &mut Vec<Vec<i32>>, band: &BandParams) {
        let count = ch.first().map_or(0, Vec::len);
        for (c, s) in ch.iter_mut().enumerate() {
            for _ in 0..band.fixed_order[c] {
                let mut sum = 0i32;
                for v in &mut s[..count] {
                    sum = sum.wrapping_add(*v);
                    *v = sum;
                }
            }
            let order = band.adaptive_order[c];
            if order == 0 {
                continue;
            }
            let lp = Self::predictor(&band.reflection_indexes[c]);
            for n in order..count {
                let mut acc = 0i64;
                for k in 0..order {
                    acc += (s[n - order + k] as i64) * (lp[k] as i64);
                }
                let predicted = ((acc + 32768) >> 16).clamp(-8_388_608, 8_388_607) as i32;
                s[n] = s[n].wrapping_sub(predicted);
            }
        }
        if band.decorrelation {
            for pair in 0..(ch.len() / 2) {
                let coeff = band.pair_coefficients[pair];
                if coeff == 0 {
                    continue;
                }
                let coeff64 = coeff as i64;
                let (left, right) = ch.split_at_mut(pair * 2 + 1);
                let basis = &left[pair * 2];
                let target = &mut right[0];
                for n in 0..count {
                    target[n] =
                        target[n].wrapping_add(((coeff64 * basis[n] as i64 + 4) >> 3) as i32);
                }
            }
            let mut ordered = ch.clone();
            for c in 0..ch.len() {
                if band.order[c] < ch.len() {
                    ordered[band.order[c]] = ch[c].clone();
                }
            }
            *ch = ordered;
        }
    }

    fn predictor(indexes: &[isize]) -> Vec<i32> {
        let order = indexes.len();
        let mut c = vec![0i64; order];
        for (i, &index) in indexes.iter().enumerate() {
            let rc = if index >= 0 {
                REFLECTION_TABLE[(index as usize).min(REFLECTION_TABLE.len() - 1)]
            } else {
                -REFLECTION_TABLE[((-index) as usize).min(REFLECTION_TABLE.len() - 1)]
            } as i64;
            let ord = i + 1;
            let mut bk = ord.saturating_sub(2);
            for f in 0..(ord >> 1) {
                let x = c[f];
                let y = c[bk];
                c[f] = x + ((rc * y + 32768) >> 16);
                c[bk] = y + ((rc * x + 32768) >> 16);
                bk = bk.saturating_sub(1);
            }
            c[ord - 1] = rc;
        }
        c.into_iter().rev().map(|v| v as i32).collect()
    }

    pub fn uhd_header(bytes: &[u8]) -> Option<DtsUhdXllHeader> {
        if bytes.len() < 6 {
            return None;
        }
        let mut b = MsbBits::new(bytes);
        if b.peek(32) == Self::SYNC {
            b.skip(32);
        }
        if b.int(4) + 1 > 1 {
            return None;
        }
        b.skip(8); // header size
        let frame_size_bits = b.int(5) + 1;
        b.skip(frame_size_bits);
        let mut layout = XllLayout {
            set_count: b.int(4) + 1,
            segments: 1usize << b.int(4),
            segment_bits: b.int(4),
            ..Default::default()
        };
        layout.segment_samples = 1usize << layout.segment_bits;
        layout.size_bits = b.int(5) + 1;
        layout.band_crc = b.int(2);
        layout.scalable_lsbs = b.bit();
        layout.mask_bits = b.int(5) + 1;
        layout.fixed_lsb_width = if layout.scalable_lsbs { b.int(4) } else { 0 };
        if b.bits_left() < 0
            || layout.segment_bits == 0
            || layout.segment_samples > 512
            || layout.frame_samples() > 65536
        {
            return None;
        }
        Some(DtsUhdXllHeader { layout })
    }

    pub fn decode_uhd_chunk(
        &self,
        bytes: &[u8],
        header: DtsUhdXllHeader,
        count: usize,
        one_to_one: bool,
        carry: &mut Vec<Vec<Vec<i32>>>,
    ) -> Option<Vec<DtsLosslessChannelSet>> {
        let mut layout = header.layout;
        let total = bytes.len() * 8;
        layout.frame_end = total;
        let mut b = MsbBits::new(bytes);

        let sub_header = |b: &mut MsbBits<'_>, bit: usize| -> Option<(ChannelSetParams, usize)> {
            if bit >= total {
                return None;
            }
            b.seek_to_bit(bit);
            let (set, size) = Self::parse_channel_set(b, layout, 0, one_to_one, false)?;
            Some((set, bit + size * 8))
        };
        let navigation_bytes = |entries: usize| -> usize { (entries * layout.size_bits).div_ceil(8) + 2 };
        let read_sizes = |b: &mut MsbBits<'_>, entries: usize, from: usize| -> Option<Vec<usize>> {
            if from + entries * layout.size_bits > total {
                return None;
            }
            b.seek_to_bit(from);
            Some((0..entries).map(|_| b.int(layout.size_bits) + 1).collect())
        };

        let (first_set, first_data) = sub_header(&mut b, 0)?;
        let first_entries = first_set.band_count * layout.segments;
        let mut parsed: Vec<(ChannelSetParams, usize, Vec<usize>)> = Vec::new();
        if count == 1 {
            let nav_bytes = navigation_bytes(first_entries);
            let navigation = total.checked_sub(nav_bytes * 8)?;
            let s = read_sizes(&mut b, first_entries, navigation)?;
            let sum: usize = s.iter().sum();
            if first_data + sum * 8 > navigation {
                return None;
            }
            parsed.push((first_set, first_data, s));
        } else {
            for &bands in &[1usize, 2, 4] {
                let entries = first_entries + bands * layout.segments;
                let nav_bytes = navigation_bytes(entries);
                let Some(navigation) = total.checked_sub(nav_bytes * 8) else {
                    continue;
                };
                let Some(all) = read_sizes(&mut b, entries, navigation) else {
                    continue;
                };
                let s1 = all[..first_entries].to_vec();
                let s2 = all[first_entries..].to_vec();
                let s1_sum: usize = s1.iter().sum();
                let s2_sum: usize = s2.iter().sum();
                let next = first_data + s1_sum * 8;
                let Some((second_set, second_data)) = sub_header(&mut b, next) else {
                    continue;
                };
                if second_set.band_count == bands && second_data + s2_sum * 8 <= navigation {
                    parsed.push((first_set.clone(), first_data, s1));
                    parsed.push((second_set, second_data, s2));
                    break;
                }
            }
            if parsed.len() != 2 {
                return None;
            }
        }

        if carry.len() != parsed.len() {
            *carry = vec![Vec::new(); parsed.len()];
        }
        let mut out = Vec::with_capacity(parsed.len());
        for (k, (set, data_bit, sizes)) in parsed.into_iter().enumerate() {
            let mut decoded = DtsLosslessChannelSet {
                positions: set.positions.clone(),
                residual: vec![false; set.channels],
                bands: (0..set.band_count)
                    .map(|band| Self::empty_band(&set, band, layout.frame_samples()))
                    .collect(),
                history: vec![
                    vec![vec![0i32; DtsLosslessChannelSet::HISTORY_LENGTH]; set.channels];
                    set.band_count / 2
                ],
                sample_rate: set.sample_rate / set.band_count,
                pcm_bits: set.bit_resolution,
                storage_bits: set.bit_width,
                primary: true,
                hierarchical: false,
                downmix_embedded: false,
                hierarchy_offset: 0,
                downmix_scale: Vec::new(),
                downmix_inverse: Vec::new(),
                downmix_coefficients: Vec::new(),
                fixed_lsb_width: layout.fixed_lsb_width,
            };
            let mut coding = CodingState::default();
            let mut cursor = data_bit;
            for band in 0..set.band_count {
                for segment in 0..layout.segments {
                    let start = cursor;
                    cursor += sizes[band * layout.segments + segment] * 8;
                    b.seek_to_bit(start);
                    if !Self::decode_segment(
                        &mut b,
                        &set,
                        band,
                        segment,
                        cursor,
                        layout,
                        &mut coding,
                        &mut decoded,
                    ) {
                        let start_s = segment * layout.segment_samples;
                        let end_s = (segment + 1) * layout.segment_samples;
                        for ch in 0..set.channels {
                            decoded.bands[band].msb[ch][start_s..end_s].fill(0);
                            if !decoded.bands[band].lsb[ch].is_empty() {
                                decoded.bands[band].lsb[ch][start_s..end_s].fill(0);
                            }
                        }
                    }
                }
            }
            for band in 0..decoded.bands.len() {
                Self::reconstruct(&mut decoded.bands[band].msb, &set.bands[band]);
            }
            if layout.scalable_lsbs {
                decoded.assemble(0);
            }
            for band in 1..decoded.bands.len() {
                decoded.assemble(band);
            }
            decoded.assemble_frequency_bands(&mut carry[k]);
            out.push(decoded);
        }
        Some(out)
    }
}

#[derive(Default)]
pub struct DtsLosslessSmoothing {
    buffer: Vec<u8>,
    delay: usize,
    /// A lossless frame failed to decode (a failed check, damaged data) since the last ask.
    failed: bool,
}

impl DtsLosslessSmoothing {
    pub const CAPACITY: usize = 240 * 1024;

    pub fn reset(&mut self) {
        self.buffer.clear();
        self.delay = 0;
    }

    /// Whether a lossless frame failed to decode since the last call.
    pub fn take_failure(&mut self) -> bool {
        std::mem::take(&mut self.failed)
    }

    pub fn frame(
        &mut self,
        packet: &[u8],
        lossless: LosslessComponent,
        one_to_one: bool,
        decoder: &DtsLosslessDecoder,
    ) -> Option<DtsLosslessFrame> {
        let range = lossless.range;
        if range.size == 0 || range.offset + range.size > packet.len() {
            self.reset();
            return None;
        }
        if !self.buffer.is_empty() {
            if self.buffer.len() + range.size > Self::CAPACITY {
                self.reset();
                return None;
            }
            self.buffer
                .extend_from_slice(&packet[range.offset..range.offset + range.size]);
            if self.delay > 0 {
                self.delay -= 1;
                if self.delay > 0 {
                    return None;
                }
            }
            let Some(frame) = decoder.decode(&self.buffer, 0, self.buffer.len(), one_to_one) else {
                self.reset();
                self.failed = true;
                return None;
            };
            if frame.size > self.buffer.len() {
                self.reset();
                return None;
            }
            self.buffer.drain(..frame.size);
            if !Self::starts_with_sync(&self.buffer, 0) {
                self.reset();
            }
            return Some(frame);
        }

        let mut start = range.offset;
        let mut size = range.size;
        if !Self::starts_with_sync(packet, start) {
            let buffering = lossless.buffering?;
            if buffering.sync_offset >= size {
                return None;
            }
            start += buffering.sync_offset;
            size -= buffering.sync_offset;
            if !Self::starts_with_sync(packet, start) {
                return None;
            }
            if buffering.initial_delay > 0 {
                if size > Self::CAPACITY {
                    return None;
                }
                self.buffer.extend_from_slice(&packet[start..start + size]);
                self.delay = buffering.initial_delay;
                return None;
            }
        }
        let Some(frame) = decoder.decode(packet, start, size, one_to_one) else {
            self.failed = true;
            return None;
        };
        if frame.size > size {
            return None;
        }
        if frame.size < size && Self::starts_with_sync(packet, start + frame.size) {
            self.buffer
                .extend_from_slice(&packet[start + frame.size..start + size]);
        }
        Some(frame)
    }

    fn starts_with_sync(bytes: &[u8], offset: usize) -> bool {
        if offset + 4 > bytes.len() {
            return false;
        }
        u32::from_be_bytes([
            bytes[offset],
            bytes[offset + 1],
            bytes[offset + 2],
            bytes[offset + 3],
        ]) == DtsLosslessDecoder::SYNC
    }
}
