//! WMA 9 Lossless (0x0163) software decoder.

use super::format::{WmaCodec, WmaFormat};
use crate::decoders::audio::bits::{BitReservoir, MsbBits};
use crate::decoders::audio::AudioDecoder;

const MAX_SUBFRAMES: usize = 32;
const MAX_ORDER: usize = 256;
const MAX_FRAME_BYTES: usize = 32768;
const MAX_LPC_ORDER: usize = 32;

#[derive(Clone)]
struct Channel {
    num_subframes: usize,
    subframe_len: [usize; 33],
    cur_subframe: usize,
    decoded_samples: usize,
    transient_counter: usize,
}

impl Default for Channel {
    fn default() -> Self {
        Self {
            num_subframes: 0,
            subframe_len: [0; 33],
            cur_subframe: 0,
            decoded_samples: 0,
            transient_counter: 0,
        }
    }
}

#[derive(Clone)]
struct Lms {
    order: usize,
    scaling: usize,
    coefsend: usize,
    bitsend: usize,
    coefs: [i16; MAX_ORDER],
    prev: [i32; MAX_ORDER * 2],
    updates: [i16; MAX_ORDER * 2],
    recent: usize,
}

impl Default for Lms {
    fn default() -> Self {
        Self {
            order: 0,
            scaling: 0,
            coefsend: 0,
            bitsend: 0,
            coefs: [0; MAX_ORDER],
            prev: [0; MAX_ORDER * 2],
            updates: [0; MAX_ORDER * 2],
            recent: 0,
        }
    }
}

pub struct WmaLosslessDecoder {
    sample_rate: f64,
    channels: usize,
    speakers: Vec<u32>,
    block_align: usize,
    bits_per_sample: usize,
    len_prefix: bool,
    dynamic_range_compression: bool,
    v3_rtm: bool,
    samples_per_frame: usize,
    log2_frame_size: usize,
    max_num_subframes: usize,
    min_samples_per_subframe: usize,

    chans: Vec<Channel>,
    lms: Vec<Vec<Lms>>,
    lms_count: Vec<usize>,
    residues: Vec<Vec<i32>>,
    is_channel_coded: Vec<bool>,
    update_speed: Vec<i32>,
    transient: Vec<bool>,
    transient_pos: Vec<usize>,
    ave_sum: Vec<u32>,
    seekable_tile: bool,
    do_ac_filter: bool,
    do_inter_ch_decorr: bool,
    do_mclms: bool,
    ac_order: usize,
    ac_scaling: usize,
    ac_coeffs: [i32; 16],
    ac_prev: Vec<[i32; 16]>,
    mclms_order: usize,
    mclms_scaling: usize,
    mclms_coeffs: Vec<i32>,
    mclms_coeffs_cur: Vec<i32>,
    mclms_prev: Vec<i32>,
    mclms_updates: Vec<i32>,
    mclms_recent: usize,
    movave_scaling: usize,
    quant_stepsize: i32,
    do_lpc: bool,
    lpc_order: usize,
    lpc_scaling: usize,
    lpc_coefs: Vec<[i32; MAX_LPC_ORDER]>,
    lpc_history: Vec<[i32; MAX_LPC_ORDER]>,

    reservoir: BitReservoir,
    gb_pos: usize,
    frame_offset: usize,
    packet_sequence: usize,
    packet_loss: bool,
    parsed_all_subframes: bool,
    /// When a frame's data ends inside a subframe: the frame samples decoded from bits that were
    /// all present (the prediction filters are causal, so that prefix is exact).
    truncated_at: Option<usize>,
    channel_indexes: Vec<usize>,
    frame_samples: Vec<Vec<i32>>,
    written: Vec<usize>,

    pcm: Vec<f32>,
    /// Integer output (right-justified at `bits_per_sample`) instead of `pcm` (decode_i32).
    integer: bool,
    ints: Vec<i32>,
    pcm_frames: usize,
    /// Frames of this call's output that started before its first packet (see `output_pts_ns`).
    carried_frames: usize,
    /// The previous packet's time (see `output_pts_ns`).
    previous_pts_ns: Option<i64>,
}

