//! DTS-UHD (DTS:X Profile 2 and 3) decoder (ETSI TS 103 491 V1.2.1 & Annex B MP4 `udts`).

use std::collections::{HashMap, HashSet};
use std::f32::consts::PI;

use crate::decoders::audio::bits::MsbBits;
use crate::decoders::audio::dts::lossless::{DtsLosslessDecoder, DtsUhdXllHeader};
use crate::decoders::audio::dts::uhd_ace::{AceBits, AceDecoder, AceStreamSetPcm};
use crate::decoders::audio::dts::uhd_loudness::DtsUhdLoudnessProcessor;
use crate::decoders::audio::dts::uhd_metadata::{
    bits_align, dts_uhd_mask, DtsUhdMetadata, DtsUhdObject, DtsUhdObjectPoint, DtsUhdRepresentation,
    DtsUhdSmoothingBuffer, DtsUhdSource, DtsUhdToc,
};
use crate::decoders::audio::dts::uhd_renderer::{
    ambisonic_decoder, spatial_gains, DtsUhdDirection, DtsUhdPanner, DtsUhdSmoother,
};
use crate::decoders::audio::dts::uhd_tables;
use crate::decoders::audio::speakers::speaker;
use crate::decoders::audio::{AudioDecoder, DynamicRange};

/// The DTSUHDSpecificBox (`udts`, ETSI TS 103 491 Annex B Table B-2).
#[derive(Clone, Debug)]
pub struct DtsUhdConfig {
    pub decoder_profile: usize,
    pub frame_duration: usize,
    pub max_payload: Option<usize>,
    pub presentation_count: usize,
    pub channel_mask: u32,
    pub base_sample_rate: usize,
    pub sample_rate: usize,
    pub representation: usize,
    pub stream_index: usize,
    pub presentation_tags: Vec<Option<Vec<u8>>>,
}

impl DtsUhdConfig {
    pub fn parse(data: &[u8]) -> Option<Self> {
        let bytes = if data.len() >= 8 && &data[4..8] == b"udts" {
            &data[8..]
        } else {
            data
        };
        if bytes.len() < 8 {
            return None;
        }
        let mut b = MsbBits::new(bytes);
        let decoder_profile = b.int(6) + 2;
        let frame_duration = 512usize << b.int(2);
        let payload_code = b.int(3);
        let max_payload = if payload_code < 7 {
            Some(2048usize << payload_code)
        } else {
            None
        };
        let presentation_count = b.int(5) + 1;
        let channel_mask = b.read(32);
        let base_sample_rate = if b.bit() { 48000 } else { 44100 };
        let sample_rate = base_sample_rate << b.int(2);
        let representation = b.int(3);
        let stream_index = b.int(3);
        b.skip(1);
        let tagged: Vec<bool> = (0..presentation_count).map(|_| b.bit()).collect();
        bits_align(&mut b);
        let mut tags = Vec::with_capacity(presentation_count);
        for present in tagged {
            if !present {
                tags.push(None);
                continue;
            }
            let start = b.position / 8;
            if start + 16 > bytes.len() {
                return None;
            }
            tags.push(Some(bytes[start..start + 16].to_vec()));
            b.skip(128);
        }
        Some(Self {
            decoder_profile,
            frame_duration,
            max_payload,
            presentation_count,
            channel_mask,
            base_sample_rate,
            sample_rate,
            representation,
            stream_index,
            presentation_tags: tags,
        })
    }

