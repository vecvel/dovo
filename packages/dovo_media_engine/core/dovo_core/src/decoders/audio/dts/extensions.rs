//! DTS core extensions (ETSI TS 102 114 V1.6.1 §6): XCH, XXCH, XBR, and X96.

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::dts::core::{fixed, DtsCodebooks, DtsCoreDecoder, Extensions, HeaderKind};
use crate::decoders::audio::dts::framing::{dts_crc, dts_speaker_mask, DtsCoreHeader};
use crate::decoders::audio::dts::substream::{ByteRange, DtsExtensionAsset};
use crate::decoders::audio::dts::tables;

#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct CoreExtensionPositions {
    pub xch: usize,
    pub xxch: usize,
    pub x96: usize,
}

const XCH_SYNC: u32 = 0x5A5A_5A5A;
const XXCH_SYNC: u32 = 0x4700_4A03;
const X96_SYNC: u32 = 0x1D95_F262;
const XBR_SYNC: u32 = 0x655E_315E;
const AUXILIARY_SYNC: u32 = 0x9A11_05A0;
const DOWNMIX_ROWS: [usize; 7] = [1, 2, 2, 3, 3, 4, 4];

impl DtsCoreDecoder {
    pub(crate) fn locate_extensions(
        &self,
        h: &DtsCoreHeader,
        bytes: &[u8],
        b: &mut MsbBits<'_>,
    ) -> CoreExtensionPositions {
        let mut found = CoreExtensionPositions::default();
        if h.time_stamp {
            b.skip(32);
        }
        if h.auxiliary {
            Self::skip_auxiliary(h, b);
        }
        let Some(ext_type) = h.extension_id else {
            return found;
        };
        let word = |i: usize| -> u32 {
            u32::from_be_bytes([bytes[4 * i], bytes[4 * i + 1], bytes[4 * i + 2], bytes[4 * i + 3]])
        };
        let last = b.position / 32;
        let max_words = (h.frame_size / 4).min(bytes.len() / 4);
        if max_words == 0 {
            return found;
        }
        let mut sync = max_words - 1;
        let mut next: u32 = 0;
        loop {
            if sync < last {
                break;
            }
            let w = word(sync);
            match ext_type {
                0 if w == XCH_SYNC => {
                    let size = (next >> 22) as usize + 1;
                    let distance = h.frame_size.saturating_sub(sync * 4);
                    if size >= 96
                        && (size == distance || size - 1 == distance)
                        && ((next >> 15) & 0x7F) == 0x08
                    {
                        found.xch = sync * 32 + 49;
                        return found;
                    }
                }
                2 if w == X96_SYNC => {
                    let size = (next >> 20) as usize + 1;
                    let distance = h.frame_size.saturating_sub(sync * 4);
                    if size >= 96 && size == distance {
                        found.x96 = sync * 32 + 44;
                        return found;
                    }
                }
                6 if w == XXCH_SYNC => {
                    let size = (next >> 26) as usize + 1;
                    let distance = bytes.len().saturating_sub(sync * 4);
                    if size >= 11
                        && size <= distance
                        && dts_crc::valid(bytes, (sync + 1) * 4, (sync + 1) * 4 + size - 4)
                    {
                        found.xxch = sync * 32;
                        return found;
                    }
                }
                _ => {}
            }
            next = w;
            if sync == 0 {
                break;
            }
            sync -= 1;
        }
        found
    }

    fn skip_auxiliary(h: &DtsCoreHeader, b: &mut MsbBits<'_>) {
        b.skip(6);
        b.skip(b.position.wrapping_neg() & 31);
        if b.read(32) != AUXILIARY_SYNC {
            return;
        }
        if b.bit() {
            b.skip(47);
        }
        if b.bit() {
            let ty = b.int(3);
            if ty >= DOWNMIX_ROWS.len() {
                return;
            }
            let ch = DtsCoreHeader::AMODE_CHANNELS[h.amode] + usize::from(h.lfe);
            b.skip(DOWNMIX_ROWS[ty] * ch * 9);
        }
        b.skip(b.position.wrapping_neg() & 7);
        b.skip(16);
    }