impl WmaLosslessDecoder {
    pub fn new(f: &WmaFormat) -> Option<Self> {
        if f.codec != WmaCodec::Lossless || f.extra.len() < 18 {
            return None;
        }
        let flags = f.extra16(14)?;
        let mask = f.extra32(2)?;
        let bits = f.extra16(0)?;
        if bits != 16 && bits != 24 {
            return None;
        }
        let count = if mask != 0 {
            mask.count_ones() as usize
        } else {
            f.channels
        };
        if count == 0 || count > 8 || f.block_align > (1usize << 21) {
            return None;
        }
        let sp = WmaFormat::speakers(mask, count)?;
        let log2_frame_size = floor_log2(f.block_align) + 4;
        let len_prefix = (flags & 0x40) != 0;
        let dynamic_range_compression = (flags & 0x80) != 0;
        let v3_rtm = (flags & 0x100) != 0;
        let samples_per_frame = 1usize << WmaFormat::frame_length_bits(f.sample_rate, 3, flags);
        let log2_max_subframes = (flags & 0x38) >> 3;
        let max_num_subframes = 1usize << log2_max_subframes;
        let min_samples_per_subframe = samples_per_frame / max_num_subframes;
        if samples_per_frame > (1usize << 14)
            || max_num_subframes > MAX_SUBFRAMES
            || min_samples_per_subframe == 0
        {
            return None;
        }

        Some(Self {
            sample_rate: f.sample_rate as f64,
            channels: count,
            speakers: sp,
            block_align: f.block_align,
            bits_per_sample: bits,
            len_prefix,
            dynamic_range_compression,
            v3_rtm,
            samples_per_frame,
            log2_frame_size,
            max_num_subframes,
            min_samples_per_subframe,
            chans: vec![Channel::default(); count],
            lms: vec![vec![Lms::default(); 8]; count],
            lms_count: vec![0; count],
            residues: vec![vec![0; 1usize << 14]; count],
            is_channel_coded: vec![false; count],
            update_speed: vec![8; count],
            transient: vec![false; count],
            transient_pos: vec![0; count],
            ave_sum: vec![0; count],
            seekable_tile: false,
            do_ac_filter: false,
            do_inter_ch_decorr: false,
            do_mclms: false,
            ac_order: 0,
            ac_scaling: 0,
            ac_coeffs: [0; 16],
            ac_prev: vec![[0; 16]; count],
            mclms_order: 0,
            mclms_scaling: 0,
            mclms_coeffs: vec![0; 8 * 8 * 32],
            mclms_coeffs_cur: vec![0; 64],
            mclms_prev: vec![0; 8 * 2 * 32],
            mclms_updates: vec![0; 8 * 2 * 32],
            mclms_recent: 0,
            movave_scaling: 0,
            quant_stepsize: 1,
            do_lpc: false,
            lpc_order: 0,
            lpc_scaling: 0,
            lpc_coefs: vec![[0; MAX_LPC_ORDER]; count],
            lpc_history: vec![[0; MAX_LPC_ORDER]; count],
            reservoir: BitReservoir::new(MAX_FRAME_BYTES * count),
            gb_pos: 0,
            frame_offset: 0,
            packet_sequence: 0,
            packet_loss: true,
            parsed_all_subframes: false,
            truncated_at: None,
            channel_indexes: Vec::with_capacity(count),
            frame_samples: vec![vec![0; 1usize << 14]; count],
            written: vec![0; count],
            pcm: Vec::new(),
            integer: false,
            ints: Vec::new(),
            pcm_frames: 0,
            carried_frames: 0,
            previous_pts_ns: None,
        })
    }

    fn save_bits(&mut self, source: &mut MsbBits<'_>, count: usize, append: bool) {
        if !append {
            self.frame_offset = source.position & 7;
            self.reservoir.reset(self.frame_offset);
        }
        if count == 0 || !self.reservoir.fits(count + 1) {
            self.packet_loss = true;
            self.reservoir.reset(0);
            self.gb_pos = 0;
            return;
        }
        self.reservoir.append(source, count);
        self.gb_pos = self.frame_offset;
    }

    /// `first`: the call's first packet, whose time the call's output is stamped with.
    fn decode_packet(&mut self, buf: &[u8], first: bool) {
        let size = buf.len() * 8;
        let mut pgb = MsbBits::new(buf);
        let sequence = pgb.int(4);
        pgb.skip(2);
        let mut prev_bits = pgb.int(self.log2_frame_size);
        if !self.packet_loss && ((self.packet_sequence + 1) & 0xF) != sequence {
            self.packet_loss = true;
        }
        self.packet_sequence = sequence;

        let mut done = false;
        if prev_bits > 0 {
            let remaining = size.saturating_sub(pgb.position);
            if prev_bits >= remaining {
                prev_bits = remaining;
                done = true;
            }
            self.save_bits(&mut pgb, prev_bits, true);
            let mark = self.pcm_frames;
            if prev_bits < remaining && !self.packet_loss {
                let _ = self.decode_frame();
            }
            if first {
                self.carried_frames += self.pcm_frames - mark;
            }
        }
        if self.packet_loss {
            self.reservoir.reset(0);
            self.gb_pos = 0;
            self.packet_loss = false;
        }

        while !done {
            let remaining = size.saturating_sub(pgb.position);
            if self.len_prefix && remaining > self.log2_frame_size {
                let frame_size = pgb.peek(self.log2_frame_size) as usize;
                if frame_size > 0 && frame_size <= remaining {
                    self.save_bits(&mut pgb, frame_size, false);
                    if self.packet_loss {
                        return;
                    }
                    done = !self.decode_frame();
                } else {
                    done = true;
                }
            } else if !self.len_prefix && self.reservoir.bit_count > self.gb_pos {
                // Without length prefixes a frame is decoded once the next packet arrives.
                let mark = self.pcm_frames;
                done = !self.decode_frame();
                if first {
                    self.carried_frames += self.pcm_frames - mark;
                }
            } else {
                done = true;
            }
            if pgb.position > size {
                self.packet_loss = true;
            }
            if self.packet_loss {
                return;
            }
        }
        let remaining = size.saturating_sub(pgb.position);
        if remaining > 0 {
            self.save_bits(&mut pgb, remaining, false);
        }
    }