    pub fn layout(&self) -> DtsUhdLayout {
        const MAP: [u32; 32] = [
            0x1, 0x2, 0x2, 0x4, 0x4, 0x8, 0x10, 0x40, 0x40, 0x800, 0x800, 0x200, 0x200, 0x20,
            0x80, 0x20, 0x1000, 0x400, 0x400, 0x100, 0x2000, 0x2000, 0x4000, 0x8000, 0x8000,
            0x10000, 0x20000, 0x20000, 0x40000, 0x40000, 0x80000, 0x80000,
        ];
        let mut mask = 0u32;
        for (bit, &mapped) in MAP.iter().enumerate() {
            if ((self.channel_mask >> bit) & 1) == 1 {
                mask |= mapped;
            }
        }
        if mask == 0 || (mask & !0xFFFF) != 0 {
            DtsUhdLayout::Surround714
        } else {
            DtsUhdLayout::Mask(mask)
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DtsUhdLayout {
    Mask(u32),
    Surround714,
}

#[derive(Clone, Copy, Debug)]
struct LayoutSpeaker {
    speaker: u32,
    direction: DtsUhdDirection,
    bit: usize,
    side: usize,
}

fn speaker_rank(sp: u32) -> usize {
    match sp {
        speaker::LEFT => 0,
        speaker::RIGHT => 1,
        speaker::CENTER => 2,
        speaker::LFE => 3,
        speaker::LEFT_SURROUND => 4,
        speaker::RIGHT_SURROUND => 5,
        speaker::REAR_SURROUND_LEFT => 6,
        speaker::REAR_SURROUND_RIGHT => 7,
        speaker::LEFT_WIDE => 8,
        speaker::RIGHT_WIDE => 9,
        speaker::LEFT_SURROUND_DIRECT => 10,
        speaker::RIGHT_SURROUND_DIRECT => 11,
        speaker::LEFT_CENTER => 12,
        speaker::RIGHT_CENTER => 13,
        speaker::CENTER_SURROUND => 14,
        speaker::VERTICAL_HEIGHT_LEFT => 15,
        speaker::VERTICAL_HEIGHT_RIGHT => 16,
        speaker::VERTICAL_HEIGHT_CENTER => 17,
        speaker::LEFT_TOP_MIDDLE => 18,
        speaker::RIGHT_TOP_MIDDLE => 19,
        speaker::TOP_CENTER_SURROUND => 20,
        speaker::LEFT_TOP_REAR | speaker::TOP_BACK_LEFT => 21,
        speaker::RIGHT_TOP_REAR | speaker::TOP_BACK_RIGHT => 22,
        speaker::CENTER_TOP_REAR | speaker::TOP_BACK_CENTER => 23,
        speaker::LFE2 => 24,
        _ => 99,
    }
}

impl DtsUhdLayout {
    fn choose(objects: &[RenderObject]) -> Option<Self> {
        if objects.is_empty() {
            return None;
        }
        let mut union = 0u32;
        for o in objects {
            if !o.is_channel_mask() || (o.channel_mask & !0xFFFF) != 0 {
                return Some(Self::Surround714);
            }
            union |= o.channel_mask;
        }
        if union == 0 {
            None
        } else {
            Some(Self::Mask(union))
        }
    }

    fn direct(bit: usize, side: usize, has_surround: bool) -> Option<u32> {
        match bit {
            0 => Some(speaker::CENTER),
            1 => Some(if side == 0 { speaker::LEFT } else { speaker::RIGHT }),
            2 => Some(if side == 0 {
                speaker::LEFT_SURROUND
            } else {
                speaker::RIGHT_SURROUND
            }),
            3 | 12 => Some(speaker::LFE),
            4 => Some(speaker::CENTER_SURROUND),
            5 => Some(if side == 0 {
                speaker::VERTICAL_HEIGHT_LEFT
            } else {
                speaker::VERTICAL_HEIGHT_RIGHT
            }),
            6 => Some(if side == 0 {
                speaker::REAR_SURROUND_LEFT
            } else {
                speaker::REAR_SURROUND_RIGHT
            }),
            7 => Some(speaker::VERTICAL_HEIGHT_CENTER),
            8 => Some(speaker::TOP_CENTER_SURROUND),
            9 => Some(if side == 0 {
                speaker::LEFT_CENTER
            } else {
                speaker::RIGHT_CENTER
            }),
            10 => Some(if side == 0 {
                speaker::LEFT_WIDE
            } else {
                speaker::RIGHT_WIDE
            }),
            11 => Some(match (has_surround, side) {
                (true, 0) => speaker::LEFT_SURROUND_DIRECT,
                (true, _) => speaker::RIGHT_SURROUND_DIRECT,
                (false, 0) => speaker::LEFT_SURROUND,
                (false, _) => speaker::RIGHT_SURROUND,
            }),
            13 => Some(if side == 0 {
                speaker::LEFT_TOP_MIDDLE
            } else {
                speaker::RIGHT_TOP_MIDDLE
            }),
            14 => Some(speaker::CENTER_TOP_REAR),
            15 => Some(if side == 0 {
                speaker::LEFT_TOP_REAR
            } else {
                speaker::RIGHT_TOP_REAR
            }),
            _ => None,
        }
    }

    fn table(self) -> Vec<LayoutSpeaker> {
        match self {
            Self::Surround714 => {
                const ENTRIES: [(u32, usize, usize); 12] = [
                    (speaker::LEFT, 1, 0),
                    (speaker::RIGHT, 1, 1),
                    (speaker::CENTER, 0, 0),
                    (speaker::LFE, 3, 0),
                    (speaker::LEFT_SURROUND, 11, 0),
                    (speaker::RIGHT_SURROUND, 11, 1),
                    (speaker::REAR_SURROUND_LEFT, 6, 0),
                    (speaker::REAR_SURROUND_RIGHT, 6, 1),
                    (speaker::VERTICAL_HEIGHT_LEFT, 5, 0),
                    (speaker::VERTICAL_HEIGHT_RIGHT, 5, 1),
                    (speaker::LEFT_TOP_REAR, 15, 0),
                    (speaker::RIGHT_TOP_REAR, 15, 1),
                ];
                ENTRIES
                    .iter()
                    .map(|&(sp, bit, side)| LayoutSpeaker {
                        speaker: sp,
                        direction: dts_uhd_mask::GEOMETRY[bit][side],
                        bit,
                        side,
                    })
                    .collect()
            }
            Self::Mask(mask) => {
                let mut out: Vec<LayoutSpeaker> = Vec::new();
                let has_surround = (mask & 0x4) != 0;
                for (bit, side) in dts_uhd_mask::channels(mask) {
                    let Some(s) = Self::direct(bit, side, has_surround) else {
                        continue;
                    };
                    if out.iter().any(|existing| existing.speaker == s) {
                        continue;
                    }
                    out.push(LayoutSpeaker {
                        speaker: s,
                        direction: dts_uhd_mask::GEOMETRY[bit][side],
                        bit,
                        side,
                    });
                }
                out.sort_by_key(|entry| (speaker_rank(entry.speaker), entry.speaker));
                out
            }
        }
    }
}

enum ChunkAudio<'a> {
    Ace(&'a [AceStreamSetPcm]),
    Xll(&'a [Vec<f32>]),
}

#[derive(Clone)]
struct RenderObject {
    id: usize,
    representation: DtsUhdRepresentation,
    chunk_index: usize,
    navigation_index: usize,
    channel_mask: u32,
    waveform_count: usize,
    snap_cap: f32,
    excluded: u32,
    divergence: bool,
    lambda: f32,
    ambisonic_order: usize,
    ambisonic_adaptor: Vec<f32>,
    points: Vec<DtsUhdObjectPoint>,
}

struct Wave<'a> {
    samples: &'a [f32],
    scale: f32,
    channel: Option<(usize, usize)>,
}

impl RenderObject {
    fn from_object(o: DtsUhdObject) -> Self {
        Self {
            id: o.id,
            representation: o.representation,
            chunk_index: o.chunk_index,
            navigation_index: o.navigation_index,
            channel_mask: o.channel_mask,
            waveform_count: o.waveforms,
            snap_cap: o.snap_cap,
            excluded: o.excluded_speakers,
            divergence: o.divergence_spread,
            lambda: o.lambda,
            ambisonic_order: o.ambisonic_order,
            ambisonic_adaptor: o.ambisonic_adaptor,
            points: o.points,
        }
    }

    fn is_channel_mask(&self) -> bool {
        self.representation.is_channel_mask()
    }

    fn is_point_source(&self) -> bool {
        self.representation.is_3d()
    }

    fn has_applicable_exception(&self) -> bool {
        self.points
            .iter()
            .any(|p| p.exception.as_ref().is_some_and(|e| e.applicable))
    }

    fn waveforms<'a>(&self, audio: ChunkAudio<'a>) -> Vec<Wave<'a>> {
        match audio {
            ChunkAudio::Ace(sets) => {
                if self.navigation_index >= sets.len() {
                    return Vec::new();
                }
                self.waveforms_in_set(&sets[self.navigation_index])
            }
            ChunkAudio::Xll(channels) => {
                let first = self.navigation_index;
                if self.is_channel_mask() {
                    return dts_uhd_mask::channels(self.channel_mask)
                        .into_iter()
                        .enumerate()
                        .filter_map(|(k, c)| {
                            channels.get(first + k).map(|s| Wave {
                                samples: s.as_slice(),
                                scale: 1.0,
                                channel: Some(c),
                            })
                        })
                        .collect();
                }
                if first >= channels.len() {
                    return Vec::new();
                }
                let end = (first + self.waveform_count).min(channels.len());
                channels[first..end]
                    .iter()
                    .map(|s| Wave {
                        samples: s.as_slice(),
                        scale: 1.0,
                        channel: None,
                    })
                    .collect()
            }
        }
    }

    fn waveforms_in_set<'a>(&self, set: &'a AceStreamSetPcm) -> Vec<Wave<'a>> {
        const FULL: f32 = 1.0 / 32768.0;
        if self.is_channel_mask() {
            let channels = dts_uhd_mask::channels(self.channel_mask);
            let singles = channels
                .iter()
                .filter(|&&(bit, _)| {
                    !dts_uhd_mask::is_lfe(bit) && uhd_tables::CHANNELS_PER_MASK_BIT[bit] == 1
                })
                .count();
            let typed = singles == set.mono_count;
            let mut mono = 0usize;
            let mut stereo = set.mono_count;
            let mut lfe = 0usize;
            let mut sequential = 0usize;
            let mut out = Vec::new();
            for (bit, side) in channels {
                if dts_uhd_mask::is_lfe(bit) {
                    if let Some(samples) = set.lfe.get(lfe) {
                        out.push(Wave {
                            samples: samples.as_slice(),
                            scale: 1.0,
                            channel: Some((bit, side)),
                        });
                    }
                    lfe += 1;
                    continue;
                }
                let index = if typed {
                    if uhd_tables::CHANNELS_PER_MASK_BIT[bit] == 1 {
                        let i = mono;
                        mono += 1;
                        i
                    } else {
                        let i = stereo;
                        stereo += 1;
                        i
                    }
                } else {
                    let i = sequential;
                    sequential += 1;
                    i
                };
                if let Some(samples) = set.full.get(index) {
                    out.push(Wave {
                        samples: samples.as_slice(),
                        scale: FULL,
                        channel: Some((bit, side)),
                    });
                }
            }
            return out;
        }
        set.full
            .iter()
            .take(self.waveform_count)
            .map(|s| Wave {
                samples: s.as_slice(),
                scale: FULL,
                channel: None,
            })
            .collect()
    }
}