    pub(crate) fn parse_extensions(
        &mut self,
        h: &DtsCoreHeader,
        bytes: &[u8],
        asset: Option<&DtsExtensionAsset>,
        found: CoreExtensionPositions,
        lossless: bool,
    ) {
        let set_range = |range: Option<ByteRange>| -> Option<Vec<u8>> {
            let r = range?;
            if r.size == 0 || r.offset + r.size > bytes.len() {
                return None;
            }
            Some(bytes[r.offset..r.offset + r.size].to_vec())
        };

        let mut channels_res: Option<(Extensions, bool)> = None;
        if let Some(buf) = set_range(asset.and_then(|a| a.xxch)) {
            self.source = buf.clone();
            let mut b = MsbBits::new(&buf);
            let ok = self.parse_xxch(h, &mut b);
            channels_res = Some((Extensions::XXCH, ok));
        } else if found.xxch > 0 {
            self.source = bytes.to_vec();
            let mut b = MsbBits::with_bounds(bytes, None, found.xxch);
            let ok = self.parse_xxch(h, &mut b);
            channels_res = Some((Extensions::CORE_XXCH, ok));
        } else if found.xch > 0 {
            self.source = bytes.to_vec();
            let mut b = MsbBits::with_bounds(bytes, None, found.xch);
            let ok = self.parse_xch(h, &mut b);
            channels_res = Some((Extensions::XCH, ok));
        }

        if let Some((kind, ok)) = channels_res {
            if ok {
                self.extensions.insert(kind);
            } else {
                self.primary_channels = DtsCoreHeader::AMODE_CHANNELS[h.amode];
                self.mask = dts_speaker_mask::core_mask(h.amode)
                    | if h.lfe { 1 << dts_speaker_mask::LFE } else { 0 };
            }
        }

        if let Some(buf) = set_range(asset.and_then(|a| a.xbr)) {
            self.source = buf.clone();
            let mut b = MsbBits::new(&buf);
            if self.parse_xbr(h, &mut b) {
                self.extensions.insert(Extensions::XBR);
            }
        }

        if lossless {
            return;
        }

        if let Some(buf) = set_range(asset.and_then(|a| a.x96)) {
            self.source = buf.clone();
            let mut b = MsbBits::new(&buf);
            if self.parse_x96(h, true, &mut b) {
                self.extensions.insert(Extensions::X96);
            }
        } else if found.x96 > 0 {
            self.source = bytes.to_vec();
            let mut b = MsbBits::with_bounds(bytes, None, found.x96);
            if self.parse_x96(h, false, &mut b) {
                self.extensions.insert(Extensions::CORE_X96);
            }
        }
    }

    fn parse_xch(&mut self, h: &DtsCoreHeader, b: &mut MsbBits<'_>) -> bool {
        if ((self.mask >> dts_speaker_mask::CENTER_SURROUND) & 1) != 0 {
            return false;
        }
        let base = self.primary_channels;
        if !self.parse_frame_data(h, HeaderKind::Xch, base, b) {
            return false;
        }
        Self::seek(b, h.frame_size * 8)
    }

    fn parse_xxch(&mut self, h: &DtsCoreHeader, b: &mut MsbBits<'_>) -> bool {
        let start = b.position;
        if b.read(32) != XXCH_SYNC {
            return false;
        }
        let header_size = b.int(6) + 1;
        if !dts_crc::valid_bits(&self.source, start + 32, start + header_size * 8) {
            return false;
        }
        self.xxch.crc_present = b.bit();
        self.xxch.mask_bits = b.int(5) + 1;
        if self.xxch.mask_bits <= dts_speaker_mask::CENTER_SURROUND || b.read(2) != 0 {
            return false;
        }
        let set_size = b.int(14) + 1;
        self.xxch.core_mask = b.int(self.xxch.mask_bits.min(32));

        let mut core_mask = self.mask;
        let ls = 1usize << dts_speaker_mask::LEFT_SURROUND;
        let rs = 1usize << dts_speaker_mask::RIGHT_SURROUND;
        let lss = 1usize << dts_speaker_mask::LEFT_SIDE;
        let rss = 1usize << dts_speaker_mask::RIGHT_SIDE;
        if (core_mask & ls) != 0 && (self.xxch.core_mask & lss) != 0 {
            core_mask = (core_mask & !ls) | lss;
        }
        if (core_mask & rs) != 0 && (self.xxch.core_mask & rss) != 0 {
            core_mask = (core_mask & !rs) | rss;
        }
        let base = self.primary_channels;
        if core_mask != self.xxch.core_mask
            || !Self::seek(b, start + header_size * 8)
            || !self.parse_frame_data(h, HeaderKind::Xxch, base, b)
        {
            return false;
        }
        Self::seek(b, start + (header_size + set_size) * 8)
    }