    fn decode_frame(&mut self) -> bool {
        let bit_count = self.reservoir.bit_count;
        let bytes = self.reservoir.bytes.clone();
        let mut gb = MsbBits::with_bounds(&bytes[..(bit_count + 7) >> 3], Some(bit_count), self.gb_pos);

        let start = gb.position;
        let len = if self.len_prefix {
            gb.int(self.log2_frame_size)
        } else {
            0
        };
        if !self.decode_tile_header(&mut gb) {
            self.gb_pos = gb.position;
            self.packet_loss = true;
            return false;
        }
        if self.dynamic_range_compression {
            gb.skip(8);
        }
        let mut frame_length = self.samples_per_frame;
        if gb.bit() {
            let bits = floor_log2(self.samples_per_frame * 2);
            if gb.bit() {
                gb.skip(bits);
            }
            if gb.bit() {
                let trim = gb.int(bits);
                if trim >= frame_length {
                    self.gb_pos = gb.position;
                    self.packet_loss = true;
                    return false;
                }
                frame_length -= trim;
            }
        }
        self.parsed_all_subframes = false;
        for c in 0..self.channels {
            self.chans[c].decoded_samples = 0;
            self.chans[c].cur_subframe = 0;
            self.written[c] = 0;
        }
        while !self.parsed_all_subframes {
            let decoded = self.chans[0].decoded_samples;
            self.truncated_at = None;
            if !self.decode_subframe(&mut gb) || gb.exhausted() {
                self.gb_pos = gb.position;
                self.packet_loss = true;
                let kept = self.truncated_at.take().unwrap_or(decoded);
                self.emit(kept.min(frame_length));
                return false;
            }
        }
        self.emit(frame_length);

        if self.len_prefix {
            let used = gb.position - start;
            if len != used + 2 {
                self.gb_pos = gb.position;
                self.packet_loss = true;
                return false;
            }
            gb.skip(len - used - 1);
        }
        let more = gb.bit();
        self.gb_pos = gb.position;
        more
    }

    /// Decodes one packet into `pcm` or `ints`: the number of samples written.
    fn decode_samples(&mut self, packet: &[u8]) -> Option<usize> {
        self.pcm_frames = 0;
        self.carried_frames = 0;
        let mut offset = 0usize;
        while offset < packet.len() {
            let chunk = self.block_align.min(packet.len() - offset);
            self.decode_packet(&packet[offset..offset + chunk], offset == 0);
            offset += self.block_align;
        }
        (self.pcm_frames > 0).then_some(self.pcm_frames * self.channels)
    }

    /// The frames still in the reservoir at stream end, into `pcm` or `ints`.
    fn drain_samples(&mut self) -> Option<usize> {
        self.pcm_frames = 0;
        if !self.packet_loss && !self.len_prefix {
            let mut more = true;
            while more && !self.packet_loss && self.reservoir.bit_count > self.gb_pos {
                more = self.decode_frame();
            }
        }
        self.reset();
        (self.pcm_frames > 0).then_some(self.pcm_frames * self.channels)
    }

    fn emit(&mut self, count: usize) {
        if count == 0 {
            return;
        }
        let needed = (self.pcm_frames + count) * self.channels;
        let base = self.pcm_frames * self.channels;
        if self.integer {
            if self.ints.len() < needed {
                self.ints.resize(needed, 0);
            }
            // 24-bit samples are kept left-justified in 32 bits (their low byte is zero).
            let shift = if self.bits_per_sample == 16 { 0 } else { 8 };
            for c in 0..self.channels {
                for i in 0..count {
                    self.ints[base + i * self.channels + c] = self.frame_samples[c][i] >> shift;
                }
            }
            self.pcm_frames += count;
            return;
        }
        if self.pcm.len() < needed {
            self.pcm.resize(needed, 0.0);
        }
        let scale = if self.bits_per_sample == 16 {
            1.0f32 / 32768.0
        } else {
            1.0f32 / 2_147_483_648.0
        };
        for c in 0..self.channels {
            for i in 0..count {
                self.pcm[base + i * self.channels + c] = self.frame_samples[c][i] as f32 * scale;
            }
        }
        self.pcm_frames += count;
    }