#[derive(Clone)]
struct RenderPlan {
    objects: Vec<RenderObject>,
    points: usize,
    samples_per_point: usize,
    ace_frames: usize,
    scale: f32,
}

struct SpatialRenderer {
    layout: DtsUhdLayout,
    table: Vec<LayoutSpeaker>,
    speakers: Vec<u32>,
    full_band: Vec<usize>,
    panners: HashMap<u32, DtsUhdPanner>,
    decoders: HashMap<usize, Vec<f32>>,
}

impl SpatialRenderer {
    fn new(layout: DtsUhdLayout) -> Self {
        let table = layout.table();
        let speakers: Vec<u32> = table.iter().map(|s| s.speaker).collect();
        let full_band: Vec<usize> = table
            .iter()
            .enumerate()
            .filter_map(|(i, s)| (s.speaker != speaker::LFE).then_some(i))
            .collect();
        Self {
            layout,
            table,
            speakers,
            full_band,
            panners: HashMap::new(),
            decoders: HashMap::new(),
        }
    }

    fn pan(&mut self, direction: DtsUhdDirection, excluded: u32) -> Vec<f32> {
        let width = self.table.len();
        let (panner, spks) = self.panner_and_speakers(excluded);
        let gains = panner.pan(direction);
        let mut g = vec![0.0f32; width];
        for (i, &v) in gains.iter().enumerate() {
            if i < spks.len() {
                g[spks[i]] = v;
            }
        }
        g
    }