    fn parse_xbr(&mut self, h: &DtsCoreHeader, b: &mut MsbBits<'_>) -> bool {
        let start = b.position;
        if b.read(32) != XBR_SYNC {
            return false;
        }
        let header_size = b.int(6) + 1;
        if !dts_crc::valid_bits(&self.source, start + 32, start + header_size * 8) {
            return false;
        }
        let sets = b.int(2) + 1;
        let sizes: Vec<usize> = (0..sets).map(|_| b.int(14) + 1).collect();
        let transitions = b.bit();
        let mut set_channels = Vec::with_capacity(sets);
        let mut bands = Vec::new();
        for _ in 0..sets {
            let count = b.int(3) + 1;
            let bits = b.int(2) + 5;
            set_channels.push(count);
            for _ in 0..count {
                let active = b.int(bits) + 1;
                if active > Self::BANDS {
                    return false;
                }
                bands.push(active);
            }
        }
        if !Self::seek(b, start + header_size * 8) {
            return false;
        }
        let mut base = 0usize;
        for k in 0..sets {
            let set_start = b.position;
            if base + set_channels[k] <= self.primary_channels {
                let mut position = 0usize;
                for sf in 0..self.subframes {
                    if !self.parse_xbr_subframe(
                        h,
                        sf,
                        base..(base + set_channels[k]),
                        &bands,
                        transitions,
                        &mut position,
                        b,
                    ) {
                        return false;
                    }
                }
            }
            base += set_channels[k];
            if !Self::seek(b, set_start + sizes[k] * 8) {
                return false;
            }
        }
        true
    }

    #[allow(clippy::too_many_arguments)]
    fn parse_xbr_subframe(
        &mut self,
        h: &DtsCoreHeader,
        sf: usize,
        channels: std::ops::Range<usize>,
        bands: &[usize],
        transitions: bool,
        position: &mut usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        let samples = self.subsubframes[sf] * 8;
        if *position + samples > h.blocks || b.bits_left() < 0 {
            return false;
        }
        let mut allocation_bits = [0usize; Self::MAX_CHANNELS];
        let mut allocation = [0usize; Self::MAX_CHANNELS * Self::BANDS];
        let mut scale_bits = [0usize; Self::MAX_CHANNELS];
        let mut scales = [0i32; Self::MAX_CHANNELS * Self::BANDS * 2];
        for ch in channels.clone() {
            allocation_bits[ch] = b.int(2) + 2;
        }
        for ch in channels.clone() {
            for band in 0..bands[ch] {
                let abits = b.int(allocation_bits[ch]);
                if abits > 26 {
                    return false;
                }
                allocation[ch * Self::BANDS + band] = abits;
            }
        }
        for ch in channels.clone() {
            scale_bits[ch] = b.int(3);
            if scale_bits[ch] == 0 {
                return false;
            }
        }
        for ch in channels.clone() {
            let table: &[i32] = if self.scale_book[ch] > 5 {
                &tables::SCALE7
            } else {
                &tables::SCALE6
            };
            for band in 0..bands[ch] {
                if allocation[ch * Self::BANDS + band] == 0 {
                    continue;
                }
                let i0 = b.int(scale_bits[ch]);
                if i0 >= table.len() {
                    return false;
                }
                scales[(ch * Self::BANDS + band) * 2] = table[i0];
                if transitions && self.transition_mode[Self::transition_index(sf, ch, band)] > 0 {
                    let i1 = b.int(scale_bits[ch]);
                    if i1 >= table.len() {
                        return false;
                    }
                    scales[(ch * Self::BANDS + band) * 2 + 1] = table[i1];
                }
            }
        }
        let mut o = *position;
        for ssf in 0..self.subsubframes[sf] {
            for ch in channels.clone() {
                if b.bits_left() < 0 {
                    return false;
                }
                for band in 0..bands[ch] {
                    let abits = allocation[ch * Self::BANDS + band];
                    if abits > 7 {
                        for m in 0..8 {
                            self.quantized[m] = b.read_signed(abits - 3);
                        }
                    } else if abits > 0 {
                        if !self.block_code(abits, b) {
                            return false;
                        }
                    } else {
                        continue;
                    }
                    let t = if transitions {
                        self.transition_mode[Self::transition_index(sf, ch, band)]
                    } else {
                        0
                    };
                    let scale = scales[(ch * Self::BANDS + band) * 2 + usize::from(t != 0 && ssf >= t)];
                    let at = Self::index(ch, band) + o;
                    Self::dequantize(
                        &self.quantized,
                        tables::STEP_LOSSLESS[abits],
                        scale,
                        &mut self.subband,
                        at,
                        true,
                    );
                }
            }
            if (ssf == self.subsubframes[sf] - 1 || h.sync_every_subsubframe)
                && b.read(16) != 0xFFFF
            {
                return false;
            }
            o += 8;
        }
        *position = o;
        true
    }

