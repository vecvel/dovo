//! DTS-UHD frame structure and metadata (ETSI TS 103 491 V1.2.1 clauses 5 to 7).

use std::collections::{HashMap, HashSet};

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::dts::framing::dts_crc;
use crate::decoders::audio::dts::uhd_loudness::DtsUhdStaticMetadata;
use crate::decoders::audio::dts::uhd_renderer::DtsUhdDirection;
use crate::decoders::audio::dts::uhd_tables;

pub fn bits_align(b: &mut MsbBits<'_>) {
    let rem = b.position & 7;
    if rem != 0 {
        b.skip(8 - rem);
    }
}

#[inline]
pub fn bits_uint(b: &mut MsbBits<'_>, n: usize) -> usize {
    if n == 0 {
        0
    } else {
        b.int(n.min(32))
    }
}

#[inline]
pub fn bits_var_len(b: &mut MsbBits<'_>, table: &[usize; 4], add: bool) -> usize {
    let mut index = 0usize;
    if b.bit() {
        index = 1;
        if b.bit() {
            index = if b.bit() { 3 } else { 2 };
        }
    }
    let width = table[index];
    if width == 0 {
        return 0;
    }
    let mut value = 0usize;
    if add {
        for &w in &table[..index] {
            value += 1usize << w;
        }
    }
    value + bits_uint(b, width)
}

#[inline]
pub fn ace_num_bits(v: usize) -> usize {
    if v == 0 {
        0
    } else {
        (usize::BITS - v.leading_zeros()) as usize
    }
}

#[derive(Clone, Copy, Debug)]
pub struct DtsUhdParameter {
    pub predefined: bool,
    pub present: bool,
    pub updated: bool,
}

impl DtsUhdParameter {
    pub const fn new(predefined: bool) -> Self {
        Self {
            predefined,
            present: false,
            updated: false,
        }
    }

    pub fn update(&mut self, b: &mut MsbBits<'_>, first: bool, bits: usize) -> Option<usize> {
        if first {
            self.present = b.bit();
            self.updated = if self.present {
                if self.predefined {
                    b.bit()
                } else {
                    true
                }
            } else {
                false
            };
        } else {
            self.updated = if self.present { b.bit() } else { false };
        }
        if self.updated {
            Some(bits_uint(b, bits))
        } else {
            None
        }
    }
}

pub mod dts_uhd_mask {
    use super::*;

    pub const LFE1: u32 = 0x8;
    pub const LFE2: u32 = 0x1000;

    pub const GEOMETRY: [&[DtsUhdDirection]; 20] = [
        &[DtsUhdDirection::new(0.0, 0.0)],
        &[DtsUhdDirection::new(-30.0, 0.0), DtsUhdDirection::new(30.0, 0.0)],
        &[DtsUhdDirection::new(-110.0, 0.0), DtsUhdDirection::new(110.0, 0.0)],
        &[DtsUhdDirection::new(0.0, -15.0)],
        &[DtsUhdDirection::new(180.0, 0.0)],
        &[DtsUhdDirection::new(-45.0, 45.0), DtsUhdDirection::new(45.0, 45.0)],
        &[DtsUhdDirection::new(-150.0, 0.0), DtsUhdDirection::new(150.0, 0.0)],
        &[DtsUhdDirection::new(0.0, 45.0)],
        &[DtsUhdDirection::new(0.0, 90.0)],
        &[DtsUhdDirection::new(-15.0, 0.0), DtsUhdDirection::new(15.0, 0.0)],
        &[DtsUhdDirection::new(-60.0, 0.0), DtsUhdDirection::new(60.0, 0.0)],
        &[DtsUhdDirection::new(-90.0, 0.0), DtsUhdDirection::new(90.0, 0.0)],
        &[DtsUhdDirection::new(0.0, -15.0)],
        &[DtsUhdDirection::new(-90.0, 45.0), DtsUhdDirection::new(90.0, 45.0)],
        &[DtsUhdDirection::new(180.0, 45.0)],
        &[DtsUhdDirection::new(-135.0, 45.0), DtsUhdDirection::new(135.0, 45.0)],
        &[DtsUhdDirection::new(0.0, -30.0)],
        &[DtsUhdDirection::new(-45.0, -30.0), DtsUhdDirection::new(45.0, -30.0)],
        &[DtsUhdDirection::new(-45.0, 60.0), DtsUhdDirection::new(45.0, 60.0)],
        &[DtsUhdDirection::new(-135.0, 60.0), DtsUhdDirection::new(135.0, 60.0)],
    ];

    #[inline]
    pub fn is_lfe(bit: usize) -> bool {
        bit == 3 || bit == 12
    }

    pub fn count(mask: u32) -> usize {
        let mut n = 0usize;
        for b in 0..20 {
            if ((mask >> b) & 1) == 1 {
                n += uhd_tables::CHANNELS_PER_MASK_BIT[b] as usize;
            }
        }
        n
    }

