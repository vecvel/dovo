//! Vorbis I software decoder (Xiph-laced CodecPrivate or raw identification/setup packets).

pub mod codebook;
pub mod floor;
pub mod setup;

use std::f64::consts::PI;

use self::codebook::{ilog, VorbisCodebook};
use self::floor::VorbisFloorState;
use self::setup::{VorbisIdentification, VorbisResidue, VorbisSetup};
use crate::decoders::audio::bits::LsbBits;
use crate::decoders::audio::mdct::Mdct;
use crate::decoders::audio::speakers::{self, ChannelMatrix};
use crate::decoders::audio::AudioDecoder;

pub struct VorbisDecoder {
    id: VorbisIdentification,
    setup: VorbisSetup,
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    coded_channels: usize,
    fold: Option<ChannelMatrix>,
    folded: Vec<f32>,
    mode_bits: usize,
    mdct_short: Mdct,
    mdct_long: Mdct,
    slope_short: Vec<f32>,
    slope_long: Vec<f32>,
    spectra: Vec<Vec<f32>>,
    overlaps: Vec<Vec<f32>>,
    spectrum_capacity: usize,
    block: Vec<f32>,
    interleaved: Vec<f32>,
    pcm: Vec<f32>,
    floor_states: Vec<VorbisFloorState>,
    floor_used: Vec<bool>,
    no_residue: Vec<bool>,
    classifications: Vec<i32>,
    classification_stride: usize,
    previous_size: usize,
    last_input_pts_ns: i64,
    /// Frames output since the last packet with its own time (laced packets share one).
    frames_since_pts: u64,
}

impl VorbisDecoder {
    pub fn from_codec_private(codec_private: &[u8]) -> Option<Self> {
        let headers = VorbisSetup::headers(codec_private)?;
        Self::new(headers[0], headers[2])
    }

    pub fn new(identification: &[u8], setup_packet: &[u8]) -> Option<Self> {
        let id = VorbisIdentification::parse(identification)?;
        let setup = VorbisSetup::parse(setup_packet, &id)?;
        let mdct_short = Mdct::new(id.blocksize0)?;
        let mdct_long = Mdct::new(id.blocksize1)?;
        let out_ch = id.channels.min(8);
        let fold = speakers::fold_beyond_71(id.channels);
        let sp = speakers::vorbis(out_ch)?.to_vec();
        let half = id.blocksize1 / 2;
        let max_dimensions = setup
            .codebooks
            .iter()
            .map(|c| c.dimensions)
            .max()
            .unwrap_or(1);
        let spectrum_capacity = half + max_dimensions + 8;
        let floor_capacity = setup
            .floors
            .iter()
            .map(|f| f.state_capacity())
            .max()
            .unwrap_or(1)
            .max(2);
        let max_partitions = setup
            .residues
            .iter()
            .map(|r| {
                let total = half * id.channels;
                let span = r.end.min(total).saturating_sub(r.begin.min(total));
                span / r.partition_size + setup.codebooks[r.classbook].dimensions
            })
            .max()
            .unwrap_or(1)
            .max(1);

        Some(Self {
            sample_rate: id.sample_rate as f64,
            channels: out_ch,
            speakers: sp,
            coded_channels: id.channels,
            folded: if fold.is_some() {
                vec![0.0; half * out_ch]
            } else {
                Vec::new()
            },
            fold,
            mode_bits: ilog(setup.modes.len() - 1),
            mdct_short,
            mdct_long,
            slope_short: Self::slope(id.blocksize0 / 2),
            slope_long: Self::slope(id.blocksize1 / 2),
            spectra: vec![vec![0.0; spectrum_capacity]; id.channels],
            overlaps: vec![vec![0.0; half]; id.channels],
            spectrum_capacity,
            block: vec![0.0; id.blocksize1],
            interleaved: vec![0.0; half * id.channels + max_dimensions + 8],
            pcm: vec![0.0; half * id.channels],
            floor_states: (0..id.channels)
                .map(|_| VorbisFloorState::new(floor_capacity))
                .collect(),
            floor_used: vec![false; id.channels],
            no_residue: vec![false; id.channels],
            classifications: vec![0; max_partitions * id.channels],
            classification_stride: max_partitions,
            previous_size: 0,
            last_input_pts_ns: i64::MIN,
            frames_since_pts: 0,
            id,
            setup,
        })
    }