    fn parse_x96(&mut self, h: &DtsCoreHeader, exss: bool, b: &mut MsbBits<'_>) -> bool {
        if !exss {
            self.x96.revision = b.int(4);
            if !(1..=8).contains(&self.x96.revision) {
                return false;
            }
            self.x96.crc_present = false;
            self.x96.channels = self.primary_channels;
            if !h.predictor_history {
                self.erase_x96_history();
            }
            if !self.parse_x96_frame_data(h, false, 0, b) {
                return false;
            }
            return Self::seek(b, h.frame_size * 8);
        }
        let start = b.position;
        if b.read(32) != X96_SYNC {
            return false;
        }
        let header_size = b.int(6) + 1;
        if !dts_crc::valid_bits(&self.source, start + 32, start + header_size * 8) {
            return false;
        }
        self.x96.revision = b.int(4);
        if !(1..=8).contains(&self.x96.revision) {
            return false;
        }
        self.x96.crc_present = b.bit();
        let sets = b.int(2) + 1;
        let sizes: Vec<usize> = (0..sets).map(|_| b.int(12) + 1).collect();
        let set_channels: Vec<usize> = (0..sets).map(|_| b.int(3) + 1).collect();
        if !Self::seek(b, start + header_size * 8) {
            return false;
        }
        if !h.predictor_history {
            self.erase_x96_history();
        }
        self.x96.channels = 0;
        let mut base = 0usize;
        for k in 0..sets {
            let set_start = b.position;
            if base + set_channels[k] <= self.primary_channels {
                self.x96.channels = base + set_channels[k];
                if !self.parse_x96_frame_data(h, true, base, b) {
                    return false;
                }
            }
            base += set_channels[k];
            if !Self::seek(b, set_start + sizes[k] * 8) {
                return false;
            }
        }
        true
    }

    fn parse_x96_frame_data(
        &mut self,
        h: &DtsCoreHeader,
        exss: bool,
        base: usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        if !self.parse_x96_coding_header(h, exss, base, b) {
            return false;
        }
        let mut position = 0usize;
        for sf in 0..self.subframes {
            if !self.parse_x96_subframe_header(h, base, b)
                || !self.parse_x96_subframe_audio(h, sf, base, &mut position, b)
            {
                return false;
            }
        }
        for ch in base..self.x96.channels {
            let mut active = self.subband_count[ch];
            if self.joint_index[ch] > 0 {
                active = active.max(self.subband_count[self.joint_index[ch] - 1]);
            }
            for band in 0..Self::X96_BANDS {
                let o = Self::x96_index(ch, band);
                if band >= self.x96.first_band && band < active {
                    for k in 0..Self::HISTORY {
                        self.x96_subband[o - Self::HISTORY + k] =
                            self.x96_subband[o + h.blocks - Self::HISTORY + k];
                    }
                } else {
                    for k in -(Self::HISTORY as isize)..(h.blocks as isize) {
                        self.x96_subband[(o as isize + k) as usize] = 0;
                    }
                }
            }
        }
        true
    }