    fn panner_and_speakers(&mut self, excluded: u32) -> (&DtsUhdPanner, Vec<usize>) {
        let usable: Vec<usize> = self
            .full_band
            .iter()
            .copied()
            .filter(|&idx| ((excluded >> self.table[idx].bit) & 1) == 0)
            .collect();
        let usable_empty = usable.is_empty();
        let spks = if usable_empty {
            self.full_band.clone()
        } else {
            usable
        };
        let key = if spks.len() == self.full_band.len() && usable_empty {
            0
        } else {
            excluded
        };
        if !self.panners.contains_key(&key) {
            let dirs: Vec<DtsUhdDirection> = spks.iter().map(|&i| self.table[i].direction).collect();
            self.panners.insert(key, DtsUhdPanner::new(&dirs));
        }
        (self.panners.get(&key).unwrap(), spks)
    }

    fn index(&self, bit: usize, side: usize) -> Option<usize> {
        if dts_uhd_mask::is_lfe(bit) {
            return self.table.iter().position(|s| s.speaker == speaker::LFE);
        }
        if let Some(pos) = self
            .table
            .iter()
            .position(|s| s.bit == bit && s.side == side)
        {
            return Some(pos);
        }
        if let DtsUhdLayout::Mask(m) = self.layout
            && let Some(s) = DtsUhdLayout::direct(bit, side, (m & 0x4) != 0)
        {
            return self.table.iter().position(|entry| entry.speaker == s);
        }
        None
    }

    fn gains(
        &mut self,
        object: &RenderObject,
        point: usize,
        wave_channels: &[Option<(usize, usize)>],
        scale: f32,
    ) -> Vec<f32> {
        let width = self.table.len();
        let waveforms = wave_channels.len();
        let mut g = vec![0.0f32; waveforms * width];
        if object.points.is_empty() {
            return g;
        }
        let pt = &object.points[point.min(object.points.len() - 1)];
        let level = pt.gain * scale;

        if object.is_channel_mask() {
            let full_channels: Vec<(usize, usize)> = dts_uhd_mask::channels(object.channel_mask)
                .into_iter()
                .filter(|&(bit, _)| !dts_uhd_mask::is_lfe(bit))
                .collect();
            let exception = pt.exception.as_ref().filter(|e| e.applicable);
            let re_channels = exception
                .map(|e| dts_uhd_mask::channels(e.mask))
                .unwrap_or_default();
            for (w, ch_opt) in wave_channels.iter().enumerate() {
                let Some(c) = *ch_opt else {
                    continue;
                };
                if dts_uhd_mask::is_lfe(c.0) {
                    if let Some(o) = self.index(c.0, 0) {
                        g[w * width + o] = level;
                    }
                    continue;
                }
                if let Some(e) = exception
                    && let Some(full_idx) = full_channels.iter().position(|&fc| fc == c)
                    && (full_idx + 1) * e.channels <= e.matrix.len()
                {
                    for (k, &rc) in re_channels.iter().enumerate() {
                        let coeff = e.matrix[full_idx * e.channels + k] as f32 / 32768.0;
                        if coeff == 0.0 {
                            continue;
                        }
                        if let Some(o) = self.index(rc.0, rc.1) {
                            g[w * width + o] += coeff * level;
                        } else {
                            let p = self.pan(dts_uhd_mask::GEOMETRY[rc.0][rc.1], 0);
                            for o in 0..width {
                                g[w * width + o] += coeff * level * p[o];
                            }
                        }
                    }
                    continue;
                }
                if let Some(o) = self.index(c.0, c.1) {
                    g[w * width + o] = level;
                } else {
                    let p = self.pan(dts_uhd_mask::GEOMETRY[c.0][c.1], 0);
                    for o in 0..width {
                        g[w * width + o] = level * p[o];
                    }
                }
            }
            return g;
        }

        if let Some(e) = pt.exception.as_ref().filter(|e| e.applicable) {
            let re_channels = dts_uhd_mask::channels(e.mask);
            let rows = waveforms.min(e.matrix.len() / e.channels.max(1));
            for w in 0..rows {
                for (k, &rc) in re_channels.iter().enumerate() {
                    let coeff = e.matrix[w * e.channels + k] as f32 / 32768.0;
                    if coeff == 0.0 {
                        continue;
                    }
                    if let Some(o) = self.index(rc.0, rc.1) {
                        g[w * width + o] += coeff * level;
                    }
                }
            }
            return g;
        }

        match object.representation {
            DtsUhdRepresentation::Object3D | DtsUhdRepresentation::MonoMultiSource => {
                let all_dirs: Vec<DtsUhdDirection> =
                    self.table.iter().map(|s| s.direction).collect();
                let (panner, spks) = self.panner_and_speakers(object.excluded);
                let local_fb: Vec<usize> = (0..spks.len()).collect();
                let spk_dirs: Vec<DtsUhdDirection> =
                    spks.iter().map(|&idx| all_dirs[idx]).collect();
                for (i, source) in pt.sources.iter().enumerate() {
                    if !source.active {
                        continue;
                    }
                    let w = if object.representation == DtsUhdRepresentation::MonoMultiSource {
                        0
                    } else {
                        i
                    };
                    if w >= waveforms {
                        continue;
                    }
                    let mut p = vec![0.0f32; width];
                    if object.snap_cap > 0.0 {
                        if let Some(snapped) = Self::snap(source, object.snap_cap, &spks, &spk_dirs)
                        {
                            p[snapped] = 1.0;
                        } else {
                            let local = spatial_gains(
                                panner,
                                source,
                                object.divergence,
                                spks.len(),
                                &local_fb,
                            );
                            for (k, &v) in local.iter().enumerate() {
                                p[spks[k]] = v;
                            }
                        }
                    } else {
                        let local = spatial_gains(
                            panner,
                            source,
                            object.divergence,
                            spks.len(),
                            &local_fb,
                        );
                        for (k, &v) in local.iter().enumerate() {
                            p[spks[k]] = v;
                        }
                    }
                    for o in 0..width {
                        g[w * width + o] += level * p[o];
                    }
                }
            }
            DtsUhdRepresentation::Ambisonic => {
                let order = object.ambisonic_order.min(5);
                let rows = (order + 1) * (order + 1);
                if object.ambisonic_adaptor.len() >= rows * waveforms {
                    let fb_count = self.full_band.len();
                    if !self.decoders.contains_key(&order) {
                        let (panner, _) = self.panner_and_speakers(0);
                        let dec = ambisonic_decoder(order, panner, fb_count);
                        self.decoders.insert(order, dec);
                    }
                    let decoder = self.decoders.get(&order).unwrap();
                    for w in 0..waveforms {
                        for (k, &o) in self.full_band.iter().enumerate() {
                            let mut v = 0.0f32;
                            for acn in 0..rows {
                                v += decoder[k * rows + acn]
                                    * object.ambisonic_adaptor[acn * waveforms + w];
                            }
                            g[w * width + o] = level * v;
                        }
                    }
                }
            }
            _ => {}
        }
        g
    }

