//! Reference tests against the test-media folder: decodes a file the way the player does (packet
//! times, decoder output times, priming and padding cuts) and compares the result with a stored
//! reference decode, channel by channel, matched by speaker label.
//!
//! The media folder comes from `DOVO_TEST_MEDIA`; when it is unset the tests return early. When it is
//! set, a missing file fails the test (the folder is expected to be complete).

use std::path::PathBuf;
use std::sync::Arc;

use super::AudioDecoder;
use super::speakers::speaker::*;
use crate::containers;
use crate::io::FileSource;
use crate::media::{Container, TrackKind};

/// `rel` inside the media folder, or None when `DOVO_TEST_MEDIA` is unset.
pub fn media(rel: &str) -> Option<PathBuf> {
    let root = std::env::var_os("DOVO_TEST_MEDIA")?;
    let path = PathBuf::from(root).join(rel);
    assert!(path.exists(), "missing test media {}", path.display());
    Some(path)
}

pub struct Decoded {
    pub rate: f64,
    pub channels: usize,
    pub speakers: Vec<u32>,
    /// Interleaved samples.
    pub pcm: Vec<f32>,
}

impl Decoded {
    pub fn frames(&self) -> usize {
        self.pcm.len() / self.channels.max(1)
    }
}

fn container_for(ext: &str) -> Container {
    match ext {
        "mka" | "mkv" | "webm" => Container::Matroska,
        "ogg" | "opus" | "oga" => Container::Ogg,
        "wma" | "asf" | "wmv" => Container::Asf,
        "rm" | "ra" | "rmvb" => Container::RealMedia,
        "ts" | "m2ts" => Container::MpegTs,
        "mp4" | "m4a" | "mov" => Container::Mp4,
        "avi" => Container::Avi,
        "wav" | "at3" => Container::AudioFile,
        _ => Container::Elementary,
    }
}

/// Decodes the first audio track of `path` as the player does: each packet's time less the
/// track's codec delay, the decoder's output time, and the cuts before time zero, before a chained
/// link's start, and of the container's end padding.
pub fn decode_file(path: &std::path::Path) -> Decoded {
    decode_file_with(path, &|track| super::open(track))
}

/// `decode_file` with the decoders `open` makes for the track (and its format changes).
pub fn decode_file_with(
    path: &std::path::Path,
    open: &dyn Fn(&crate::media::Track) -> Option<Box<dyn AudioDecoder>>,
) -> Decoded {
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    let source = Arc::new(FileSource::open(path).expect("open media"));
    let mut reader = containers::open(source, container_for(&ext), &ext)
        .or_else(|| containers::open(Arc::new(FileSource::open(path).unwrap()), Container::Elementary, &ext))
        .unwrap_or_else(|| panic!("no reader for {}", path.display()));
    let track = reader
        .tracks()
        .iter()
        .find(|t| t.kind == TrackKind::Audio)
        .cloned()
        .unwrap_or_else(|| panic!("no audio track in {}", path.display()));
    let mut decoder = open(&track).unwrap_or_else(|| panic!("no decoder for {}", track.codec_id));
    let mut delay = track.codec_delay_ns;
    let mut out = Decoded { rate: 0.0, channels: 0, speakers: Vec::new(), pcm: Vec::new() };
    while let Some(p) = reader.next_packet() {
        if p.track != track.number {
            continue;
        }
        if let Some(t) = p.format.as_deref() {
            decoder = open(t).expect("decoder for the new format");
            delay = t.codec_delay_ns;
        }
        // As the player: the output time is asked after every decode, also one with no output.
        let decoded = decoder.decode(&p.data).map(<[f32]>::to_vec);
        let channels = decoder.channels();
        let frames = decoded.as_ref().map_or(0, |s| s.len() / channels.max(1));
        let pts = decoder.output_pts_ns(p.pts_ns - delay, frames);
        let Some(samples) = decoded else { continue };
        if p.decode_only || frames == 0 {
            continue;
        }
        if out.channels == 0 {
            out.rate = decoder.sample_rate();
            out.channels = channels;
            out.speakers = decoder.speakers().to_vec();
        }
        assert_eq!(channels, out.channels, "channel count changed mid-stream");
        let rate = decoder.sample_rate();
        let count = |ns: i64| ((ns as f64) * rate / 1e9).round() as i64;
        let from = p.trim_before_ns.unwrap_or(0).max(0);
        let mut first = if from > pts { count(from - pts) } else { 0 };
        let mut last = frames as i64;
        if p.discard_padding_ns > 0 {
            last -= count(p.discard_padding_ns);
        }
        if let Some((stated, precision)) = p.stated_duration {
            let decoded = (frames as f64 / rate * 1e9) as i64;
            if decoded - stated > precision {
                last = last.min(count(stated));
            }
        }
        first = first.max(0);
        last = last.min(frames as i64);
        if last > first {
            out.pcm.extend_from_slice(&samples[first as usize * channels..last as usize * channels]);
        }
    }
    if out.channels > 0
        && let Some(tail) = decoder.drain()
    {
        out.pcm.extend_from_slice(tail);
    }
    dump(path, &out);
    out
}