    pub fn channels(mask: u32) -> Vec<(usize, usize)> {
        let mut out = Vec::new();
        for b in 0..20 {
            if ((mask >> b) & 1) == 1 {
                for side in 0..(uhd_tables::CHANNELS_PER_MASK_BIT[b] as usize) {
                    out.push((b, side));
                }
            }
        }
        out
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(dead_code)]
pub enum DtsUhdPresentationSelection {
    DefaultPresentation,
    Selectable(usize),
    Objects(Vec<usize>),
}

#[derive(Clone, Copy, Debug)]
pub struct DtsUhdAudioChunk {
    pub index: usize,
    pub id: usize,
    pub offset: usize,
    pub size: usize,
}

#[derive(Clone, Copy, Debug)]
pub struct DtsUhdSmoothingParams {
    pub payload: usize,
    pub first_sync: Option<(usize, usize)>,
}

#[derive(Clone, Debug)]
pub struct DtsUhdFrame {
    pub sync: bool,
    pub full_channel_mix: bool,
    pub ftoc_bytes: usize,
    pub metadata_chunks: Vec<(usize, usize, bool)>,
    pub audio_chunks: Vec<DtsUhdAudioChunk>,
    pub audio_payload_offset: usize,
    pub audio_payload_size: usize,
    pub clock_rate: usize,
    pub sample_rate: usize,
    pub duration: usize,
    pub presentation_count: usize,
    pub presentation_mask: usize,
    pub explicit_list_present: usize,
    pub explicit_lists: Vec<usize>,
    pub selectable: Vec<bool>,
    pub selection: DtsUhdPresentationSelection,
    pub interactivity_limits: bool,
    pub smoothing: Option<DtsUhdSmoothingParams>,
}

#[derive(Clone, Debug)]
struct ChunkReg {
    index: usize,
    id: usize,
    size: usize,
    present: bool,
}

pub struct DtsUhdToc {
    pub requested_selection: DtsUhdPresentationSelection,
    synced: bool,
    selection: DtsUhdPresentationSelection,
    full_channel_mix: bool,
    clock_rate: usize,
    sample_rate: usize,
    duration: usize,
    interactivity_limits: bool,
    presentations: usize,
    selectable: Vec<bool>,
    list_present_by_presentation: Vec<usize>,
    explicit_lists: Vec<usize>,
    presentation_mask: usize,
    explicit_list_present: usize,
    smoothing_enabled: bool,
    chunks: Vec<ChunkReg>,
}

impl Default for DtsUhdToc {
    fn default() -> Self {
        Self::new()
    }
}

type NavigationResult = (Vec<(usize, usize, bool)>, Vec<DtsUhdAudioChunk>, usize);

impl DtsUhdToc {
    pub const SYNC_WORD: u32 = 0x4041_1BF2;
    pub const NON_SYNC_WORD: u32 = 0x71C4_42E8;

    pub fn new() -> Self {
        Self {
            requested_selection: DtsUhdPresentationSelection::DefaultPresentation,
            synced: false,
            selection: DtsUhdPresentationSelection::DefaultPresentation,
            full_channel_mix: false,
            clock_rate: 48000,
            sample_rate: 48000,
            duration: 1024,
            interactivity_limits: false,
            presentations: 1,
            selectable: vec![true],
            list_present_by_presentation: vec![0],
            explicit_lists: vec![0],
            presentation_mask: 1,
            explicit_list_present: 0,
            smoothing_enabled: false,
            chunks: Vec::new(),
        }
    }

    pub fn reset(&mut self) {
        self.synced = false;
        self.chunks.clear();
    }

    pub fn parse(&mut self, bytes: &[u8]) -> Option<DtsUhdFrame> {
        if bytes.len() < 8 {
            return None;
        }
        let mut b = MsbBits::new(bytes);
        let word = b.read(32);
        let sync = match word {
            Self::SYNC_WORD => true,
            Self::NON_SYNC_WORD => false,
            _ => return None,
        };
        if !sync && !self.synced {
            return None;
        }
        let ftoc_bytes = bits_var_len(&mut b, &[5, 8, 10, 12], true) + 1;
        if ftoc_bytes > bytes.len() {
            return None;
        }
        if sync {
            self.full_channel_mix = b.bit();
        }
        if (!self.full_channel_mix || sync)
            && (ftoc_bytes < 2 || !dts_crc::valid(bytes, 0, ftoc_bytes))
        {
            self.synced = false;
            return None;
        }
        if sync {
            if !self.full_channel_mix {
                let n = if b.bit() { 6 } else { 12 };
                b.skip(n);
            }
            let base = bits_uint(&mut b, 2);
            if base >= 3 {
                return None;
            }
            self.duration = [512, 480, 384][base] * (bits_uint(&mut b, 3) + 1);
            let clock = bits_uint(&mut b, 2);
            if clock >= 3 {
                return None;
            }
            self.clock_rate = [32000, 44100, 48000][clock];
            if b.bit() {
                b.skip(36);
            }
            self.sample_rate = self.clock_rate << bits_uint(&mut b, 2);
            if !self.full_channel_mix {
                b.skip(1);
                self.interactivity_limits = b.bit();
            } else {
                self.interactivity_limits = false;
            }
            self.presentations = if self.full_channel_mix {
                1
            } else {
                bits_var_len(&mut b, &[0, 2, 4, 5], true) + 1
            };
            self.selection = self.requested_selection.clone();
            self.synced = true;
        }
        self.read_presentations(&mut b, sync);
        let (md, audio, audio_offset) = self.read_navigation(&mut b, sync, ftoc_bytes)?;
        if sync {
            self.smoothing_enabled = b.bit();
        }
        let smoothing = if self.smoothing_enabled {
            let bits = 9 + 3 * bits_uint(&mut b, 2);
            let payload = bits_uint(&mut b, bits) + 1;
            let first_sync = if b.bit() {
                b.skip(2);
                let delay = bits_uint(&mut b, 8);
                Some((bits_uint(&mut b, bits - 2) * 4, delay))
            } else {
                None
            };
            Some(DtsUhdSmoothingParams { payload, first_sync })
        } else {
            None
        };
        let audio_size: usize = audio.iter().map(|a| a.size).sum();
        if smoothing.is_none() && audio_offset + audio_size > bytes.len() {
            return None;
        }
        Some(DtsUhdFrame {
            sync,
            full_channel_mix: self.full_channel_mix,
            ftoc_bytes,
            metadata_chunks: md,
            audio_chunks: audio,
            audio_payload_offset: audio_offset,
            audio_payload_size: audio_size,
            clock_rate: self.clock_rate,
            sample_rate: self.sample_rate,
            duration: self.duration,
            presentation_count: self.presentations,
            presentation_mask: self.presentation_mask,
            explicit_list_present: self.explicit_list_present,
            explicit_lists: self.explicit_lists.clone(),
            selectable: self.selectable.clone(),
            selection: self.selection.clone(),
            interactivity_limits: self.interactivity_limits,
            smoothing,
        })
    }