    fn snap(
        s: &DtsUhdSource,
        cap: f32,
        speakers: &[usize],
        dirs: &[DtsUhdDirection],
    ) -> Option<usize> {
        let cartesian = |az: f32, el: f32| -> [f32; 3] {
            let a = az * PI / 180.0;
            let e = el * PI / 180.0;
            [a.sin() * e.cos(), e.sin(), -a.cos() * e.cos()]
        };
        let d = cartesian(s.azimuth, s.elevation);
        let mut best: Option<(usize, f32)> = None;
        for (&spk, dir) in speakers.iter().zip(dirs.iter()) {
            let sd = cartesian(dir.azimuth, dir.elevation);
            let dot = sd[0] * d[0] + sd[1] * d[1] + sd[2] * d[2];
            if best.is_none_or(|b| dot > b.1) {
                best = Some((spk, dot));
            }
        }
        let (nearest, dot) = best?;
        let angle = dot.clamp(-1.0, 1.0).acos() * 180.0 / PI;
        if angle <= cap / 2.0 {
            Some(nearest)
        } else {
            None
        }
    }
}

pub struct DtsUhdDecoder {
    pub sample_rate: f64,
    pub channels: usize,
    toc: DtsUhdToc,
    metadata: DtsUhdMetadata,
    ace: HashMap<usize, AceDecoder>,
    lossless: DtsLosslessDecoder,
    xll_header: Option<DtsUhdXllHeader>,
    xll_carry: HashMap<usize, Vec<Vec<Vec<i32>>>>,
    xll_delay: HashMap<usize, Vec<Vec<f32>>>,
    smoothing: DtsUhdSmoothingBuffer,
    loudness: DtsUhdLoudnessProcessor,
    renderer: SpatialRenderer,
    previous_plan: Option<RenderPlan>,
    last_gains: HashMap<usize, Vec<f32>>,
    smoothers: HashMap<usize, Vec<DtsUhdSmoother>>,
    pcm: Vec<f32>,
    planar: Vec<f32>,
    loudness_target: Option<f32>,
    dynamic_range: Option<DynamicRange>,
    pts_offset_ns: i64,
}

impl DtsUhdDecoder {
    pub const RENDER_MASK: u32 = 0x1 | 0x2 | 0x800 | 0x40 | 0x20 | 0x8000;

    pub fn new(sample_rate: f64, channels: usize) -> Option<Self> {
        let initial = match channels {
            0..=2 => DtsUhdLayout::Mask(0x2),
            3..=6 => DtsUhdLayout::Mask(0xF),
            7..=8 => DtsUhdLayout::Mask(0x84B),
            9..=10 => DtsUhdLayout::Mask(0x802F),
            _ => DtsUhdLayout::Surround714,
        };
        Self::with_layout(initial, sample_rate)
    }

    pub fn from_config(config: &[u8]) -> Option<Self> {
        let c = DtsUhdConfig::parse(config)?;
        let initial = if c.representation > 3 {
            DtsUhdLayout::Surround714
        } else {
            c.layout()
        };
        Self::with_layout(initial, c.sample_rate as f64)
    }