/// The decode through the integer output (`decode_i32`, every packet, no cuts) as fractions of
/// full scale, or None for decoders without one.
pub fn decode_file_i32(path: &std::path::Path) -> Option<Decoded> {
    let (track, packets) = packets(path);
    let mut d = super::open(&track)?;
    let bits = d.integer_bits()?;
    let scale = 1.0 / (1u64 << (bits - 1)) as f64;
    let mut out = Decoded { rate: d.sample_rate(), channels: 0, speakers: Vec::new(), pcm: Vec::new() };
    for (_, data) in &packets {
        if let Some(s) = d.decode_i32(data) {
            out.pcm.extend(s.iter().map(|&v| (v as f64 * scale) as f32));
        }
    }
    if let Some(s) = d.drain_i32() {
        out.pcm.extend(s.iter().map(|&v| (v as f64 * scale) as f32));
    }
    out.channels = d.channels();
    out.speakers = d.speakers().to_vec();
    Some(out)
}

/// The audio track's packets of `path` (pts, data) and the track.
fn packets(path: &std::path::Path) -> (crate::media::Track, Vec<(i64, Vec<u8>)>) {
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    let mut reader = containers::open(Arc::new(FileSource::open(path).unwrap()), container_for(&ext), &ext).unwrap();
    let track = reader.tracks().iter().find(|t| t.kind == TrackKind::Audio).cloned().unwrap();
    let mut out = Vec::new();
    while let Some(p) = reader.next_packet() {
        if p.track == track.number {
            out.push((p.pts_ns - track.codec_delay_ns, p.data));
        }
    }
    (track, out)
}

/// Asserts that after a seek (a reset decoder fed from a later packet) the output lands at the
/// same times as decoding from the start: for seek points through the stream, the decoded audio
/// once decodable again (past the decoder's pre-roll) lines up with the from-start decode with no
/// offset.
pub fn assert_seek_aligned(rel: &str) {
    let Some(path) = media(rel) else { return };
    let (track, packets) = packets(&path);
    let decode = |from: usize| -> Vec<(i64, Vec<f32>)> {
        let mut d = super::open(&track).unwrap();
        let mut out = Vec::new();
        for (pts, data) in &packets[from..] {
            let decoded = d.decode(data).map(<[f32]>::to_vec);
            let frames = decoded.as_ref().map_or(0, |s| s.len() / d.channels());
            let at = d.output_pts_ns(*pts, frames);
            if let Some(s) = decoded {
                out.push((at, s));
            }
        }
        out
    };
    let full = decode(0);
    let probe = super::open(&track).unwrap();
    let (rate, channels) = (probe.sample_rate(), probe.channels());
    let index = |ns: i64| (ns as f64 * rate / 1e9).round() as i64;
    // The from-start decode, gapless: sample n sits at the first output's time plus n samples.
    let start = index(full[0].0);
    let timeline: Vec<f32> = full.iter().flat_map(|(_, s)| s.iter().copied()).collect();
    // Container times are only as precise as their muxer made them (ASF: whole milliseconds,
    // stamped up to two off).
    let slack = (2.0 * rate / 1000.0).ceil() as i64;
    for step in 1..4 {
        let from = packets.len() * step / 4;
        let resumed = decode(from);
        // The player decodes the decoder's pre-roll before the seek target without playing it.
        let decodable = resumed.first().map_or(0, |(pts, _)| pts + probe.pre_roll_ns());
        for (pts, s) in resumed.iter().filter(|(pts, _)| *pts >= decodable).take(3) {
            let at = index(*pts) - start;
            let frames = (s.len() / channels) as i64;
            let mut best = (f64::MIN, 0i64);
            for lag in -2 * frames..=2 * frames {
                let base = at + lag;
                if base < 0 || ((base + frames) as usize) * channels > timeline.len() {
                    continue;
                }
                let reference = &timeline[base as usize * channels..(base + frames) as usize * channels];
                let dot: f64 = reference.iter().zip(s).map(|(a, b)| *a as f64 * *b as f64).sum();
                let energy: f64 = reference.iter().map(|a| (*a as f64).powi(2)).sum::<f64>().max(1e-12);
                let score = dot / energy.sqrt();
                if score > best.0 {
                    best = (score, lag);
                }
            }
            if best.1.abs() > slack {
                fail(format!("{rel}: after a seek to packet {from}, output at {pts} ns lands {} samples off", best.1));
                break;
            }
        }
    }
}