    fn decode_tile_header(&mut self, gb: &mut MsbBits<'_>) -> bool {
        let mut num_samples = vec![0usize; self.channels];
        let mut contains = vec![false; self.channels];
        let mut channels_for_cur = self.channels;
        let mut min_channel_len = 0usize;
        for c in 0..self.channels {
            self.chans[c].num_subframes = 0;
        }
        let fixed = gb.bit() || self.max_num_subframes == 1;
        loop {
            let mut in_use = false;
            for c in 0..self.channels {
                if num_samples[c] == min_channel_len {
                    contains[c] = fixed
                        || channels_for_cur == 1
                        || min_channel_len == self.samples_per_frame - self.min_samples_per_subframe
                        || gb.bit();
                    in_use = in_use || contains[c];
                } else {
                    contains[c] = false;
                }
            }
            if !in_use {
                return false;
            }
            let mut len = self.min_samples_per_subframe;
            if min_channel_len != self.samples_per_frame - self.min_samples_per_subframe {
                let bits = floor_log2((self.max_num_subframes - 1).max(1)) + 1;
                len = self.min_samples_per_subframe * (gb.int(bits) + 1);
                if len > self.samples_per_frame {
                    return false;
                }
            }
            min_channel_len += len;
            for c in 0..self.channels {
                if contains[c] {
                    if self.chans[c].num_subframes >= MAX_SUBFRAMES {
                        return false;
                    }
                    let idx = self.chans[c].num_subframes;
                    self.chans[c].subframe_len[idx] = len;
                    num_samples[c] += len;
                    self.chans[c].num_subframes += 1;
                    if num_samples[c] > self.samples_per_frame {
                        return false;
                    }
                } else if num_samples[c] <= min_channel_len {
                    if num_samples[c] < min_channel_len {
                        channels_for_cur = 0;
                        min_channel_len = num_samples[c];
                    }
                    channels_for_cur += 1;
                }
            }
            if min_channel_len >= self.samples_per_frame {
                break;
            }
        }
        true
    }

    fn decode_subframe(&mut self, gb: &mut MsbBits<'_>) -> bool {
        let mut offset = self.samples_per_frame;
        let mut len = self.samples_per_frame;
        let mut total_samples = self.samples_per_frame * self.channels;
        for c in 0..self.channels {
            if offset > self.chans[c].decoded_samples {
                offset = self.chans[c].decoded_samples;
                len = self.chans[c].subframe_len[self.chans[c].cur_subframe];
            }
        }
        self.channel_indexes.clear();
        for c in 0..self.channels {
            total_samples -= self.chans[c].decoded_samples;
            if offset == self.chans[c].decoded_samples
                && len == self.chans[c].subframe_len[self.chans[c].cur_subframe]
            {
                total_samples -= len;
                self.chans[c].decoded_samples += len;
                self.channel_indexes.push(c);
            }
        }
        if total_samples == 0 {
            self.parsed_all_subframes = true;
        }

        self.seekable_tile = gb.bit();
        if self.seekable_tile {
            self.clear_buffers();
            if gb.bit() {
                return false;
            }
            self.do_ac_filter = gb.bit();
            self.do_inter_ch_decorr = gb.bit();
            self.do_mclms = gb.bit();
            if self.do_ac_filter {
                self.decode_ac_filter(gb);
            }
            if self.do_mclms {
                self.decode_mclms(gb);
            }
            if !self.decode_cdlms(gb) {
                return false;
            }
            self.movave_scaling = gb.int(3);
            self.quant_stepsize = gb.int(8) as i32 + 1;
            self.reset_codec();
        }

        let raw_pcm = gb.bit();
        if !raw_pcm && self.lms[0][0].order == 0 {
            return false;
        }

        for c in 0..self.channels {
            self.is_channel_coded[c] = true;
        }
        self.do_lpc = false;
        if !raw_pcm {
            for c in 0..self.channels {
                self.is_channel_coded[c] = gb.bit();
            }
            if self.v3_rtm && gb.bit() {
                self.decode_lpc(gb);
            }
        }
        if gb.bits_left() < 1 {
            return false;
        }
        let padding = if gb.bit() { gb.int(5) } else { 0 };

        if raw_pcm {
            if self.bits_per_sample <= padding {
                return false;
            }
            let bits = self.bits_per_sample - padding;
            let mut complete = len;
            for c in 0..self.channels {
                for j in 0..len {
                    self.residues[c][j] = gb.read_signed(bits);
                    if gb.exhausted() && complete > j {
                        complete = j;
                    }
                }
            }
            if complete < len {
                self.truncated_at = Some(offset + complete);
            }
        } else {
            if self.bits_per_sample < padding {
                return false;
            }
            let mut complete = len;
            for c in 0..self.channels {
                if self.is_channel_coded[c] {
                    complete = complete.min(self.decode_residues(gb, c, len));
                    if self.seekable_tile {
                        self.use_high_update_speed(c);
                    } else {
                        self.use_normal_update_speed(c);
                    }
                    self.revert_cdlms(c, len);
                    if self.do_lpc {
                        self.revert_lpc(c, len);
                    }
                } else {
                    self.residues[c][..len].fill(0);
                }
            }
            if complete < len {
                self.truncated_at = Some(offset + complete);
            }
            if self.do_mclms {
                self.revert_mclms(len);
            }
            if self.do_inter_ch_decorr
                && self.channels == 2
                && (self.is_channel_coded[0] || self.is_channel_coded[1])
            {
                for i in 0..len {
                    let r1 = self.residues[1][i];
                    let r0 = self.residues[0][i].wrapping_sub(r1 >> 1);
                    self.residues[0][i] = r0;
                    self.residues[1][i] = r1.wrapping_add(r0);
                }
            }
            if self.do_ac_filter {
                self.revert_ac_filter(len);
            }
            if self.quant_stepsize != 1 {
                let q = self.quant_stepsize;
                for c in 0..self.channels {
                    for j in 0..len {
                        self.residues[c][j] = self.residues[c][j].wrapping_mul(q);
                    }
                }
            }
        }

        for i in 0..self.channel_indexes.len() {
            let c = self.channel_indexes[i];
            let n = self.chans[c].subframe_len[self.chans[c].cur_subframe];
            let at = self.written[c];
            if at + n > self.frame_samples[c].len() {
                return false;
            }
            for j in 0..n {
                let r = self.residues[c][j];
                self.frame_samples[c][at + j] = if self.bits_per_sample == 16 {
                    let s16 = (r as i16) as i32;
                    let shifted = s16.wrapping_shl(padding as u32);
                    (shifted as i16) as i32
                } else {
                    let mult = 256u32.checked_shl(padding as u32).unwrap_or(0);
                    (r as u32).wrapping_mul(mult) as i32
                };
            }
            self.written[c] = at + n;
        }
        if self.truncated_at.is_some() {
            return false;
        }
        for i in 0..self.channel_indexes.len() {
            let c = self.channel_indexes[i];
            if self.chans[c].cur_subframe >= self.chans[c].num_subframes {
                return false;
            }
            self.chans[c].cur_subframe += 1;
        }
        true
    }