    fn with_layout(layout: DtsUhdLayout, rate: f64) -> Option<Self> {
        let r = if rate > 0.0 { rate } else { 48000.0 };
        let renderer = SpatialRenderer::new(layout);
        let ch = renderer.speakers.len();
        if ch == 0 {
            return None;
        }
        Some(Self {
            sample_rate: r,
            channels: ch,
            toc: DtsUhdToc::new(),
            metadata: DtsUhdMetadata::default(),
            ace: HashMap::new(),
            lossless: DtsLosslessDecoder::new(),
            xll_header: None,
            xll_carry: HashMap::new(),
            xll_delay: HashMap::new(),
            smoothing: DtsUhdSmoothingBuffer::default(),
            loudness: DtsUhdLoudnessProcessor::default(),
            renderer,
            previous_plan: None,
            last_gains: HashMap::new(),
            smoothers: HashMap::new(),
            pcm: Vec::new(),
            planar: Vec::new(),
            loudness_target: None,
            dynamic_range: None,
            pts_offset_ns: 0,
        })
    }

    pub fn is_uhd(packet: &[u8]) -> bool {
        if packet.len() < 4 {
            return false;
        }
        let word = u32::from_be_bytes([packet[0], packet[1], packet[2], packet[3]]);
        word == DtsUhdToc::SYNC_WORD || word == DtsUhdToc::NON_SYNC_WORD
    }

    /// The default presentation's long-term loudness from the stream's loudness metadata.
    pub fn stated_loudness(&self) -> Option<f32> {
        self.metadata.static_metadata().map(|m| m.presentation_loudness())
    }

    /// Normalisation target and compression profile applied to the rendered output.
    pub fn set_loudness(&mut self, target_lkfs: Option<f32>, profile: Option<DynamicRange>) {
        self.loudness_target = target_lkfs;
        self.dynamic_range = profile;
    }

    pub fn speakers_slice(&self) -> &[u32] {
        &self.renderer.speakers
    }

    pub(crate) fn last_pcm(&self, len: usize) -> &[f32] {
        &self.pcm[..len]
    }

    pub fn reset(&mut self) {
        self.toc.reset();
        self.metadata.reset();
        for decoder in self.ace.values_mut() {
            decoder.reset();
        }
        self.ace.clear();
        self.xll_carry.clear();
        self.xll_delay.clear();
        self.smoothing.reset();
        self.loudness.reset();
        self.previous_plan = None;
        self.last_gains.clear();
        self.smoothers.clear();
        self.pts_offset_ns = 0;
    }