/// Asserts that after a seek the output, once decodable again (past the decoder's pre-roll), is the
/// from-start decode sample for sample (decoders whose output depends only on the stream), at the
/// same time within the container's time precision (2 ms; RealMedia blocks carry whole
/// milliseconds).
pub fn assert_seek_exact(rel: &str) {
    let Some(path) = media(rel) else { return };
    let (track, packets) = packets(&path);
    let decode = |from: usize| -> Vec<(i64, Vec<f32>)> {
        let mut d = super::open(&track).unwrap();
        let mut out = Vec::new();
        for (pts, data) in &packets[from..] {
            let decoded = d.decode(data).map(<[f32]>::to_vec);
            let frames = decoded.as_ref().map_or(0, |s| s.len() / d.channels());
            let at = d.output_pts_ns(*pts, frames);
            if let Some(s) = decoded {
                out.push((at, s));
            }
        }
        out
    };
    let full = decode(0);
    let probe = super::open(&track).unwrap();
    let (rate, channels) = (probe.sample_rate(), probe.channels());
    let index = |ns: i64| (ns as f64 * rate / 1e9).round() as i64;
    let start = index(full[0].0);
    let timeline: Vec<f32> = full.iter().flat_map(|(_, s)| s.iter().copied()).collect();
    let slack = (2.0 * rate / 1000.0).ceil() as i64;
    for step in 1..4 {
        let from = packets.len() * step / 4;
        let resumed = decode(from);
        let decodable = resumed.first().map_or(0, |(pts, _)| pts + probe.pre_roll_ns());
        let mut compared = 0;
        for (pts, s) in resumed.iter().filter(|(pts, _)| *pts >= decodable).take(3) {
            let at = index(*pts) - start;
            let same = (-slack..=slack).any(|lag| {
                let base = (at + lag) * channels as i64;
                base >= 0 && timeline.get(base as usize..base as usize + s.len()).is_some_and(|r| r == &s[..])
            });
            if !same {
                fail(format!("{rel}: after a seek to packet {from}, output at {pts} ns is not the from-start output"));
                break;
            }
            compared += 1;
        }
        assert!(compared > 0, "{rel}: nothing compared after a seek to packet {from}");
    }
}

/// With `DOVO_REFTEST_DUMP` naming a folder, writes the decode there (`<file name>.f32`, interleaved)
/// for a closer look at a mismatch.
pub fn dump(path: &std::path::Path, decoded: &Decoded) {
    if let Some(dir) = std::env::var_os("DOVO_REFTEST_DUMP") {
        let bytes: Vec<u8> = decoded.pcm.iter().flat_map(|v| v.to_le_bytes()).collect();
        let name = format!("{}.f32", path.file_name().unwrap().to_string_lossy());
        std::fs::write(std::path::Path::new(&dir).join(name), bytes).expect("write dump");
    }
}

/// A reference decode stored as raw interleaved little-endian samples.
pub enum RefFormat {
    S16,
    S32,
    F32,
}

/// The reference samples as `f32` in [-1, 1).
pub fn read_reference(path: &std::path::Path, format: RefFormat) -> Vec<f32> {
    let bytes = std::fs::read(path).expect("read reference");
    match format {
        RefFormat::S16 => bytes.as_chunks::<2>().0.iter().map(|c| i16::from_le_bytes(*c) as f32 / 32768.0).collect(),
        RefFormat::S32 => {
            bytes.as_chunks::<4>().0.iter().map(|c| i32::from_le_bytes(*c) as f32 / 2_147_483_648.0).collect()
        }
        RefFormat::F32 => bytes.as_chunks::<4>().0.iter().map(|c| f32::from_le_bytes(*c)).collect(),
    }
}

/// Speaker labels for the reference's channel names (WAVE / common layout names).
pub fn labels(names: &[&str]) -> Vec<u32> {
    let side_present = names.iter().any(|n| *n == "SL" || *n == "SR");
    names
        .iter()
        .map(|n| match *n {
            "FL" => LEFT,
            "FR" => RIGHT,
            "FC" => CENTER,
            "LFE" => LFE,
            // Without side channels the back pair is the surround pair.
            "BL" if !side_present => LEFT_SURROUND,
            "BR" if !side_present => RIGHT_SURROUND,
            "BL" => REAR_SURROUND_LEFT,
            "BR" => REAR_SURROUND_RIGHT,
            "SL" => LEFT_SURROUND,
            "SR" => RIGHT_SURROUND,
            "BC" => CENTER_SURROUND,
            "FLC" => LEFT_CENTER,
            "FRC" => RIGHT_CENTER,
            "TFL" => VERTICAL_HEIGHT_LEFT,
            "TFR" => VERTICAL_HEIGHT_RIGHT,
            "TFC" => VERTICAL_HEIGHT_CENTER,
            "TC" => TOP_CENTER_SURROUND,
            "TBL" => TOP_BACK_LEFT,
            "TBR" => TOP_BACK_RIGHT,
            "TBC" => TOP_BACK_CENTER,
            "WL" => LEFT_WIDE,
            "WR" => RIGHT_WIDE,
            "LFE2" => LFE2,
            other => panic!("unknown channel name {other}"),
        })
        .collect()
}

/// Fails the test, or with `DOVO_REFTEST_SURVEY` set only reports (to list every case's state).
fn fail(message: String) {
    if std::env::var_os("DOVO_REFTEST_SURVEY").is_some() {
        eprintln!("FAIL {message}");
    } else {
        panic!("{message}");
    }
}