    fn slope(n: usize) -> Vec<f32> {
        (0..n)
            .map(|i| {
                let s = ((i as f64 + 0.5) / n as f64 * PI / 2.0).sin();
                (PI / 2.0 * s * s).sin() as f32
            })
            .collect()
    }

    fn decode_packet(&mut self, mut b: LsbBits<'_>) -> usize {
        if b.bit() {
            return 0;
        }
        let mode_number = b.read(self.mode_bits) as usize;
        if mode_number >= self.setup.modes.len() {
            return 0;
        }
        let mode = &self.setup.modes[mode_number];
        let mapping = &self.setup.mappings[mode.mapping];
        let n = if mode.long {
            self.id.blocksize1
        } else {
            self.id.blocksize0
        };
        let (mut prev_long, mut next_long) = (true, true);
        if mode.long {
            prev_long = b.bit();
            next_long = b.bit();
        }
        let half = n / 2;
        if b.exhausted() {
            return 0;
        }

        for c in 0..self.coded_channels {
            let floor = &self.setup.floors[mapping.submap_floor[mapping.mux[c]]];
            let used = floor.decode(&mut b, &self.setup.codebooks, &mut self.floor_states[c]);
            self.floor_used[c] = used;
            self.no_residue[c] = !used;
        }
        for &(m, a) in &mapping.coupling {
            if !self.no_residue[m] || !self.no_residue[a] {
                self.no_residue[m] = false;
                self.no_residue[a] = false;
            }
        }

        for s in &mut self.spectra {
            s[..self.spectrum_capacity].fill(0.0);
        }
        for submap in 0..mapping.submap_floor.len() {
            let members: Vec<usize> = (0..self.coded_channels)
                .filter(|&c| mapping.mux[c] == submap)
                .collect();
            let res_idx = mapping.submap_residue[submap];
            let r = &self.setup.residues[res_idx];
            Self::decode_residue(
                r,
                &self.setup.codebooks,
                &self.no_residue,
                &mut b,
                &members,
                half,
                &mut self.spectra,
                &mut self.interleaved,
                &mut self.classifications,
                self.classification_stride,
            );
        }

        for &(m_idx, a_idx) in mapping.coupling.iter().rev() {
            for i in 0..half {
                let mv = self.spectra[m_idx][i];
                let av = self.spectra[a_idx][i];
                if mv > 0.0 {
                    if av > 0.0 {
                        self.spectra[a_idx][i] = mv - av;
                    } else {
                        self.spectra[a_idx][i] = mv;
                        self.spectra[m_idx][i] = mv + av;
                    }
                } else if av > 0.0 {
                    self.spectra[a_idx][i] = mv + av;
                } else {
                    self.spectra[a_idx][i] = mv;
                    self.spectra[m_idx][i] = mv - av;
                }
            }
        }

        let mdct = if mode.long {
            &mut self.mdct_long
        } else {
            &mut self.mdct_short
        };
        let previous = self.previous_size;
        let frames = if previous > 0 { previous / 4 + n / 4 } else { 0 };
        for c in 0..self.coded_channels {
            if self.floor_used[c] {
                let floor = &self.setup.floors[mapping.submap_floor[mapping.mux[c]]];
                floor.apply(&mut self.floor_states[c], &mut self.spectra[c][..half], mode.long);
                mdct.inverse(&self.spectra[c][..half], &mut self.block[..n], 1.0);
            } else {
                self.block[..n].fill(0.0);
            }
            Self::apply_window(
                &mut self.block[..n],
                self.id.blocksize0,
                &self.slope_short,
                &self.slope_long,
                mode.long,
                prev_long,
                next_long,
            );
            if previous > 0 {
                Self::overlap_add(
                    &self.overlaps[c],
                    &self.block[..n],
                    &mut self.pcm,
                    self.coded_channels,
                    c,
                    n,
                    previous,
                    frames,
                );
            }
            self.overlaps[c][..half].copy_from_slice(&self.block[half..n]);
        }
        self.previous_size = n;
        frames
    }