    fn clear_buffers(&mut self) {
        self.ac_coeffs.fill(0);
        for c in 0..self.channels {
            self.ac_prev[c].fill(0);
            for l in &mut self.lms[c] {
                l.coefs.fill(0);
                l.prev.fill(0);
                l.updates.fill(0);
            }
            self.ave_sum[c] = 0;
            self.lpc_coefs[c].fill(0);
            self.lpc_history[c].fill(0);
        }
        self.do_lpc = false;
        self.mclms_coeffs.fill(0);
        self.mclms_coeffs_cur.fill(0);
        self.mclms_prev.fill(0);
        self.mclms_updates.fill(0);
    }

    fn reset_codec(&mut self) {
        self.mclms_recent = self.mclms_order * self.channels;
        for c in 0..self.channels {
            for l in 0..self.lms_count[c] {
                self.lms[c][l].recent = self.lms[c][l].order;
            }
            self.chans[c].transient_counter = self.samples_per_frame;
            self.transient[c] = true;
            self.transient_pos[c] = 0;
        }
    }

    fn decode_ac_filter(&mut self, gb: &mut MsbBits<'_>) {
        self.ac_order = gb.int(4) + 1;
        self.ac_scaling = gb.int(4);
        for i in 0..self.ac_order {
            self.ac_coeffs[i] = gb.int(self.ac_scaling) as i32 + 1;
        }
    }

    fn decode_mclms(&mut self, gb: &mut MsbBits<'_>) {
        self.mclms_order = (gb.int(4) + 1) * 2;
        self.mclms_scaling = gb.int(4);
        if gb.bit() {
            let send_bits = gb.int(bits_for(self.mclms_scaling + 1)) + 2;
            for i in 0..(self.mclms_order * self.channels * self.channels) {
                self.mclms_coeffs[i] = (gb.int(send_bits) as i16) as i32;
            }
            for i in 0..self.channels {
                for c in 0..i {
                    self.mclms_coeffs_cur[i * self.channels + c] =
                        (gb.int(send_bits) as i16) as i32;
                }
            }
        }
    }