/// For each reference channel, the index of our channel with the same speaker label.
fn channel_map(name: &str, ours: &Decoded, reference: &[u32]) -> Option<Vec<usize>> {
    let map: Option<Vec<usize>> =
        reference.iter().map(|label| ours.speakers.iter().position(|s| s == label)).collect();
    if ours.channels != reference.len() || map.is_none() {
        fail(format!("{name}: speakers ours {:?}, reference {:?}", ours.speakers, reference));
        return None;
    }
    map
}

fn same_length(name: &str, ours: &Decoded, reference: &[f32], channels: usize) -> bool {
    let theirs = reference.len() / channels.max(1);
    if ours.frames() != theirs {
        fail(format!("{name}: frames ours {} reference {theirs}", ours.frames()));
        return false;
    }
    true
}

/// Asserts our decode equals the reference sample for sample at `bits` of precision (lossless
/// codecs): same frame count, channels matched by speaker label.
pub fn assert_bit_exact(name: &str, ours: &Decoded, reference: &[f32], layout: &[u32], bits: u32) {
    let Some(map) = channel_map(name, ours, layout) else { return };
    let channels = layout.len();
    if !same_length(name, ours, reference, channels) {
        return;
    }
    let scale = (1u64 << (bits - 1)) as f64;
    let mut differ = 0usize;
    let mut first = None;
    for (i, frame) in reference.chunks_exact(channels).enumerate() {
        for (rc, &want) in frame.iter().enumerate() {
            let got = ours.pcm[i * channels + map[rc]];
            let (g, w) = ((got as f64 * scale).round() as i64, (want as f64 * scale).round() as i64);
            if g != w {
                differ += 1;
                first.get_or_insert((i, rc, g, w));
            }
        }
    }
    if let Some((i, rc, g, w)) = first {
        fail(format!(
            "{name}: {differ} samples differ, first at frame {i} speaker {}: ours {g} reference {w}",
            layout[rc]
        ));
    }
}

/// Signal-to-noise ratio in dB of our decode against the reference over all channels (matched by
/// speaker label); None when the layouts or lengths differ.
pub fn snr_db(name: &str, ours: &Decoded, reference: &[f32], layout: &[u32]) -> Option<f64> {
    let map = channel_map(name, ours, layout)?;
    let channels = layout.len();
    if !same_length(name, ours, reference, channels) {
        return None;
    }
    let (mut signal, mut noise) = (0f64, 0f64);
    for (i, frame) in reference.chunks_exact(channels).enumerate() {
        for (rc, &want) in frame.iter().enumerate() {
            let got = ours.pcm[i * channels + map[rc]] as f64;
            signal += (want as f64) * (want as f64);
            noise += (got - want as f64) * (got - want as f64);
        }
    }
    Some(if noise == 0.0 { f64::INFINITY } else { 10.0 * (signal / noise).log10() })
}

/// Asserts the SNR bound.
pub fn assert_snr(name: &str, ours: &Decoded, reference: &[f32], layout: &[u32], min_db: f64) {
    let Some(snr) = snr_db(name, ours, reference, layout) else { return };
    eprintln!("{name}: {snr:.1} dB");
    if snr < min_db {
        fail(format!("{name}: SNR {snr:.1} dB below {min_db} dB"));
    }
}

/// A reference decode written by `tool/native_codecs/bitexact.py refs` (`refs/<rel>.<fmt>` and its
/// `.layout` channel names), as samples and speaker labels.
pub fn generated(rel: &str, format: RefFormat) -> (Vec<f32>, Vec<u32>) {
    let ext = match format {
        RefFormat::S16 => "s16",
        RefFormat::S32 => "s32",
        RefFormat::F32 => "f32",
    };
    let pcm = media(&format!("refs/{rel}.{ext}")).expect("media folder");
    let layout = std::fs::read_to_string(media(&format!("refs/{rel}.layout")).unwrap()).unwrap();
    let names: Vec<&str> = layout.split_whitespace().collect();
    (read_reference(&pcm, format), labels(&names))
}

impl Decoded {
    /// Our samples as the 16-bit integers a reference decoder writes (rounded, clipped).
    pub fn quantized_s16(&self) -> Decoded {
        Decoded {
            rate: self.rate,
            channels: self.channels,
            speakers: self.speakers.clone(),
            pcm: self.pcm.iter().map(|&v| (v * 32768.0).round().clamp(-32768.0, 32767.0) / 32768.0).collect(),
        }
    }
}

mod cases {
    use super::*;

    fn lossless(rel: &str, bits: u32) {
        let Some(path) = media(rel) else { return };
        let ours = decode_file(&path);
        let (reference, layout) = generated(rel, RefFormat::S32);
        assert_bit_exact(rel, &ours, &reference, &layout, bits);
        if let Some(ints) = decode_file_i32(&path) {
            assert_bit_exact(&format!("{rel} (integer output)"), &ints, &reference, &layout, bits);
        }
        eprintln!("{rel}: {} frames bit-exact", ours.frames());
    }