    fn apply_window(
        block: &mut [f32],
        short_len: usize,
        slope_short: &[f32],
        slope_long: &[f32],
        long: bool,
        prev_long: bool,
        next_long: bool,
    ) {
        let n = block.len();
        if long && !prev_long {
            let start = n / 4 - short_len / 4;
            block[..start].fill(0.0);
            for (b, &w) in block[start..start + short_len / 2]
                .iter_mut()
                .zip(slope_short.iter())
            {
                *b *= w;
            }
        } else {
            let slope = if long { slope_long } else { slope_short };
            for (b, &w) in block[..n / 2].iter_mut().zip(slope.iter()) {
                *b *= w;
            }
        }
        if long && !next_long {
            let start = n * 3 / 4 - short_len / 4;
            for (b, &w) in block[start..start + short_len / 2]
                .iter_mut()
                .zip(slope_short.iter().rev())
            {
                *b *= w;
            }
            block[(start + short_len / 2)..n].fill(0.0);
        } else {
            let slope = if long { slope_long } else { slope_short };
            for (b, &w) in block[(n / 2)..n].iter_mut().zip(slope.iter().rev()) {
                *b *= w;
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn overlap_add(
        overlap: &[f32],
        block: &[f32],
        pcm: &mut [f32],
        stride: usize,
        channel: usize,
        n: usize,
        previous: usize,
        frames: usize,
    ) {
        let saved = frames.min(previous / 2);
        for (i, &s) in overlap[..saved].iter().enumerate() {
            pcm[i * stride + channel] = s;
        }
        for i in saved..frames {
            pcm[i * stride + channel] = 0.0;
        }
        let start = (previous / 4).saturating_sub(n / 4);
        let block_start = (n / 4).saturating_sub(previous / 4);
        let count = frames - start;
        for k in 0..count {
            pcm[(start + k) * stride + channel] += block[block_start + k];
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn decode_residue(
        r: &VorbisResidue,
        codebooks: &[VorbisCodebook],
        no_residue: &[bool],
        b: &mut LsbBits<'_>,
        members: &[usize],
        n: usize,
        spectra: &mut [Vec<f32>],
        interleaved: &mut [f32],
        classifications: &mut [i32],
        classification_stride: usize,
    ) {
        if members.is_empty() {
            return;
        }
        if r.kind == 2 {
            if !members.iter().any(|&c| !no_residue[c]) {
                return;
            }
            let total = n * members.len();
            interleaved.fill(0.0);
            Self::decode_partitions(
                r,
                codebooks,
                b,
                &mut [interleaved],
                &[false],
                total,
                1,
                classifications,
                classification_stride,
            );
            let mcount = members.len();
            for (k, &c) in members.iter().enumerate() {
                for i in 0..n {
                    spectra[c][i] = interleaved[i * mcount + k];
                }
            }
        } else {
            let skip: Vec<bool> = members.iter().map(|&c| no_residue[c]).collect();
            let mut local: Vec<Vec<f32>> = members
                .iter()
                .map(|&c| std::mem::take(&mut spectra[c]))
                .collect();
            let mut slices: Vec<&mut [f32]> = local.iter_mut().map(|v| v.as_mut_slice()).collect();
            Self::decode_partitions(
                r,
                codebooks,
                b,
                &mut slices,
                &skip,
                n,
                r.kind,
                classifications,
                classification_stride,
            );
            drop(slices);
            for (&c, v) in members.iter().zip(local) {
                spectra[c] = v;
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn decode_partitions(
        r: &VorbisResidue,
        codebooks: &[VorbisCodebook],
        b: &mut LsbBits<'_>,
        vectors: &mut [&mut [f32]],
        skip: &[bool],
        size: usize,
        format: usize,
        classifications: &mut [i32],
        classification_stride: usize,
    ) {
        let begin = r.begin.min(size);
        let end = r.end.min(size);
        let to_read = end - begin;
        if to_read == 0 {
            return;
        }
        let partitions = to_read / r.partition_size;
        let classbook = &codebooks[r.classbook];
        let per_word = classbook.dimensions;
        if per_word == 0 || partitions + per_word > classification_stride {
            return;
        }
        for pass in 0..8 {
            let mut partition = 0usize;
            while partition < partitions {
                if pass == 0 {
                    for j in 0..vectors.len() {
                        if skip[j] {
                            continue;
                        }
                        let mut temp = classbook.decode(b);
                        if temp < 0 {
                            return;
                        }
                        for i in (0..per_word).rev() {
                            classifications[j * classification_stride + partition + i] =
                                (temp % r.classifications as isize) as i32;
                            temp /= r.classifications as isize;
                        }
                    }
                }
                let mut i = 0usize;
                while i < per_word && partition < partitions {
                    for (j, vector) in vectors.iter_mut().enumerate() {
                        if skip[j] {
                            continue;
                        }
                        let vq_class = classifications[j * classification_stride + partition] as usize;
                        if vq_class >= r.classifications {
                            return;
                        }
                        let book_index = r.books[vq_class][pass];
                        if book_index < 0 {
                            continue;
                        }
                        let book = &codebooks[book_index as usize];
                        if !book.has_lookup() || book.dimensions == 0 {
                            return;
                        }
                        let offset = begin + partition * r.partition_size;
                        if offset + r.partition_size > vector.len() {
                            return;
                        }
                        if !Self::decode_vectors(
                            book,
                            b,
                            &mut vector[offset..offset + r.partition_size],
                            format,
                        ) {
                            return;
                        }
                    }
                    i += 1;
                    partition += 1;
                }
            }
        }
    }

    #[inline]
    fn decode_vectors(
        book: &VorbisCodebook,
        b: &mut LsbBits<'_>,
        v: &mut [f32],
        format: usize,
    ) -> bool {
        let dims = book.dimensions;
        let size = v.len();
        if format == 0 {
            let step = size / dims;
            for i in 0..step {
                let entry = book.decode(b);
                if entry < 0 {
                    return false;
                }
                let start = (entry as usize) * dims;
                for j in 0..dims {
                    v[i + j * step] += book.vectors[start + j];
                }
            }
        } else {
            let mut i = 0usize;
            while i < size {
                let entry = book.decode(b);
                if entry < 0 {
                    return false;
                }
                let start = (entry as usize) * dims;
                for j in 0..dims {
                    v[i + j] += book.vectors[start + j];
                }
                i += dims;
            }
        }
        true
    }
}

impl AudioDecoder for VorbisDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    fn pre_roll_ns(&self) -> i64 {
        (self.id.blocksize1 as f64 / self.sample_rate * 1_000_000_000.0) as i64
    }

    /// Packets that share their time (laced) follow the first by the samples decoded since,
    /// counted exactly and converted to time once.
    fn output_pts_ns(&mut self, input_pts_ns: i64, frames: usize) -> i64 {
        if input_pts_ns != self.last_input_pts_ns {
            self.last_input_pts_ns = input_pts_ns;
            self.frames_since_pts = 0;
        }
        let offset = (self.frames_since_pts as f64 * 1e9 / self.sample_rate).round() as i64;
        self.frames_since_pts += frames as u64;
        input_pts_ns + offset
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        if packet.is_empty() {
            return None;
        }
        let frames = self.decode_packet(LsbBits::new(packet));
        if frames == 0 {
            return None;
        }
        if let Some(ref fold) = self.fold {
            fold.apply(&self.pcm, frames, &mut self.folded);
            Some(&self.folded[..frames * self.channels])
        } else {
            Some(&self.pcm[..frames * self.channels])
        }
    }

    fn reset(&mut self) {
        self.previous_size = 0;
        self.last_input_pts_ns = i64::MIN;
        self.frames_since_pts = 0;
    }
}