    fn parse_x96_coding_header(
        &mut self,
        h: &DtsCoreHeader,
        exss: bool,
        base: usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        let start = b.position;
        let mut header_size = 0usize;
        if exss {
            header_size = b.int(7) + 1;
            if self.x96.crc_present
                && !dts_crc::valid_bits(&self.source, start, start + header_size * 8)
            {
                return false;
            }
        }
        self.x96.high_resolution = b.bit();
        if self.x96.revision < 8 {
            self.x96.first_band = b.int(5);
            if self.x96.first_band > 27 {
                return false;
            }
        } else {
            self.x96.first_band = Self::BANDS;
        }
        for ch in base..self.x96.channels {
            self.subband_count[ch] = b.int(6) + 1;
            if self.subband_count[ch] < Self::BANDS || self.subband_count[ch] > Self::X96_BANDS {
                return false;
            }
        }
        for ch in base..self.x96.channels {
            let mut n = b.int(3);
            if n > 0 && base > 0 {
                n += base - 1;
            }
            if n > self.x96.channels {
                return false;
            }
            self.joint_index[ch] = n;
        }
        for ch in base..self.x96.channels {
            self.scale_book[ch] = b.int(3);
            if self.scale_book[ch] >= 6 {
                return false;
            }
        }
        for ch in base..self.x96.channels {
            self.bit_allocation_book[ch] = b.int(3);
        }
        let qcount = if self.x96.high_resolution { 10 } else { 6 };
        for n in 0..qcount {
            for ch in base..self.x96.channels {
                self.quant_book[ch * 10 + n] = b.int(DtsCodebooks::SELECT_BITS[n]);
            }
        }
        if exss {
            return Self::seek(b, start + header_size * 8);
        }
        if h.crc_present {
            b.skip(16);
        }
        true
    }

    fn parse_x96_subframe_header(
        &mut self,
        h: &DtsCoreHeader,
        base: usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        if b.bits_left() < 0 {
            return false;
        }
        let first = self.x96.first_band;
        for ch in base..self.x96.channels {
            for band in first..self.subband_count[ch] {
                self.prediction_mode[ch * Self::X96_BANDS + band] = b.bit();
            }
        }
        for ch in base..self.x96.channels {
            for band in first..self.subband_count[ch] {
                if self.prediction_mode[ch * Self::X96_BANDS + band] {
                    self.prediction_vector[ch * Self::X96_BANDS + band] = b.int(12);
                }
            }
        }
        let high_res = self.x96.high_resolution;
        let books = &DtsCodebooks::get().quant[if high_res { 8 } else { 6 }];
        let max_abits = if high_res { 15isize } else { 7isize };
        for ch in base..self.x96.channels {
            let book = self.bit_allocation_book[ch];
            let mut abits = 0isize;
            for band in first..self.subband_count[ch] {
                if book < books.len() {
                    abits += books[book].decode(b) as isize;
                } else {
                    abits = b.int(if high_res { 4 } else { 3 }) as isize;
                }
                if abits < 0 || abits > max_abits {
                    return false;
                }
                self.bit_allocation[ch * Self::X96_BANDS + band] = abits as usize;
            }
        }
        for ch in base..self.x96.channels {
            let mut index = 0isize;
            for band in first..self.subband_count[ch] {
                let Some(s) = Self::scale(&mut index, self.scale_book[ch], b) else {
                    return false;
                };
                self.scale_factors[ch * Self::X96_BANDS + band] = s;
            }
        }
        if !self.parse_joint_scales(base..self.x96.channels, b) {
            return false;
        }
        if h.crc_present {
            b.skip(16);
        }
        true
    }