    fn read_presentations(&mut self, b: &mut MsbBits<'_>, sync: bool) {
        if sync {
            self.selectable = vec![false; self.presentations];
            self.explicit_lists = vec![0; self.presentations];
            self.list_present_by_presentation = vec![0; self.presentations];
            self.presentation_mask = 0;
            self.explicit_list_present = 0;
        }
        let (desired, all) = match self.selection {
            DtsUhdPresentationSelection::DefaultPresentation => (0usize, false),
            DtsUhdPresentationSelection::Selectable(n) => (n, false),
            DtsUhdPresentationSelection::Objects(_) => (0usize, true),
        };
        let mut counter = 0usize;
        for p in 0..self.presentations {
            if sync {
                self.selectable[p] = if self.full_channel_mix { true } else { b.bit() };
            }
            if !self.selectable[p] {
                self.list_present_by_presentation[p] = 0;
                continue;
            }
            let mut dependencies = 0usize;
            if sync {
                dependencies = if p > 0 { bits_uint(b, p) } else { 0 };
                let mut flags = 0usize;
                for u in 0..p {
                    if ((dependencies >> u) & 1) == 1 && b.bit() {
                        flags |= 1usize << u;
                    }
                }
                self.list_present_by_presentation[p] = flags;
            }
            let save = counter == desired;
            for u in 0..p {
                let mut value = 0usize;
                let mut update = true;
                if ((self.list_present_by_presentation[p] >> u) & 1) == 1 {
                    update = if sync { true } else { b.bit() };
                    if update {
                        value = bits_var_len(b, &[4, 8, 16, 32], true);
                    }
                }
                if save && update {
                    self.explicit_lists[u] = value;
                }
            }
            if sync && (save || all) {
                self.presentation_mask = dependencies | (1usize << p);
                self.explicit_list_present = self.list_present_by_presentation[p];
            }
            counter += 1;
        }
        if sync {
            if all {
                self.presentation_mask = (1usize << self.presentations) - 1;
                self.explicit_list_present = 0;
                self.explicit_lists.fill(0);
            } else if self.presentation_mask == 0 {
                if self.presentations == 1 && !self.selectable[0] {
                    self.presentation_mask = 1;
                } else if desired > 0 {
                    self.selection = DtsUhdPresentationSelection::DefaultPresentation;
                    self.presentation_mask = 1;
                }
            }
        }
    }

    fn read_navigation(
        &mut self,
        b: &mut MsbBits<'_>,
        sync: bool,
        ftoc_bytes: usize,
    ) -> Option<NavigationResult> {
        let md_count = if self.full_channel_mix {
            usize::from(sync)
        } else {
            bits_var_len(b, &[2, 4, 6, 8], true)
        };
        let mut md = Vec::with_capacity(md_count);
        let mut offset = ftoc_bytes;
        for _ in 0..md_count {
            let size = bits_var_len(b, &[6, 9, 12, 15], true);
            let crc = if self.full_channel_mix { false } else { b.bit() };
            md.push((offset, size, crc));
            offset += size;
        }
        let audio_offset = offset;
        let audio_count = if self.full_channel_mix {
            1
        } else {
            bits_var_len(b, &[2, 4, 6, 8], true)
        };
        if sync {
            self.chunks.clear();
        } else {
            for c in &mut self.chunks {
                c.present = false;
            }
        }
        let mut audio = Vec::with_capacity(audio_count);
        let mut cursor = 0usize;
        for _ in 0..audio_count {
            let index = if self.full_channel_mix {
                0
            } else {
                bits_var_len(b, &[2, 4, 6, 8], true)
            };
            let s = if let Some(pos) = self.chunks.iter().position(|c| c.index == index) {
                pos
            } else if let Some(pos) = self.chunks.iter().position(|c| !c.present && c.size == 0) {
                self.chunks[pos] = ChunkReg {
                    index,
                    id: 256,
                    size: 0,
                    present: true,
                };
                pos
            } else {
                self.chunks.push(ChunkReg {
                    index,
                    id: 256,
                    size: 0,
                    present: true,
                });
                self.chunks.len() - 1
            };
            self.chunks[s].present = true;
            let ids_present = if sync {
                true
            } else if self.full_channel_mix {
                false
            } else {
                b.bit()
            };
            if ids_present {
                self.chunks[s].id = bits_var_len(b, &[2, 4, 6, 8], true);
            }
            let id = self.chunks[s].id;
            let size = if id == 0 {
                0
            } else {
                bits_var_len(b, &[9, 11, 13, 16], true)
            };
            self.chunks[s].size = size;
            audio.push(DtsUhdAudioChunk {
                index,
                id,
                offset: cursor,
                size,
            });
            cursor += size;
        }
        for c in &mut self.chunks {
            if !c.present {
                c.size = 0;
            }
        }
        Some((md, audio, audio_offset))
    }
}

#[derive(Clone, Debug, Default)]
pub struct DtsUhdSmoothingBuffer {
    buffer: Vec<u8>,
    delay: usize,
    synced: bool,
}

impl DtsUhdSmoothingBuffer {
    pub const CAPACITY: usize = 256 * 1024;