    fn decode_cdlms(&mut self, gb: &mut MsbBits<'_>) -> bool {
        let send_coefs = gb.bit();
        for c in 0..self.channels {
            self.lms_count[c] = gb.int(3) + 1;
            for l in 0..self.lms_count[c] {
                self.lms[c][l].order = (gb.int(7) + 1) * 8;
                if self.lms[c][l].order > MAX_ORDER {
                    self.lms[0][0].order = 0;
                    return false;
                }
            }
            for l in 0..self.lms_count[c] {
                self.lms[c][l].scaling = gb.int(4);
            }
            if send_coefs {
                for l in 0..self.lms_count[c] {
                    self.lms[c][l].coefsend = gb.int(bits_for(self.lms[c][l].order)) + 1;
                    self.lms[c][l].bitsend = gb.int(bits_for(self.lms[c][l].scaling + 1)) + 2;
                    let shift_left = 32 - self.lms[c][l].bitsend;
                    let shift_right = 32 - self.lms[c][l].scaling - 2;
                    for j in 0..self.lms[c][l].coefsend {
                        let raw = gb.read(self.lms[c][l].bitsend).wrapping_shl(shift_left as u32);
                        self.lms[c][l].coefs[j] = raw.wrapping_shr(shift_right as u32) as i16;
                    }
                }
            }
        }
        true
    }

    fn decode_lpc(&mut self, gb: &mut MsbBits<'_>) {
        self.lpc_order = gb.int(5) + 1;
        self.lpc_scaling = gb.int(4);
        let bits = self.lpc_scaling + gb.int(3) + 1;
        for c in 0..self.channels {
            for i in 0..self.lpc_order {
                self.lpc_coefs[c][i] = gb.read_signed(bits);
            }
        }
        self.do_lpc = true;
    }

    fn revert_lpc(&mut self, c: usize, count: usize) {
        let order = self.lpc_order;
        let shift = self.lpc_scaling as u32;
        let round: i64 = if shift > 0 { 1i64 << (shift - 1) } else { 0 };
        let coefs = &self.lpc_coefs[c];
        let history = &mut self.lpc_history[c];
        let r = &mut self.residues[c];
        for r_slot in &mut r[..count] {
            let mut p = 0i64;
            for k in 0..order {
                p += (coefs[k] as i64) * (history[k] as i64);
            }
            let sample = r_slot.wrapping_add(((p + round) >> shift) as i32);
            *r_slot = sample;
            for k in (1..order).rev() {
                history[k] = history[k - 1];
            }
            history[0] = sample;
        }
    }

    /// Reads channel `c`'s `count` residues: the number read from bits that were all present. Past
    /// the end of the data the rest are zero, so the filters still run over the decodable prefix.
    fn decode_residues(&mut self, gb: &mut MsbBits<'_>, c: usize, count: usize) -> usize {
        let mut i = 0usize;
        self.transient[c] = gb.bit();
        if self.transient[c] {
            self.transient_pos[c] = gb.int(floor_log2(count));
            if self.transient_pos[c] != 0 {
                self.transient[c] = false;
            }
            self.chans[c].transient_counter =
                self.chans[c].transient_counter.max(self.samples_per_frame / 2);
        } else if self.chans[c].transient_counter > 0 {
            self.transient[c] = true;
        }
        if self.seekable_tile {
            let mean = gb.read(self.bits_per_sample);
            self.ave_sum[c] = mean.wrapping_shl((self.movave_scaling + 1) as u32);
            let bits = if self.do_inter_ch_decorr {
                self.bits_per_sample + 1
            } else {
                self.bits_per_sample
            };
            self.residues[c][0] = gb.read_signed(bits);
            i = 1;
            if gb.exhausted() {
                self.residues[c][..count].fill(0);
                return 0;
            }
        }
        let shift = self.movave_scaling as u32;
        while i < count {
            let mut quotient = 0u32;
            // A run of ones reaching the end of the data has lost its terminating zero.
            let mut unterminated = false;
            while gb.bit() {
                quotient = quotient.wrapping_add(1);
                if gb.bits_left() <= 0 {
                    unterminated = true;
                    break;
                }
            }
            if quotient >= 32 {
                let extra_bits = gb.int(5) + 1;
                quotient = quotient.wrapping_add(gb.read(extra_bits));
            }
            let mean = (self.ave_sum[c].wrapping_add(1u32 << shift)) >> (shift + 1);
            let mut residue = if mean <= 1 {
                quotient
            } else {
                let rem_bits = bits_for(mean as usize);
                (quotient.wrapping_shl(rem_bits as u32)).wrapping_add(gb.read(rem_bits))
            };
            self.ave_sum[c] = residue
                .wrapping_add(self.ave_sum[c])
                .wrapping_sub(self.ave_sum[c] >> shift);
            if unterminated || gb.exhausted() {
                self.residues[c][i..count].fill(0);
                return i;
            }
            residue = (residue >> 1) ^ 0u32.wrapping_sub(residue & 1);
            self.residues[c][i] = residue as i32;
            i += 1;
        }
        count
    }