    fn lossy(rel: &str, min_db: f64) {
        let Some(path) = media(rel) else { return };
        let ours = decode_file(&path);
        let (reference, layout) = generated(rel, RefFormat::F32);
        assert_snr(rel, &ours, &reference, &layout, min_db)
    }

    /// A stored 16-bit reference decode: ours rounded to 16 bits the same way first.
    fn lossy_s16(rel: &str, reference: &str, names: &[&str], min_db: f64) {
        let Some(path) = media(rel) else { return };
        let ours = decode_file(&path).quantized_s16();
        let reference = read_reference(&media(reference).unwrap(), RefFormat::S16);
        assert_snr(rel, &ours, &reference, &labels(names), min_db)
    }

    #[test]
    fn truehd_matches_reference_bit_exact() {
        for rel in ["fate-suite/truehd/atmos.thd", "fate-suite/truehd/ticket-1726-monocut.thd"] {
            lossless(rel, 24);
        }
        // Captures that start mid-unit: the decoder fed from the first major sync.
        for (rel, rate, channels) in [
            ("fate-suite/lossless-audio/truehd_5.1.raw", 48000.0, 6),
            ("fate-suite/lossless-audio/luckynight-partial.mlp", 44100.0, 2),
        ] {
            let Some(path) = media(rel) else { return };
            let bytes = std::fs::read(&path).unwrap();
            let sync = bytes.windows(3).position(|w| w == [0xF8, 0x72, 0x6F]).unwrap() - 4;
            let mut decoder = super::super::truehd::TrueHdDecoder::new(rate, channels).unwrap();
            let pcm = decoder.decode(&bytes[sync..]).unwrap().to_vec();
            let ours = Decoded { rate, channels: decoder.channels(), speakers: decoder.speakers().to_vec(), pcm };
            let (reference, layout) = generated(rel, RefFormat::S32);
            assert_bit_exact(rel, &ours, &reference, &layout, 24);
            assert_eq!(decoder.lossless_check_failures(), 0, "{rel}: lossless checks");
        }
    }

    #[test]
    fn dts_core_and_lossless_match_reference_bit_exact() {
        for rel in [
            "fate-suite/dts/dts_es.dts",
            "fate-suite/dts/master_audio_7.1_24bit.dts",
            "fate-suite/dts/dcadec-suite/xll_51_16_192_768_0.dtshd",
            "fate-suite/dts/dcadec-suite/xll_51_16_192_768_1.dtshd",
            "fate-suite/dts/dcadec-suite/xll_51_24_48_768.dtshd",
            "fate-suite/dts/dcadec-suite/xll_51_24_48_none.dtshd",
            "fate-suite/dts/dcadec-suite/xll_71_24_48_768_0.dtshd",
            "fate-suite/dts/dcadec-suite/xll_71_24_48_768_1.dtshd",
            "fate-suite/dts/dcadec-suite/xll_71_24_96_768.dtshd",
            "fate-suite/dts/dcadec-suite/xll_x96_51_24_96_1509.dtshd",
            "fate-suite/dts/dcadec-suite/xll_xch_61_24_48_768.dtshd",
        ] {
            lossless(rel, 24);
        }
    }

    #[test]
    fn wma_lossless_matches_reference_bit_exact() {
        for rel in ["fate-suite/lossless-audio/master_audio_2.0_24bit.wma", "fate-suite/lossless-audio/g2_24bit.wma"] {
            lossless(rel, 24);
        }
    }

    /// Files that end inside their last frame. A frame decodes up to the first sample whose bits run
    /// past the end of the data (the prediction filters are causal, so every sample before it is
    /// exact). The reference decoder reads on past the end and fills the rest of the frame from bits
    /// that are not in the file.
    /// - luckynight-partial.wma: the cut frame keeps 1881 of its 2048 samples, which are the song's
    ///   own (its lossless copy, audio/ape/luckynight-*.ape, has them); the stored decode's other 167
    ///   differ from the song.
    /// - Mega_Weird_Audio_Test_24bit.wma: 7673 bits are left for the last frame (its neighbours take
    ///   about 22600); the first channel's residues use them all, so the second channel has no bits
    ///   and no sample of the frame decodes; the stored decode has 2048 frames there.
    #[test]
    fn wma_lossless_cut_files_decode_the_samples_their_bits_carry() {
        for (rel, invented) in [
            ("fate-suite/lossless-audio/luckynight-partial.wma", 167),
            ("fate-suite/lossless-audio/Mega_Weird_Audio_Test_24bit.wma", 2048),
        ] {
            let Some(path) = media(rel) else { return };
            let (reference, layout) = generated(rel, RefFormat::S32);
            let channels = layout.len();
            for ours in [decode_file(&path), decode_file_i32(&path).unwrap()] {
                assert_eq!(ours.frames() + invented, reference.len() / channels, "{rel}: frames");
                assert_bit_exact(rel, &ours, &reference[..ours.pcm.len()], &layout, 24);
            }
        }
        let Some(song) = media("audio/ape/luckynight-mac399-c2000.ape") else { return };
        let song = decode_file(&song);
        let rel = "fate-suite/lossless-audio/luckynight-partial.wma";
        let ours = decode_file(&media(rel).unwrap());
        let (reference, _) = generated(rel, RefFormat::S32);
        let end = ours.pcm.len();
        // The 209 whole frames, then the cut frame's decodable samples: the song's.
        assert_eq!(&ours.pcm[209 * 2048 * 2..], &song.pcm[209 * 2048 * 2..end], "{rel}: the cut frame");
        // The stored decode's next frame is not.
        assert_ne!(reference[end..end + 2], song.pcm[end..end + 2], "{rel}: past the data");
    }