    fn parse_x96_subframe_audio(
        &mut self,
        h: &DtsCoreHeader,
        sf: usize,
        base: usize,
        position: &mut usize,
        b: &mut MsbBits<'_>,
    ) -> bool {
        let samples = self.subsubframes[sf] * 8;
        if *position + samples > h.blocks || b.bits_left() < 0 {
            return false;
        }
        let first = self.x96.first_band;
        for ch in base..self.x96.channels {
            for band in first..self.subband_count[ch] {
                let o = Self::x96_index(ch, band) + *position;
                let scale = self.scale_factors[ch * Self::X96_BANDS + band];
                match self.bit_allocation[ch * Self::X96_BANDS + band] {
                    0 => {
                        if scale <= 1 {
                            for n in 0..samples {
                                self.x96_subband[o + n] = 0;
                            }
                        } else {
                            for n in 0..samples {
                                let rnd = self.next_random();
                                self.x96_subband[o + n] = fixed::mul(rnd, scale, 31);
                            }
                        }
                    }
                    1 => {
                        let mut k = 0usize;
                        let count = self.subsubframes[sf].div_ceil(2);
                        for ssf in 0..count {
                            let vector = b.int(10) * 32;
                            let take = (samples - ssf * 16).min(16);
                            for n in 0..take {
                                self.x96_subband[o + k] = fixed::clip23_64(
                                    ((tables::HIGH_FREQ_VQ[vector + n] as i64) * scale as i64 + 8)
                                        >> 4,
                                );
                                k += 1;
                            }
                        }
                    }
                    _ => {}
                }
            }
        }

        let steps: &[i32] = if h.rate_index == 31 {
            &tables::STEP_LOSSLESS
        } else {
            &tables::STEP_LOSSY
        };
        let mut o = *position;
        for ssf in 0..self.subsubframes[sf] {
            for ch in base..self.x96.channels {
                if b.bits_left() < 0 {
                    return false;
                }
                for band in first..self.subband_count[ch] {
                    let alloc = self.bit_allocation[ch * Self::X96_BANDS + band];
                    if alloc < 2 {
                        continue;
                    }
                    let abits = alloc - 1;
                    if self.extract(abits, ch, b).is_none() {
                        return false;
                    }
                    let at = Self::x96_index(ch, band) + o;
                    let scale = self.scale_factors[ch * Self::X96_BANDS + band];
                    Self::dequantize(
                        &self.quantized,
                        steps[abits],
                        scale,
                        &mut self.x96_subband,
                        at,
                        false,
                    );
                }
            }
            if (ssf == self.subsubframes[sf] - 1 || h.sync_every_subsubframe)
                && b.read(16) != 0xFFFF
            {
                return false;
            }
            o += 8;
        }

        for ch in base..self.x96.channels {
            for band in first..self.subband_count[ch] {
                if self.prediction_mode[ch * Self::X96_BANDS + band] {
                    let at = Self::x96_index(ch, band) + *position;
                    let vector = self.prediction_vector[ch * Self::X96_BANDS + band];
                    Self::inverse_adpcm(&mut self.x96_subband, at, samples, vector);
                }
            }
        }
        for ch in base..self.x96.channels {
            if self.joint_index[ch] > 0 {
                let source = self.joint_index[ch] - 1;
                let end = self.subband_count[ch].max(self.subband_count[source]);
                for band in self.subband_count[ch]..end {
                    let to = Self::x96_index(ch, band) + *position;
                    let from = Self::x96_index(source, band) + *position;
                    let scale = self.joint_scales[ch * Self::X96_BANDS + band];
                    Self::joint(&mut self.x96_subband, to, from, samples, scale);
                }
            }
        }
        *position = o;
        true
    }

    fn next_random(&mut self) -> i32 {
        self.x96.random = 1_103_515_245u32
            .wrapping_mul(self.x96.random)
            .wrapping_add(12_345);
        ((self.x96.random & 0x7FFF_FFFF) as i32) - 0x4000_0000
    }
}