    fn use_high_update_speed(&mut self, c: usize) {
        if self.update_speed[c] == 16 {
            return;
        }
        for l in (0..self.lms_count[c]).rev() {
            let start = if self.v3_rtm { self.lms[c][l].recent } else { 0 };
            let order = self.lms[c][l].order;
            for k in 0..order {
                self.lms[c][l].updates[start + k] =
                    self.lms[c][l].updates[start + k].wrapping_mul(2);
            }
        }
        self.update_speed[c] = 16;
    }

    fn use_normal_update_speed(&mut self, c: usize) {
        if self.update_speed[c] == 8 {
            return;
        }
        for l in (0..self.lms_count[c]).rev() {
            let start = if self.v3_rtm { self.lms[c][l].recent } else { 0 };
            let order = self.lms[c][l].order;
            for k in 0..order {
                self.lms[c][l].updates[start + k] /= 2;
            }
        }
        self.update_speed[c] = 8;
    }

    fn revert_cdlms(&mut self, c: usize, count: usize) {
        let range = 1i32 << (self.bits_per_sample - 1);
        let speed = self.update_speed[c] as i16;
        let res = &mut self.residues[c];
        for l in (0..self.lms_count[c]).rev() {
            let f = &mut self.lms[c][l];
            let order = f.order;
            if order == 0 {
                continue;
            }
            for r_slot in &mut res[..count] {
                let residue = *r_slot;
                let sign: i16 = if residue > 0 {
                    1
                } else if residue < 0 {
                    -1
                } else {
                    0
                };
                let mut sum = 0i32;
                let r = f.recent;
                for k in 0..order {
                    sum = sum.wrapping_add((f.coefs[k] as i32).wrapping_mul(f.prev[r + k]));
                    f.coefs[k] = f.coefs[k].wrapping_add(sign.wrapping_mul(f.updates[r + k]));
                }
                let pred = ((1u32 << f.scaling) as i32 >> 1).wrapping_add(sum);
                let input = residue.wrapping_add(pred >> f.scaling);
                let mut recent = f.recent;
                if recent > 0 {
                    recent -= 1;
                } else {
                    for k in 0..order {
                        f.prev[order + k] = f.prev[k];
                        f.updates[order + k] = f.updates[k];
                    }
                    recent = order - 1;
                }
                f.prev[recent] = input.clamp(-range, range - 1);
                f.updates[recent] = if input > 0 {
                    speed
                } else if input < 0 {
                    -speed
                } else {
                    0
                };
                f.updates[recent + (order >> 4)] >>= 2;
                f.updates[recent + (order >> 3)] >>= 1;
                f.recent = recent;
                *r_slot = input;
            }
        }
    }

    fn revert_mclms(&mut self, count: usize) {
        let order = self.mclms_order;
        let n = self.channels;
        let range = 1i32 << (self.bits_per_sample - 1);
        let mut pred = vec![0i32; n];
        for i in 0..count {
            for (ch, pred_ch) in pred.iter_mut().enumerate().take(n) {
                *pred_ch = 0;
                if !self.is_channel_coded[ch] {
                    continue;
                }
                let mut p = 0i32;
                for k in 0..(order * n) {
                    p = p.wrapping_add(
                        self.mclms_prev[k + self.mclms_recent]
                            .wrapping_mul(self.mclms_coeffs[k + order * n * ch]),
                    );
                }
                for k in 0..ch {
                    p = p.wrapping_add(
                        self.residues[k][i].wrapping_mul(self.mclms_coeffs_cur[k + n * ch]),
                    );
                }
                p = p.wrapping_add((1u32 << self.mclms_scaling) as i32 >> 1);
                p >>= self.mclms_scaling;
                *pred_ch = p;
                self.residues[ch][i] = self.residues[ch][i].wrapping_add(p);
            }
            for (ch, &pred_ch) in pred.iter().enumerate().take(n) {
                let error = self.residues[ch][i].wrapping_sub(pred_ch);
                if error > 0 {
                    for k in 0..(order * n) {
                        let idx = k + ch * order * n;
                        let v = self.mclms_coeffs[idx]
                            .wrapping_add(self.mclms_updates[self.mclms_recent + k]);
                        self.mclms_coeffs[idx] = (v as i16) as i32;
                    }
                    for j in 0..ch {
                        let idx = ch * n + j;
                        let v = self.mclms_coeffs_cur[idx]
                            .wrapping_add(sign_i32(self.residues[j][i]));
                        self.mclms_coeffs_cur[idx] = (v as i16) as i32;
                    }
                } else if error < 0 {
                    for k in 0..(order * n) {
                        let idx = k + ch * order * n;
                        let v = self.mclms_coeffs[idx]
                            .wrapping_sub(self.mclms_updates[self.mclms_recent + k]);
                        self.mclms_coeffs[idx] = (v as i16) as i32;
                    }
                    for j in 0..ch {
                        let idx = ch * n + j;
                        let v = self.mclms_coeffs_cur[idx]
                            .wrapping_sub(sign_i32(self.residues[j][i]));
                        self.mclms_coeffs_cur[idx] = (v as i16) as i32;
                    }
                }
            }
            for ch in (0..n).rev() {
                self.mclms_recent -= 1;
                let s = self.residues[ch][i];
                self.mclms_prev[self.mclms_recent] = s.clamp(-range, range - 1);
                self.mclms_updates[self.mclms_recent] = sign_i32(s);
            }
            if self.mclms_recent == 0 {
                for k in 0..(order * n) {
                    self.mclms_prev[order * n + k] = self.mclms_prev[k];
                    self.mclms_updates[order * n + k] = self.mclms_updates[k];
                }
                self.mclms_recent = n * order;
            }
        }
    }