    /// A WMA Lossless stream cut inside a packet decodes to the whole stream's samples up to where
    /// its bits end: frames whole or cut, nothing invented.
    #[test]
    fn wma_lossless_cut_packet_decodes_a_prefix_of_the_stream() {
        let rel = "fate-suite/lossless-audio/master_audio_2.0_24bit.wma";
        let Some(path) = media(rel) else { return };
        let (track, packets) = packets(&path);
        let decode = |cut: Option<(usize, usize)>| -> Vec<i32> {
            let mut d = super::super::open(&track).unwrap();
            let mut out = Vec::new();
            for (k, (_, data)) in packets.iter().enumerate() {
                let data = match cut {
                    Some((at, len)) if k == at => &data[..len],
                    Some((at, _)) if k > at => break,
                    _ => &data[..],
                };
                out.extend_from_slice(d.decode_i32(data).unwrap_or(&[]));
            }
            out.extend_from_slice(d.drain_i32().unwrap_or(&[]));
            out
        };
        let whole = decode(None);
        let mut partial = 0;
        for (at, (_, data)) in packets.iter().enumerate().skip(1) {
            for eighth in 1..8 {
                let cut = decode(Some((at, data.len() * eighth / 8)));
                assert!(cut.len() <= whole.len() && cut[..] == whole[..cut.len()], "{rel}: cut {at}/{eighth}");
                partial += usize::from(cut.len() % (2048 * 2) != 0);
            }
        }
        assert!(partial > 0, "{rel}: no cut ended inside a frame");
    }

    #[test]
    fn tta_matches_reference_bit_exact() {
        for rel in ["audio/tta/inside.tta", "audio/tta/luckynight-partial.tta"] {
            lossless(rel, 24);
        }
    }

    #[test]
    fn ape_matches_reference_bit_exact() {
        for name in [
            "luckynight-mac380-c2000",
            "luckynight-mac392b2-c4000",
            "luckynight-mac399-c2000",
            "sh3-mac397-c2000",
            "ticket1675-mac399-c5000",
            "NoLegacy-cut",
        ] {
            lossless(&format!("audio/ape/{name}.ape"), 24);
        }
    }

    #[test]
    fn wavpack_matches_reference_bit_exact() {
        for name in [
            "16bit-partial",
            "24bit-partial",
            "8bit-partial",
            "12bit-partial",
            "4.0_16-bit",
            "4.0_24-bit",
            "false_stereo",
            "zero_lsbs",
            "fast-partial",
            "high-partial",
            "vhigh-partial",
            "panslab_sample_5.1_16bit-partial",
            "panslab_sample_7.1_16bit-partial",
            "eva_2.22_6.1_16bit-partial",
            "32bit_int-partial",
        ] {
            lossless(&format!("audio/wavpack/{name}.wv"), 24);
        }
        for name in ["mono_float-partial", "32bit_float-partial"] {
            let rel = format!("audio/wavpack/{name}.wv");
            let Some(path) = media(&rel) else { return };
            let ours = decode_file(&path);
            let (reference, layout) = generated(&rel, RefFormat::F32);
            assert_snr(&rel, &ours, &reference, &layout, f64::INFINITY);
        }
    }

    #[test]
    fn ra144_matches_reference_bit_exact() {
        lossless("real/ra3.ra", 16);
    }

    #[test]
    fn wma_standard_and_pro_match_reference() {
        for rel in [
            "seeds/wmv1_wmav1.asf",
            "seeds/wmv2_wmav2.wmv",
            "fate-suite/wmapro/Beethovens_9th-1_small.wma",
            "fate-suite/wmapro/latin_192_mulitchannel_cut.wma",
        ] {
            lossy(rel, 70.0);
        }
    }

    #[test]
    fn real_audio_matches_reference() {
        lossy_s16("real/ra_288.rm", "real/ra_288.pcm", &["FC"], 70.0);
        lossy_s16("real/ra4_288.ra", "real/ra4_288.pcm", &["FC"], 70.0);
        for rate in ["5k0", "6k5", "8k5"] {
            lossy_s16(&format!("real/sipr_{rate}.rm"), &format!("real/sipr_{rate}.pcm"), &["FC"], 70.0);
        }
    }