    pub fn decode_packet(&mut self, bytes: &[u8]) -> Option<&[f32]> {
        self.pts_offset_ns = 0;
        let frame = self.toc.parse(bytes)?;
        self.metadata.unpack(bytes, &frame, Self::RENDER_MASK);
        let playing: Vec<RenderObject> = self
            .metadata
            .presentations()
            .into_iter()
            .flat_map(|p| p.playing_objects())
            .map(RenderObject::from_object)
            .collect();

        let payload: Vec<u8>;
        let payload_slice: &[u8] = if let Some(params) = frame.smoothing {
            payload = self.smoothing.payload(bytes, &frame, params)?;
            &payload
        } else {
            self.smoothing.reset();
            let start = frame.audio_payload_offset;
            let end = start + frame.audio_payload_size;
            if end > bytes.len() {
                return None;
            }
            &bytes[start..end]
        };

        struct AceGroup {
            index: usize,
            id: usize,
            data: Vec<u8>,
            aliases: Vec<usize>,
        }
        let mut ace_groups: Vec<AceGroup> = Vec::new();
        let mut xll_chunks: Vec<(usize, usize, &[u8])> = Vec::new();
        for chunk in &frame.audio_chunks {
            if chunk.size == 0 || chunk.offset + chunk.size > payload_slice.len() {
                continue;
            }
            let data = &payload_slice[chunk.offset..chunk.offset + chunk.size];
            match chunk.id {
                0x01 | 0x03 | 0x04 => ace_groups.push(AceGroup {
                    index: chunk.index,
                    id: chunk.id,
                    data: data.to_vec(),
                    aliases: Vec::new(),
                }),
                0x02 => {
                    if let Some(last) = ace_groups.last_mut()
                        && last.id == 0x01
                    {
                        last.data.extend_from_slice(data);
                        last.aliases.push(chunk.index);
                    }
                }
                0x40 => {
                    if let Some(hdr) = DtsLosslessDecoder::uhd_header(data) {
                        self.xll_header = Some(hdr);
                    }
                }
                0x41 | 0x42 => {
                    xll_chunks.push((chunk.index, if chunk.id == 0x41 { 1 } else { 2 }, data));
                }
                _ => {}
            }
        }

        let mut ace_frames: Vec<HashMap<usize, Vec<AceStreamSetPcm>>> = Vec::new();
        let mut present = HashSet::new();
        let mut rate = self.sample_rate as usize;
        for group in ace_groups {
            present.insert(group.index);
            let decoder = self.ace.entry(group.index).or_default();
            let mut r = AceBits::new(&group.data);
            let count = match group.id {
                0x01 => 1,
                0x03 => 2,
                _ => 4,
            };
            let end_bits = group.data.len() * 8;
            for j in 0..count {
                let Some(out) = decoder.decode_frame(&mut r, end_bits) else {
                    break;
                };
                while ace_frames.len() <= j {
                    ace_frames.push(HashMap::new());
                }
                for &alias in &group.aliases {
                    ace_frames[j].insert(alias, out.clone());
                }
                ace_frames[j].insert(group.index, out);
                rate = decoder.sample_rate;
            }
        }
        self.ace.retain(|idx, _| present.contains(idx));

        let (xll_channels, xll_rate) = self.decode_xll(&xll_chunks, &playing);
        if xll_rate > 0 {
            rate = xll_rate;
        }

        if frame.sync || self.previous_plan.is_none() {
            let wanted = DtsUhdLayout::choose(&playing).unwrap_or(self.renderer.layout);
            self.adopt(wanted, rate);
        }
        let full_band_count = self.renderer.full_band.len();
        let scale = self.metadata.scale(full_band_count);
        let current = RenderPlan {
            objects: playing,
            points: (frame.duration >> 9).max(1),
            samples_per_point: ((512 * rate) / frame.clock_rate.max(1)).max(1),
            ace_frames: ace_frames.len().max(1),
            scale,
        };

        let width = self.renderer.speakers.len();
        self.pcm.clear();
        let mut produced = 0usize;

        if !ace_frames.is_empty() {
            const BLOCK: usize = 1024;
            let silence = vec![0.0f32; BLOCK];
            let mut xll_stream: HashMap<usize, Vec<Vec<f32>>> = HashMap::new();
            for (&index, channels) in &xll_channels {
                let delayed = self.xll_delay.get(&index);
                let joined: Vec<Vec<f32>> = channels
                    .iter()
                    .enumerate()
                    .map(|(k, channel)| {
                        let prev = delayed.and_then(|d| d.get(k)).unwrap_or(&silence);
                        let mut v = Vec::with_capacity(prev.len() + channel.len());
                        v.extend_from_slice(prev);
                        v.extend_from_slice(channel);
                        v
                    })
                    .collect();
                xll_stream.insert(index, joined);
                let tail: Vec<Vec<f32>> = channels
                    .iter()
                    .map(|c| {
                        let start = c.len().saturating_sub(BLOCK);
                        c[start..].to_vec()
                    })
                    .collect();
                self.xll_delay.insert(index, tail);
            }
            self.xll_delay.retain(|idx, _| xll_channels.contains_key(idx));

            let prev_plan = self.previous_plan.take();
            for (j, ace_map) in ace_frames.iter().enumerate() {
                let mut xll_block: HashMap<usize, Vec<Vec<f32>>> = HashMap::new();
                for (&index, stream) in &xll_stream {
                    let slices: Vec<Vec<f32>> = stream
                        .iter()
                        .map(|s| {
                            if s.len() >= (j + 1) * BLOCK {
                                s[j * BLOCK..(j + 1) * BLOCK].to_vec()
                            } else {
                                vec![0.0f32; BLOCK]
                            }
                        })
                        .collect();
                    xll_block.insert(index, slices);
                }
                let (owner, offset) = if j == 0 {
                    let Some(ref prev) = prev_plan else {
                        continue;
                    };
                    self.pts_offset_ns = -((BLOCK as f64 / rate.max(1) as f64 * 1_000_000_000.0) as i64);
                    (prev, (prev.ace_frames - 1) * BLOCK)
                } else {
                    (&current, (j - 1) * BLOCK)
                };
                self.render(owner, ace_map, &xll_block, offset, BLOCK);
                self.append_interleaved(BLOCK, width);
                produced += BLOCK;
            }
            self.previous_plan = Some(current);
        } else if let Some(length) = xll_channels
            .values()
            .next()
            .and_then(|c| c.first())
            .map(Vec::len)
            .filter(|&l| l > 0)
        {
            self.xll_delay.clear();
            let empty_ace = HashMap::new();
            self.render(&current, &empty_ace, &xll_channels, 0, length);
            self.append_interleaved(length, width);
            produced = length;
            self.previous_plan = Some(current);
        } else {
            self.previous_plan = Some(current);
        }

        if produced == 0 {
            return None;
        }
        let lfe: Vec<bool> = self
            .renderer
            .speakers
            .iter()
            .map(|&s| s == speaker::LFE)
            .collect();
        self.loudness.process(
            &mut self.pcm,
            produced,
            width,
            &lfe,
            self.sample_rate,
            self.metadata.static_metadata(),
            self.loudness_target,
            self.dynamic_range,
        );
        Some(&self.pcm[..produced * width])
    }

    fn decode_xll(
        &mut self,
        chunks: &[(usize, usize, &[u8])],
        objects: &[RenderObject],
    ) -> (HashMap<usize, Vec<Vec<f32>>>, usize) {
        let mut out = HashMap::new();
        let mut rate = 0usize;
        let Some(header) = self.xll_header else {
            return (out, rate);
        };
        for &(index, sets_count, data) in chunks {
            let one_to_one = objects
                .iter()
                .find(|o| o.chunk_index == index)
                .is_none_or(|o| o.is_channel_mask());
            let mut carry = self.xll_carry.remove(&index).unwrap_or_default();
            let Some(sets) =
                self.lossless
                    .decode_uhd_chunk(data, header, sets_count, one_to_one, &mut carry)
            else {
                continue;
            };
            self.xll_carry.insert(index, carry);
            let mut waves = Vec::new();
            for set in sets {
                let shift = set.pcm_bits.saturating_sub(1).min(30);
                let scale = 1.0f32 / (1u32 << shift) as f32;
                rate = set.sample_rate * set.bands.len().max(1);
                for channel in &set.bands[0].msb {
                    waves.push(channel.iter().map(|&v| v as f32 * scale).collect());
                }
            }
            out.insert(index, waves);
        }
        self.xll_carry
            .retain(|idx, _| out.contains_key(idx) || chunks.iter().any(|c| c.0 == *idx));
        (out, rate)
    }