    fn revert_ac_filter(&mut self, count: usize) {
        let order = self.ac_order;
        let scaling = self.ac_scaling as u32;
        for c in 0..self.channels {
            for i in 0..order.min(count) {
                let mut pred = 0i32;
                for j in 0..order {
                    pred = pred.wrapping_add(if i <= j {
                        self.ac_coeffs[j].wrapping_mul(self.ac_prev[c][j - i])
                    } else {
                        self.residues[c][i - j - 1].wrapping_mul(self.ac_coeffs[j])
                    });
                }
                self.residues[c][i] = self.residues[c][i].wrapping_add(pred >> scaling);
            }
            if order < count {
                for i in order..count {
                    let mut pred = 0i32;
                    for j in 0..order {
                        pred = pred.wrapping_add(
                            self.residues[c][i - j - 1].wrapping_mul(self.ac_coeffs[j]),
                        );
                    }
                    self.residues[c][i] = self.residues[c][i].wrapping_add(pred >> scaling);
                }
            }
            for j in (0..order).rev() {
                self.ac_prev[c][j] = if count <= j {
                    self.ac_prev[c][j - count]
                } else {
                    self.residues[c][count - j - 1]
                };
            }
        }
    }
}

impl AudioDecoder for WmaLosslessDecoder {
    fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    fn channels(&self) -> usize {
        self.channels
    }

    fn speakers(&self) -> &[u32] {
        &self.speakers
    }

    /// A packet's time is the output time of the first frame that starts in it. A frame completed by
    /// this packet's leading bits comes before that time; without length prefixes every frame waits
    /// for the next packet, so the output starts at the previous packet's time.
    fn output_pts_ns(&mut self, input_pts_ns: i64, _frames: usize) -> i64 {
        let carried = input_pts_ns - (self.carried_frames as f64 * 1e9 / self.sample_rate).round() as i64;
        let held = if self.len_prefix { None } else { self.previous_pts_ns };
        self.previous_pts_ns = Some(input_pts_ns);
        held.unwrap_or(carried)
    }

    fn decode(&mut self, packet: &[u8]) -> Option<&[f32]> {
        self.integer = false;
        let samples = self.decode_samples(packet)?;
        Some(&self.pcm[..samples])
    }

    fn drain(&mut self) -> Option<&[f32]> {
        self.integer = false;
        let samples = self.drain_samples()?;
        Some(&self.pcm[..samples])
    }

    fn integer_bits(&self) -> Option<u32> {
        Some(self.bits_per_sample as u32)
    }

    fn decode_i32(&mut self, packet: &[u8]) -> Option<&[i32]> {
        self.integer = true;
        let samples = self.decode_samples(packet)?;
        Some(&self.ints[..samples])
    }

    fn drain_i32(&mut self) -> Option<&[i32]> {
        self.integer = true;
        let samples = self.drain_samples()?;
        Some(&self.ints[..samples])
    }

    fn reset(&mut self) {
        self.packet_loss = true;
        self.previous_pts_ns = None;
        self.reservoir.reset(0);
        self.gb_pos = 0;
        for c in 0..self.channels {
            self.lms[c][0].order = 0;
        }
    }
}

#[inline]
fn sign_i32(v: i32) -> i32 {
    if v > 0 {
        1
    } else if v < 0 {
        -1
    } else {
        0
    }
}

#[inline]
fn floor_log2(v: usize) -> usize {
    if v <= 1 {
        0
    } else {
        usize::BITS as usize - 1 - v.leading_zeros() as usize
    }
}

#[inline]
fn bits_for(v: usize) -> usize {
    if v <= 1 {
        0
    } else {
        let mut b = floor_log2(v);
        if (1usize << b) < v {
            b += 1;
        }
        b
    }
}