    /// Cook fills uncoded coefficients with noise of a coded level and random signs the bitstream
    /// leaves to the decoder: ours seeds them from each frame, the decoder that wrote ra_cook.pcm
    /// from its own generator, so whole decodes differ by decoder there (33 dB). The coded spectrum
    /// is compared alone, with the noise fill silenced on both sides (the reference from
    /// `bitexact.py refs --noise-free-decoder`), and the noise fill must carry the stored decode's
    /// power. A seek reproduces the from-start output exactly.
    #[test]
    fn cook_matches_reference() {
        let rel = "real/ra_cook.rm";
        let Some(path) = media(rel) else { return };
        let silenced = |track: &crate::media::Track| -> Option<Box<dyn AudioDecoder>> {
            let header = crate::codec::real_audio::RealAudioHeader::parse(track.codec_private.as_deref()?, false)?;
            let decoder = super::super::real::cook::CookDecoder::new(&header)?.without_noise();
            Some(Box::new(decoder))
        };
        let coded = decode_file_with(&path, &silenced);
        let (reference, layout) = generated(&format!("{rel}.noise-free"), RefFormat::F32);
        assert_snr(&format!("{rel} (coded spectrum)"), &coded, &reference, &layout, 70.0);

        let ours = decode_file(&path);
        let stored = read_reference(&media("real/ra_cook.pcm").unwrap(), RefFormat::S16);
        let power = |a: &[f32], b: &[f32]| {
            10.0 * (a.iter().zip(b).map(|(x, y)| (*x as f64 - *y as f64).powi(2)).sum::<f64>() / a.len() as f64).log10()
        };
        let (noise, stored_noise) = (power(&ours.pcm, &coded.pcm), power(&stored, &reference));
        eprintln!("{rel}: noise fill {noise:.2} dB, stored decode's {stored_noise:.2} dB");
        assert!((noise - stored_noise).abs() < 0.5, "{rel}: noise fill {noise:.2} dB, stored {stored_noise:.2} dB");
        assert_seek_exact(rel);
    }

    /// sipr_16k.rm is cut at 100000 bytes inside its last interleave block, whose rows are not all in
    /// the file: the reader drops it. The stored decode is that one block longer; it was made from
    /// the whole file (a decoder that fills the missing rows of this one decodes 0.96 s matching it
    /// at 2 dB).
    #[test]
    fn sipro_cut_file_decodes_its_complete_blocks() {
        let rel = "real/sipr_16k.rm";
        let Some(path) = media(rel) else { return };
        let (track, _) = packets(&path);
        let header = crate::codec::real_audio::RealAudioHeader::parse(track.codec_private.as_deref().unwrap(), false)
            .unwrap();
        let ours = decode_file(&path).quantized_s16();
        let block_frames = (header.frame_size * header.sub_packet_height / header.codec_frame_size()) as f64
            * header.frame_duration_ns() as f64
            * ours.rate
            / 1e9;
        let reference = read_reference(&media("real/sipr_16k.pcm").unwrap(), RefFormat::S16);
        assert_eq!(ours.frames() + block_frames.round() as usize, reference.len(), "{rel}: one block short");
        assert_snr(rel, &ours, &reference[..ours.pcm.len()], &labels(&["FC"]), 70.0);
    }

    #[test]
    fn atrac3_matches_reference() {
        for (name, reference) in [
            ("mc_sich_at3_066_small", Some("mc_sich_at3_066_small_with_band_fix.pcm")),
            ("mc_sich_at3_105_small", Some("mc_sich_at3_105_small_with_band_fix.pcm")),
            ("mc_sich_at3_132_small", None),
        ] {
            let rel = format!("real/{name}.wav");
            let Some(path) = media(&rel) else { return };
            let ours = decode_file(&path);
            match reference {
                Some(r) => {
                    let theirs = read_reference(&media(&format!("real/{r}")).unwrap(), RefFormat::S16);
                    assert_snr(&rel, &ours.quantized_s16(), &theirs, &labels(&["FL", "FR"]), 70.0);
                }
                None => {
                    let (theirs, _) = generated(&rel, RefFormat::F32);
                    assert_snr(&rel, &ours, &theirs, &labels(&["FL", "FR"]), 70.0);
                }
            }
        }
    }

    /// ATRAC3 clips from an open encoder fed synthetic signals, read the way the player reads them:
    /// RIFF (`.at3`, unscrambled frames), RealMedia (scrambled frames) and OMA, mono and stereo,
    /// joint stereo, 52 to 146 kbps. Same length and channel layout as the reference decode, and
    /// after a seek the output lands where the from-start decode has it. The references come from
    /// a comparison decoder that transforms the last coded subband's lines even when that subband
    /// starts on a band edge, as the conformance references above do (bitexact.py refs checks
    /// its release).
    #[test]
    fn atrac3_encoder_clips_match_reference() {
        for name in [
            "mono_052.at3",
            "mono_066.at3",
            "stereo_diff_066_js.at3",
            "stereo_diff_105.at3",
            "stereo_diff_132.at3",
            "stereo_pan_066_js.at3",
            "stereo_same_066_js.at3",
            "stereo_diff_066_js.rm",
            "stereo_diff_094_js.rm",
            "stereo_diff_105.rm",
            "stereo_diff_132.rm",
            "stereo_diff_146.rm",
            "stereo_same_132.rm",
            "stereo_diff_066_js.oma",
            "stereo_diff_132.oma",
            "stereo_pan_066_js.oma",
        ] {
            lossy(&format!("atrac3/{name}"), 70.0);
        }
        for rel in ["atrac3/stereo_diff_132.at3", "atrac3/stereo_diff_066_js.rm", "atrac3/stereo_pan_066_js.oma"] {
            assert_seek_aligned(rel);
        }
    }