    fn adopt(&mut self, wanted: DtsUhdLayout, rate: usize) {
        if (wanted == self.renderer.layout && (rate as f64 - self.sample_rate).abs() < f64::EPSILON)
            || rate == 0
        {
            return;
        }
        if wanted != self.renderer.layout {
            self.renderer = SpatialRenderer::new(wanted);
        }
        self.sample_rate = rate as f64;
        self.channels = self.renderer.speakers.len();
        self.last_gains.clear();
        self.smoothers.clear();
        self.loudness.reset();
    }

    fn append_interleaved(&mut self, frames: usize, width: usize) {
        let base = self.pcm.len();
        self.pcm.resize(base + frames * width, 0.0);
        for o in 0..width {
            let src = &self.planar[o * frames..(o + 1) * frames];
            for (n, &sample) in src.iter().enumerate() {
                self.pcm[base + n * width + o] = sample;
            }
        }
    }

    fn render(
        &mut self,
        plan: &RenderPlan,
        ace_map: &HashMap<usize, Vec<AceStreamSetPcm>>,
        xll_map: &HashMap<usize, Vec<Vec<f32>>>,
        offset: usize,
        frames: usize,
    ) {
        let width = self.renderer.speakers.len();
        let needed = width * frames;
        if self.planar.len() != needed {
            self.planar.resize(needed, 0.0);
        } else {
            self.planar.fill(0.0);
        }
        let mut seen = HashSet::new();
        for object in &plan.objects {
            let chunk_audio = if let Some(xll) = xll_map.get(&object.chunk_index) {
                ChunkAudio::Xll(xll.as_slice())
            } else if let Some(ace) = ace_map.get(&object.chunk_index) {
                ChunkAudio::Ace(ace.as_slice())
            } else {
                continue;
            };
            let waves = object.waveforms(chunk_audio);
            if waves.is_empty() {
                continue;
            }
            seen.insert(object.id);
            let smoothed = object.is_point_source() && !object.has_applicable_exception();
            if smoothed {
                let entry = self.smoothers.entry(object.id).or_default();
                if entry.len() != waves.len() * width {
                    *entry = vec![DtsUhdSmoother::default(); waves.len() * width];
                }
            }
            let wave_channels: Vec<Option<(usize, usize)>> =
                waves.iter().map(|w| w.channel).collect();
            for p in 0..plan.points {
                let seg_start = (p * plan.samples_per_point) as isize - offset as isize;
                let from = seg_start.max(0) as usize;
                let to = ((seg_start + plan.samples_per_point as isize) as usize).min(frames);
                if from >= to {
                    continue;
                }
                let target = self
                    .renderer
                    .gains(object, p, &wave_channels, plan.scale);
                let span = (to - from) as f32;
                if smoothed {
                    let state = self.smoothers.get_mut(&object.id).unwrap();
                    for (w, wave) in waves.iter().enumerate() {
                        if wave.samples.len() < to {
                            continue;
                        }
                        let src = &wave.samples[from..to];
                        for o in 0..width {
                            let dst = &mut self.planar[o * frames + from..o * frames + to];
                            state[w * width + o].apply(
                                target[w * width + o] * wave.scale,
                                object.lambda,
                                src,
                                dst,
                            );
                        }
                    }
                    continue;
                }
                let start = match self.last_gains.get(&object.id) {
                    Some(prev) if prev.len() == target.len() => prev.clone(),
                    _ => target.clone(),
                };
                self.last_gains.insert(object.id, target.clone());
                for (w, wave) in waves.iter().enumerate() {
                    if wave.samples.len() < to {
                        continue;
                    }
                    let src = &wave.samples[from..to];
                    for o in 0..width {
                        let g1 = target[w * width + o] * wave.scale;
                        let g0 = start[w * width + o] * wave.scale;
                        if g0 == 0.0 && g1 == 0.0 {
                            continue;
                        }
                        let dst = &mut self.planar[o * frames + from..o * frames + to];
                        if g0 == g1 {
                            for (d, &s) in dst.iter_mut().zip(src.iter()) {
                                *d += s * g1;
                            }
                        } else {
                            let mut g = g0;
                            let step = (g1 - g0) / span;
                            for (d, &s) in dst.iter_mut().zip(src.iter()) {
                                *d += s * g;
                                g += step;
                            }
                        }
                    }
                }
            }
        }
        self.smoothers
            .retain(|id, _| seen.contains(id) || plan.objects.iter().any(|o| o.id == *id));
    }
}

impl AudioDecoder for DtsUhdDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.renderer.speakers
    }

    fn output_pts_ns(&mut self, input_pts_ns: i64, _frames: usize) -> i64 {
        input_pts_ns + self.pts_offset_ns
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        self.decode_packet(packet)
    }

    fn reset(&mut self) {
        DtsUhdDecoder::reset(self);
    }

    fn stated_loudness_lkfs(&self) -> Option<f32> {
        self.stated_loudness()
    }

    fn set_loudness(&mut self, target_lkfs: Option<f32>, profile: Option<DynamicRange>) {
        DtsUhdDecoder::set_loudness(self, target_lkfs, profile);
    }
}