    pub fn reset(&mut self) {
        self.buffer.clear();
        self.delay = 0;
        self.synced = false;
    }

    pub fn payload(
        &mut self,
        bytes: &[u8],
        frame: &DtsUhdFrame,
        params: DtsUhdSmoothingParams,
    ) -> Option<Vec<u8>> {
        let start = (frame.audio_payload_offset + 3) & !3;
        let end = (start + params.payload).min(bytes.len());
        if start > end {
            self.reset();
            return None;
        }
        if !self.synced {
            let first = params.first_sync?;
            if start + first.0 > end {
                return None;
            }
            self.buffer.clear();
            self.buffer.extend_from_slice(&bytes[(start + first.0)..end]);
            self.delay = first.1;
            self.synced = true;
            if self.delay > 0 {
                return None;
            }
        } else {
            if self.buffer.len() + (end - start) > Self::CAPACITY {
                self.reset();
                return None;
            }
            self.buffer.extend_from_slice(&bytes[start..end]);
            if self.delay > 0 {
                self.delay -= 1;
                if self.delay > 0 {
                    return None;
                }
            }
        }
        let need = frame.audio_payload_size;
        if need > self.buffer.len() {
            self.reset();
            return None;
        }
        let out = self.buffer[..need].to_vec();
        self.buffer.drain(..need);
        Some(out)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DtsUhdRepresentation {
    ChannelMask = 0,
    Matrix2D = 1,
    Matrix3D = 2,
    Binaural = 3,
    Ambisonic = 4,
    AudioTracks = 5,
    Object3D = 6,
    MonoMultiSource = 7,
}

impl DtsUhdRepresentation {
    pub fn from_raw(v: usize) -> Self {
        match v {
            0 => Self::ChannelMask,
            1 => Self::Matrix2D,
            2 => Self::Matrix3D,
            3 => Self::Binaural,
            4 => Self::Ambisonic,
            5 => Self::AudioTracks,
            6 => Self::Object3D,
            7 => Self::MonoMultiSource,
            _ => Self::ChannelMask,
        }
    }

    pub fn is_channel_mask(self) -> bool {
        matches!(
            self,
            Self::ChannelMask | Self::Matrix2D | Self::Matrix3D | Self::Binaural
        )
    }

    pub fn is_3d(self) -> bool {
        matches!(self, Self::Object3D | Self::MonoMultiSource)
    }
}

#[derive(Clone, Copy, Debug)]
pub struct DtsUhdSource {
    pub active: bool,
    pub azimuth: f32,
    pub elevation: f32,
    pub radius: f32,
    pub aux_radius: f32,
    pub spread: f32,
    pub spread_two: f32,
    radius_code: DtsUhdParameter,
    azimuth_code: DtsUhdParameter,
    elevation_code: DtsUhdParameter,
    aux_code: DtsUhdParameter,
    spread_one_code: DtsUhdParameter,
    spread_two_code: DtsUhdParameter,
}

impl Default for DtsUhdSource {
    fn default() -> Self {
        Self {
            active: false,
            azimuth: 0.0,
            elevation: 0.0,
            radius: 1.0,
            aux_radius: 1.0,
            spread: 0.0,
            spread_two: 0.0,
            radius_code: DtsUhdParameter::new(true),
            azimuth_code: DtsUhdParameter::new(false),
            elevation_code: DtsUhdParameter::new(true),
            aux_code: DtsUhdParameter::new(true),
            spread_one_code: DtsUhdParameter::new(true),
            spread_two_code: DtsUhdParameter::new(true),
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct DtsUhdRenderException {
    pub applicable: bool,
    pub mask: u32,
    pub channels: usize,
    pub matrix: Vec<i32>,
}

#[derive(Clone, Debug, Default)]
pub struct DtsUhdObjectPoint {
    pub gain: f32,
    pub sources: Vec<DtsUhdSource>,
    pub exception: Option<DtsUhdRenderException>,
}

#[derive(Clone, Debug)]
pub struct DtsUhdObject {
    pub id: usize,
    pub is_static: bool,
    pub active: bool,
    pub representation: DtsUhdRepresentation,
    pub type_descriptor: usize,
    pub chunk_index: usize,
    pub navigation_index: usize,
    pub channel_mask: u32,
    pub waveforms: usize,
    pub enhanced_renderer: bool,
    pub snap_cap: f32,
    pub excluded_speakers: u32,
    pub divergence_spread: bool,
    pub lambda: f32,
    pub exception_present: bool,
    pub ambisonic_order: usize,
    pub ambisonic_adaptor: Vec<f32>,
    pub points: Vec<DtsUhdObjectPoint>,
    gain_code: DtsUhdParameter,
    gain: f32,
    sources: Vec<DtsUhdSource>,
    exception: DtsUhdRenderException,
    lambda_code: DtsUhdParameter,
    pub group_references: Vec<usize>,
    pub group_mask: usize,
}

impl DtsUhdObject {
    pub fn new(id: usize) -> Self {
        Self {
            id,
            is_static: false,
            active: true,
            representation: DtsUhdRepresentation::ChannelMask,
            type_descriptor: 0,
            chunk_index: 0,
            navigation_index: 0,
            channel_mask: 0,
            waveforms: 0,
            enhanced_renderer: false,
            snap_cap: 0.0,
            excluded_speakers: 0,
            divergence_spread: false,
            lambda: 0.0,
            exception_present: false,
            ambisonic_order: 0,
            ambisonic_adaptor: Vec::new(),
            points: Vec::new(),
            gain_code: DtsUhdParameter::new(true),
            gain: 1.0,
            sources: Vec::new(),
            exception: DtsUhdRenderException::default(),
            lambda_code: DtsUhdParameter::new(true),
            group_references: Vec::new(),
            group_mask: 0,
        }
    }

    pub fn is_group(&self) -> bool {
        (224..256).contains(&self.id)
    }

    pub fn is_channel_mask(&self) -> bool {
        self.representation.is_channel_mask()
    }

    pub fn is_3d(&self) -> bool {
        self.representation.is_3d()
    }

    pub fn extract_group(&mut self, b: &mut MsbBits<'_>, start: bool) {
        if self.is_static && !start {
            return;
        }
        self.active = b.bit();
        let refs_updated = if start { true } else { b.bit() };
        if refs_updated {
            let count = bits_var_len(b, &[1, 3, 3, 4], true) + 1;
            self.group_references.clear();
            for _ in 0..count {
                let bits = if b.bit() { 8 } else { 4 };
                self.group_references.push(bits_uint(b, bits));
            }
        }
        if start || refs_updated || b.bit() {
            self.group_mask = bits_uint(b, self.group_references.len());
        }
        if b.bit() {
            let skip = bits_var_len(b, &[5, 7, 9, 11], true) + 1;
            b.skip(skip);
        }
    }

    pub fn extract_object(
        &mut self,
        b: &mut MsbBits<'_>,
        start: bool,
        duration: usize,
        output_mask: u32,
        limits: bool,
    ) {
        self.active = if self.id == 256 { true } else { b.bit() };
        if start {
            self.representation = DtsUhdRepresentation::from_raw(bits_uint(b, 3));
            if self.id == 256 {
                self.chunk_index = 0;
                self.navigation_index = 0;
                self.type_descriptor = 1;
            } else {
                b.skip(3); // importance
                self.type_descriptor = 0;
                if b.bit() {
                    let bits = if b.bit() { 3 } else { 5 };
                    self.type_descriptor = bits_uint(b, bits);
                }
                let chunk = bits_var_len(b, &[1, 4, 4, 8], true);
                if chunk < 256 {
                    self.chunk_index = chunk;
                }
                let navigation = bits_var_len(b, &[3, 3, 4, 8], true);
                if navigation < 256 {
                    self.navigation_index = navigation;
                }
                if b.bit() {
                    b.skip(6 + 1 + 1);
                }
                if b.bit() && limits && b.bit() {
                    b.skip(2 + 3 + if self.is_3d() { 6 } else { 0 });
                }
            }
            self.exception_present = false;
            if self.is_channel_mask() {
                let layout = if self.representation == DtsUhdRepresentation::Binaural {
                    1
                } else {
                    bits_uint(b, 4)
                };
                self.channel_mask = match layout {
                    14 => bits_uint(b, 16) as u32,
                    15 => b.read(32),
                    _ => uhd_tables::LAYOUT_MASKS[layout],
                };
                self.waveforms = dts_uhd_mask::count(self.channel_mask);
                self.exception_present = if layout < 2 { false } else { b.bit() };
            } else if self.is_3d() {
                self.waveforms = if self.representation == DtsUhdRepresentation::MonoMultiSource {
                    1
                } else {
                    bits_var_len(b, &[1, 3, 3, 4], true) + 1
                };
                self.exception_present = b.bit();
                self.enhanced_renderer = b.bit();
                self.snap_cap = 0.0;
                self.excluded_speakers = 0;
                self.divergence_spread = false;
                if self.enhanced_renderer {
                    self.divergence_spread = b.bit();
                    if b.bit() {
                        self.snap_cap = (12 * bits_uint(b, 5)).min(360) as f32;
                    }
                    self.excluded_speakers = bits_var_len(b, &[0, 12, 16, 20], false) as u32;
                    b.skip(1);
                }
            } else {
                self.waveforms = bits_var_len(b, &[1, 3, 3, 4], true) + 1;
                if self.representation == DtsUhdRepresentation::Ambisonic {
                    self.extract_ambisonics(b);
                }
                self.exception_present = b.bit();
            }
            self.sources = vec![
                DtsUhdSource::default();
                if self.is_3d() { self.waveforms } else { 0 }
            ];
            self.exception = DtsUhdRenderException::default();
        }
        self.extract_updates(b, start, duration, output_mask);
        if self.is_3d() || self.exception_present {
            if let Some(code) = self.lambda_code.update(b, start, 5) {
                self.lambda = uhd_tables::EXP_WINDOW_LAMBDA[code];
            } else if start {
                self.lambda = 0.0;
            }
        }
        if self.id < 256 && b.bit() {
            let skip = bits_var_len(b, &[7, 9, 11, 13], true) + 1;
            b.skip(skip);
        }
    }

    fn extract_ambisonics(&mut self, b: &mut MsbBits<'_>) {
        let indicator = bits_uint(b, 3);
        let w = self.waveforms;
        let mut acns: Vec<usize> = Vec::new();
        match indicator {
            1 | 2 => {
                self.ambisonic_order = 1;
                self.ambisonic_adaptor = vec![0.0; 4 * w];
                let order_acns: &[usize] = if indicator == 1 { &[0, 3, 1] } else { &[0, 3, 1, 2] };
                for (wave, &acn) in order_acns.iter().enumerate() {
                    if wave < w {
                        self.ambisonic_adaptor[acn * w + wave] = if acn == 0 {
                            2.0f32.sqrt()
                        } else {
                            1.0
                        };
                    }
                }
                return;
            }
            3 => {
                self.ambisonic_order = bits_uint(b, 2) + 1;
                let rows = (self.ambisonic_order + 1) * (self.ambisonic_order + 1);
                self.ambisonic_adaptor = vec![0.0; rows * w];
                for column in 0..w {
                    let mask = bits_uint(b, rows);
                    for row in 0..rows {
                        if ((mask >> row) & 1) == 1 {
                            let sign = if b.bit() { -1.0f32 } else { 1.0f32 };
                            self.ambisonic_adaptor[row * w + column] =
                                sign * 2.0 * uhd_tables::SCALE_FACTORS[bits_uint(b, 6)] as f32 / 32768.0;
                        }
                    }
                }
                return;
            }
            4 => {
                let m = w.saturating_sub(1) / 2;
                self.ambisonic_order = m;
                acns.push(0);
                for l in 1..=m {
                    acns.push(l * l);
                    acns.push(l * l + 2 * l);
                }
            }
            5 => {
                let m = (w.saturating_sub(2) / 2).max(1);
                self.ambisonic_order = m;
                acns.extend_from_slice(&[0, 1, 2, 3]);
                for l in 2..=m {
                    acns.push(l * l);
                    acns.push(l * l + 2 * l);
                }
            }
            6 => {
                const TABLE: [(usize, usize, isize); 9] = [
                    (8, 2, 1),
                    (12, 3, 1),
                    (15, 3, 2),
                    (16, 4, 1),
                    (20, 5, 1),
                    (21, 4, 2),
                    (24, 4, 3),
                    (27, 5, 2),
                    (32, 5, 3),
                ];
                if let Some(&(_, m, n)) = TABLE.iter().find(|&&(count, _, _)| count == w) {
                    self.ambisonic_order = m;
                    for l in 0..=m {
                        let li = l as isize;
                        for k in -li..=li {
                            if li <= n || k <= -li + n || k >= li - n {
                                acns.push((li * li + li + k) as usize);
                            }
                        }
                    }
                }
            }
            _ => {}
        }
        if acns.is_empty() {
            self.ambisonic_order = ((w as f32).sqrt().ceil() as usize).saturating_sub(1);
            acns = (0..w).collect();
        }
        let rows = (self.ambisonic_order + 1) * (self.ambisonic_order + 1);
        self.ambisonic_adaptor = vec![0.0; rows * w];
        for (wave, &acn) in acns.iter().enumerate() {
            if wave < w && acn < rows {
                self.ambisonic_adaptor[acn * w + wave] = 1.0;
            }
        }
    }

    fn extract_updates(&mut self, b: &mut MsbBits<'_>, start: bool, duration: usize, output_mask: u32) {
        let count = (duration >> 9).max(1);
        let full_output = output_mask & !(dts_uhd_mask::LFE1 | dts_uhd_mask::LFE2);
        let object_mask = if self.is_channel_mask() {
            self.channel_mask & !(dts_uhd_mask::LFE1 | dts_uhd_mask::LFE2)
        } else {
            0
        };
        let full_waveforms = if self.is_channel_mask() {
            dts_uhd_mask::count(object_mask)
        } else {
            self.waveforms
        };
        self.points.clear();
        for p in 0..count {
            let first = start && p == 0;
            let update = if first {
                true
            } else if self.id == 256 {
                false
            } else {
                b.bit()
            };
            if update {
                if let Some(code) = self.gain_code.update(b, first, 6) {
                    self.gain = uhd_tables::SCALE_FACTORS[code] as f32 / 32768.0;
                } else if first {
                    self.gain = 1.0;
                }
                if self.is_3d() {
                    self.extract_sources(b, first);
                }
                if self.exception_present {
                    self.extract_exception(b, start, full_output, object_mask, full_waveforms);
                }
            }
            self.points.push(DtsUhdObjectPoint {
                gain: self.gain,
                sources: self.sources.clone(),
                exception: if self.exception_present {
                    Some(self.exception.clone())
                } else {
                    None
                },
            });
        }
    }

    fn extract_sources(&mut self, b: &mut MsbBits<'_>, first: bool) {
        let mut count = self.waveforms;
        let mut index_bits = 0usize;
        if self.representation == DtsUhdRepresentation::MonoMultiSource {
            count = bits_var_len(b, &[2, 3, 4, 5], true) + 1;
            index_bits = ace_num_bits(count);
            let needed = 1usize << index_bits;
            if self.sources.len() < needed {
                self.sources.resize(needed, DtsUhdSource::default());
            }
            for s in &mut self.sources {
                s.active = false;
            }
        }
        for s in 0..count {
            let i = if self.representation == DtsUhdRepresentation::MonoMultiSource {
                bits_uint(b, index_bits)
            } else {
                s
            };
            if i >= self.sources.len() {
                return;
            }
            let mut src = self.sources[i];
            if first && self.type_descriptor == 17 {
                b.skip(3);
            }
            if let Some(code) = src.radius_code.update(b, first, 6) {
                src.radius = if code <= 32 {
                    code as f32 / 32.0
                } else {
                    1.0 + ((code - 32) as f32 / 8.0).powi(2)
                };
            } else if first {
                src.radius = 1.0;
            }
            if let Some(code) = src.azimuth_code.update(b, first, 8) {
                let mut a = -360isize + 3 * code as isize;
                if a == 219 {
                    a = 220;
                } else if a == -219 {
                    a = -220;
                }
                src.azimuth = a.min(357) as f32 / 2.0;
            } else if first {
                src.azimuth = 0.0;
            }
            if let Some(code) = src.elevation_code.update(b, first, 7) {
                src.elevation = (-180isize + 3 * code as isize).min(180) as f32 / 2.0;
            } else if first {
                src.elevation = 0.0;
            }
            if self.enhanced_renderer {
                if let Some(code) = src.aux_code.update(b, first, 6) {
                    src.aux_radius = if code <= 32 {
                        code as f32 / 32.0
                    } else {
                        1.0 + ((code - 32) as f32 / 8.0).powi(2)
                    };
                } else if !src.aux_code.present {
                    src.aux_radius = src.radius;
                }
                if let Some(code) = src.spread_one_code.update(b, first, 6) {
                    src.spread = if code < 7 { code * 3 } else { (code - 3) * 6 } as f32;
                } else if first {
                    src.spread = 0.0;
                }
                if let Some(code) = src.spread_two_code.update(b, first, 6) {
                    src.spread_two = if code < 7 { code * 3 } else { (code - 3) * 6 } as f32;
                } else if first {
                    src.spread_two = 0.0;
                }
            } else {
                src.aux_radius = src.radius;
            }
            src.active = true;
            self.sources[i] = src;
        }
    }

    fn extract_exception(
        &mut self,
        b: &mut MsbBits<'_>,
        start: bool,
        output_mask: u32,
        object_mask: u32,
        waveforms: usize,
    ) {
        if !start && !b.bit() {
            return;
        }
        if object_mask > 0 {
            b.skip(1);
        }
        let sets = bits_uint(b, 2) + 1;
        let mut result = DtsUhdRenderException::default();
        for _ in 0..sets {
            let signed = b.bit();
            let mask = bits_var_len(b, &[12, 16, 20, 32], false) as u32;
            let channels = dts_uhd_mask::count(mask);
            let superset = b.bit();
            let applicable = if superset {
                (mask & output_mask) == mask
            } else {
                mask == output_mask
            };
            let save = if applicable {
                !result.applicable || channels > result.channels
            } else {
                !result.applicable && channels > result.channels
            };
            let mut matrix = if save {
                vec![0i32; waveforms * channels]
            } else {
                Vec::new()
            };
            for w in 0..waveforms {
                let contributions = bits_uint(b, channels);
                for c in 0..channels {
                    if ((contributions >> c) & 1) == 1 {
                        let sign = if signed && b.bit() { -1i32 } else { 1i32 };
                        let value = sign * uhd_tables::SCALE_FACTORS[bits_uint(b, 6)];
                        if save {
                            matrix[w * channels + c] = value;
                        }
                    }
                }
            }
            if save {
                result = DtsUhdRenderException {
                    applicable,
                    mask,
                    channels,
                    matrix,
                };
            }
        }
        self.exception = result;
    }
}

#[derive(Clone, Debug, Default)]
pub struct DtsUhdPresentationMetadata {
    pub scales: Option<[f32; 4]>,
    static_present: bool,
    static_packets: usize,
    static_acquired: usize,
    pub objects: Vec<DtsUhdObject>,
    static_packet_bytes: usize,
    static_buffer: Vec<u8>,
    static_updated: bool,
    pub static_metadata: Option<DtsUhdStaticMetadata>,
}

impl DtsUhdPresentationMetadata {
    pub fn extract(
        &mut self,
        b: &mut MsbBits<'_>,
        frame: &DtsUhdFrame,
        presentation: usize,
        ids: &[usize],
        output_mask: u32,
    ) {
        let sync = frame.sync;
        let full = frame.full_channel_mix;
        if presentation < frame.selectable.len() && frame.selectable[presentation] {
            if sync {
                self.scales = None;
                if !full {
                    let mut values = [1.0f32; 4];
                    let mut derived = false;
                    for n in (0..4).rev() {
                        if b.bit() {
                            values[n] = 10.0f32.powf((bits_uint(b, 5) as isize - 25) as f32 / 20.0);
                            derived = true;
                        } else {
                            values[n] = if n == 3 { 1.0 } else { values[n + 1] };
                        }
                    }
                    self.scales = if derived { Some(values) } else { None };
                }
                self.static_present = b.bit();
            }
            if self.static_present {
                self.extract_static(b, sync, full);
            }
        } else {
            self.static_present = false;
        }
        self.extract_objects(b, frame, ids, output_mask);
    }

    fn extract_static(&mut self, b: &mut MsbBits<'_>, sync: bool, full: bool) {
        if sync {
            self.static_acquired = 0;
            self.static_packets = if full {
                1
            } else {
                bits_var_len(b, &[0, 6, 9, 12], true) + 1
            };
            if !full {
                self.static_packet_bytes = bits_var_len(b, &[5, 7, 9, 11], true) + 3;
                self.static_buffer = vec![0u8; self.static_packets * self.static_packet_bytes];
            }
            self.static_updated = if self.static_packets > 1 {
                b.bit()
            } else {
                true
            };
        }
        if self.static_acquired >= self.static_packets {
            return;
        }
        if full {
            self.static_acquired += 1;
            if let Some(parsed) = DtsUhdStaticMetadata::parse(b, true, false) {
                self.static_metadata = Some(parsed);
            }
            return;
        }
        let base = self.static_acquired * self.static_packet_bytes;
        for i in 0..self.static_packet_bytes {
            self.static_buffer[base + i] = bits_uint(b, 8) as u8;
        }
        self.static_acquired += 1;
        let incomplete = self.static_metadata.as_ref().map(|m| !m.complete).unwrap_or(true);
        if !(self.static_updated || incomplete) {
            return;
        }
        if self.static_acquired == self.static_packets || self.static_acquired == 1 {
            let mut r = MsbBits::new(&self.static_buffer);
            let first_only = self.static_acquired < self.static_packets;
            if let Some(parsed) = DtsUhdStaticMetadata::parse(&mut r, false, first_only) {
                if first_only
                    && let Some(known) = &mut self.static_metadata
                    && known.complete
                {
                    let mut combined = parsed.loudness;
                    if known.loudness.len() > 1 {
                        combined.extend_from_slice(&known.loudness[1..]);
                    }
                    known.loudness = combined;
                    return;
                }
                self.static_metadata = Some(parsed);
            }
        }
    }

    fn extract_objects(
        &mut self,
        b: &mut MsbBits<'_>,
        frame: &DtsUhdFrame,
        ids: &[usize],
        output_mask: u32,
    ) {
        let mut present = HashSet::new();
        if frame.sync {
            self.objects.clear();
            if !frame.full_channel_mix && b.bit() {
                b.skip(4 + 4 + 3);
            }
        }
        for &id in ids {
            if id < 224 && !b.bit() {
                let extended = b.bit();
                let skip = bits_var_len(b, &[8, 10, 12, 14], true) + 1;
                if extended {
                    b.skip(skip);
                    continue;
                }
            }
            let pos = self.objects.iter().position(|o| o.id == id);
            let start = pos.is_none();
            let idx = match pos {
                Some(i) => i,
                None => {
                    self.objects.push(DtsUhdObject::new(id));
                    self.objects.len() - 1
                }
            };
            present.insert(id);
            let o = &mut self.objects[idx];
            if start {
                o.is_static = if id == 256 { true } else { b.bit() };
            }
            if o.is_group() {
                o.extract_group(b, start);
            } else {
                o.extract_object(b, start, frame.duration, output_mask, frame.interactivity_limits);
            }
        }
        self.objects.retain(|o| present.contains(&o.id) || o.is_static);
    }

    pub fn apply_explicit_list(&mut self, mask: usize, ids: &[usize]) {
        for (n, &id) in ids.iter().enumerate() {
            if let Some(o) = self.objects.iter_mut().find(|o| o.id == id) {
                o.active = ((mask >> n) & 1) == 1;
            }
        }
    }

    pub fn playing_objects(&self) -> Vec<DtsUhdObject> {
        let mut activity: HashMap<usize, bool> =
            self.objects.iter().map(|o| (o.id, o.active)).collect();
        for group in self.objects.iter().rev() {
            if !group.is_group() {
                continue;
            }
            let on = activity.get(&group.id).copied().unwrap_or(false);
            for (n, &ref_id) in group.group_references.iter().enumerate() {
                if let Some(val) = activity.get_mut(&ref_id) {
                    *val = on && ((group.group_mask >> n) & 1) == 1;
                }
            }
        }
        self.objects
            .iter()
            .filter(|o| !o.is_group() && activity.get(&o.id).copied().unwrap_or(false))
            .cloned()
            .collect()
    }
}

#[derive(Clone, Debug, Default)]
pub struct DtsUhdMetadata {
    by_index: HashMap<usize, DtsUhdPresentationMetadata>,
}

impl DtsUhdMetadata {
    pub fn presentations(&self) -> Vec<&DtsUhdPresentationMetadata> {
        let mut keys: Vec<usize> = self.by_index.keys().copied().collect();
        keys.sort_unstable();
        keys.into_iter().filter_map(|k| self.by_index.get(&k)).collect()
    }

    pub fn reset(&mut self) {
        self.by_index.clear();
    }

    pub fn unpack(&mut self, bytes: &[u8], frame: &DtsUhdFrame, output_mask: u32) {
        if frame.sync {
            self.by_index.clear();
        }
        let mut b = MsbBits::new(bytes);
        let wanted = match &frame.selection {
            DtsUhdPresentationSelection::Objects(list) => Some(list.as_slice()),
            _ => None,
        };
        let mut matched = HashSet::<usize>::new();
        for &(offset, size, crc) in &frame.metadata_chunks {
            if size == 0 || offset + size > bytes.len() {
                continue;
            }
            if crc && !dts_crc::valid(bytes, offset, offset + size) {
                continue;
            }
            b.seek_to_bit(offset * 8);
            if bits_uint(&mut b, 8) != 0x01 {
                continue;
            }
            let presentation = bits_var_len(&mut b, &[0, 2, 4, 4], true);
            if presentation >= usize::BITS as usize || ((frame.presentation_mask >> presentation) & 1) == 0 {
                continue;
            }
            let ids: Vec<usize> = if !frame.full_channel_mix {
                let count = bits_var_len(&mut b, &[3, 4, 6, 8], true) + 1;
                (0..count)
                    .map(|_| {
                        let bits = if b.bit() { 8 } else { 4 };
                        bits_uint(&mut b, bits)
                    })
                    .collect()
            } else {
                vec![256]
            };
            let explicit_list = if let Some(w) = wanted {
                let mut mask = 0usize;
                for (n, &id) in ids.iter().enumerate() {
                    if w.contains(&id) && !matched.contains(&id) {
                        matched.insert(id);
                        mask |= 1usize << n;
                    }
                }
                if mask == 0 {
                    continue;
                }
                Some(mask)
            } else if presentation < frame.explicit_lists.len()
                && presentation < usize::BITS as usize
                && ((frame.explicit_list_present >> presentation) & 1) == 1
            {
                Some(frame.explicit_lists[presentation])
            } else {
                None
            };
            let md = self.by_index.entry(presentation).or_default();
            md.extract(&mut b, frame, presentation, &ids, output_mask);
            if let Some(el) = explicit_list {
                md.apply_explicit_list(el, &ids);
            }
        }
    }

    pub fn scale(&self, full_band: usize) -> f32 {
        let index = if full_band <= 2 {
            0
        } else if full_band <= 5 {
            1
        } else if full_band <= 7 {
            2
        } else {
            3
        };
        for p in self.presentations().into_iter().rev() {
            if let Some(s) = p.scales {
                return s[index];
            }
        }
        1.0
    }

    pub fn static_metadata(&self) -> Option<&DtsUhdStaticMetadata> {
        for p in self.presentations().into_iter().rev() {
            if let Some(s) = &p.static_metadata {
                return Some(s);
            }
        }
        None
    }
}