    /// Musepack against the other decoder, which keeps the synthesis filter's 481-sample delay
    /// at the start and whole frames at the end; the original decoder (and ours) removes both, so
    /// the stream decodes to its stated length (the source's, as its lossless copy shows).
    #[test]
    fn musepack_matches_reference() {
        const DELAY: usize = 481;
        for v in ["7", "8"] {
            let rel = format!("audio/musepack/inside-mp{v}.mpc");
            let Some(path) = media(&rel) else { return };
            let ours = decode_file(&path);
            let source = decode_file(&media("audio/tta/inside.tta").unwrap());
            assert_eq!(ours.frames(), source.frames(), "{rel}: gapless length");
            let (reference, layout) = generated(&rel, RefFormat::F32);
            let start = DELAY * ours.channels;
            assert_snr(&rel, &ours, &reference[start..start + ours.pcm.len()], &layout, 70.0);
        }
    }

    #[test]
    fn vorbis_matches_reference_decoder() {
        for name in [
            "1.0-test_small",
            "1.0.1-test_small",
            "6",
            "beta3-test_small",
            "beta4-test_small",
            "chain-test1_small",
            "highrate-test_small",
            "lsp-test2_small",
            "lsp-test3_small",
            "lsp-test4_small",
            "lsp-test_small",
            "mono_small",
            "moog_small",
            "rc1-test_small",
            "rc2-test2_small",
            "rc2-test_small",
            "rc3-test_small",
            "sleepzor_small",
            "test-short2_small",
        ] {
            lossy(&format!("fate-suite/vorbis/{name}.ogg"), 70.0);
        }
    }

    #[test]
    fn opus_matches_conformance_vectors() {
        for n in 1..=12 {
            let rel = format!("fate-suite/opus/testvector{n:02}.mka");
            let Some(path) = media(&rel) else { return };
            let ours = decode_file(&path).quantized_s16();
            // Vectors 5 and 6 decode differently since the specification's 2017 update (RFC 8251).
            let suffix = if n == 5 || n == 6 { "_v2" } else { "" };
            let reference =
                read_reference(&media(&format!("fate-suite/opus/testvector{n:02}{suffix}.dec")).unwrap(), RefFormat::S16);
            eprintln!("{rel}: ours {} ch {} frames, reference {} samples", ours.channels, ours.frames(), reference.len());
            let names: &[&str] = if ours.channels == 1 { &["FC"] } else { &["FL", "FR"] };
            assert_snr(&rel, &ours, &reference, &labels(names), 0.0);
        }
    }

    #[test]
    fn seeking_lands_output_at_the_same_times() {
        // WMA: a packet's time is the output time of the first frame starting in it (a frame its
        // leading bits complete comes before it; WMA Pro's skipped first frame has its time).
        for rel in [
            "seeds/wmv2_wmav2.wmv",
            "samples-ffmpeg/wmv2/britannica.wmv",
            "fate-suite/wmapro/Beethovens_9th-1_small.wma",
            "fate-suite/wmapro/latin_192_mulitchannel_cut.wma",
            "fate-suite/lossless-audio/master_audio_2.0_24bit.wma",
            "fate-suite/lossless-audio/luckynight-partial.wma",
            "fate-suite/vorbis/moog_small.ogg",
        ] {
            assert_seek_aligned(rel);
        }
    }

    #[test]
    fn wma_voice_matches_reference_decoder() {
        for rate in ["7K", "11K", "19K"] {
            lossy(&format!("fate-suite/wmavoice/streaming_CBR-{rate}.wma"), 70.0);
        }
    }

    /// The original decoder's captures of these streams (2010: `.pcm`, 2023: `_ref.pcm`) are matched
    /// by no known decoder: ours and the comparison decoder (above, 73-93 dB apart) follow the
    /// published design of the postfilter but differ in voiced frames' fine detail, and the two
    /// captures disagree with each other (11 dB), one made with a stronger postfilter than the
    /// stream's strength field gives and one with a weaker. A guard: the decode must stay at least
    /// as close to both captures as it is now (within 0.5 dB).
    #[test]
    fn wma_voice_stays_as_close_to_the_original_decoder_captures() {
        for (rate, floors) in [("7K", [16.5, 13.0]), ("11K", [19.5, 17.1]), ("19K", [23.8, 20.2])] {
            let rel = format!("fate-suite/wmavoice/streaming_CBR-{rate}.wma");
            for (capture, floor) in ["", "_ref"].into_iter().zip(floors) {
                lossy_s16(&rel, &format!("fate-suite/wmavoice/streaming_CBR-{rate}{capture}.pcm"), &["FC"], floor);
            }
        }
    }
}
