//! Shared driver for the fuzz targets in `fuzz_targets/`: runs a container reader or a decoder
//! over fuzzer bytes the way the platform layers do (open, read, seek, decode, drain, reset) and
//! checks the contracts the platform layers rely on. A panic, an out-of-bounds access, a timeout or
//! an allocation past the libFuzzer limits is a failure.
//!
//! Decoder inputs are structured (see [`DecoderInput`]): a small header chooses the codec variant
//! and the track fields, and the rest is a stream of operations, mostly packets. The seed tool
//! (`examples/make_seeds.rs`) writes real tracks in the same form. The still-picture and deflate
//! targets are in [`image`], the vector drawing targets in [`draw`], the font engine's in [`font`], the PDF object layer's
//! in [`pdf`], the C kernels' twin checks in [`kernels`].

use std::collections::HashSet;
use std::sync::Arc;

use dovo_av::containers;
use dovo_av::decoders::{audio, video};
use dovo_av::types::{self, Container, Reader, Track, TrackKind};
use dovo_base::io::{MemorySource, Source};

pub mod draw;
pub mod font;
pub mod image;
pub mod kernels;
pub mod ops;
pub mod pdf;
pub mod recipe;
pub use draw::{DRAW_TARGETS, fuzz_draw};
pub use font::{FONT_TARGETS, fuzz_font};
pub use image::{IMAGE_TARGETS, fuzz_image};
pub use kernels::fuzz_kernel;
pub use pdf::{PDF_TARGETS, fuzz_pdf};

pub fn source(data: &[u8]) -> Source {
    Arc::new(MemorySource(data.into()))
}

// ---------------------------------------------------------------------------------------------
// Readers

/// Packets read in one pass; enough to walk every seed while keeping each run short.
const PACKETS_PER_PASS: usize = 3000;

/// Extensions the elementary readers tell formats apart by; the first input byte picks one.
pub const ELEMENTARY_EXTS: &[&str] = &[
    "", "mp3", "mp2", "aac", "adts", "ac3", "eac3", "dts", "dtshd", "thd", "mlp", "flac", "h264", "hevc",
    "vvc", "m2v", "m4v", "cmp", "obu", "ivf", "vc1", "rcv", "amr", "awb", "ape", "tta", "wv", "mpc",
    "dsf", "dff", "wav", "w64", "aiff", "caf", "au", "bik", "smk", "dv", "y4m", "pcm",
];

/// The first 4 KiB, which the elementary readers sniff.
pub fn head(data: &[u8]) -> &[u8] {
    &data[..data.len().min(4096)]
}

/// Splits an elementary-stream input into its extension and the file bytes.
pub fn split_ext(data: &[u8]) -> (&'static str, &[u8]) {
    match data.split_first() {
        Some((&b, rest)) => (ELEMENTARY_EXTS[b as usize % ELEMENTARY_EXTS.len()], rest),
        None => ("", data),
    }
}

/// The reader targets; `reader_elementary*` inputs start with an extension byte ([`split_ext`]).
pub const READER_TARGETS: &[&str] = &[
    "reader_matroska",
    "reader_mp4",
    "reader_mpeg_ts",
    "reader_mpeg_ps",
    "reader_avi",
    "reader_flv",
    "reader_ogg",
    "reader_asf",
    "reader_mxf",
    "reader_wtv",
    "reader_real_media",
    "reader_elementary",
    "reader_elementary_audio",
    "reader_elementary_video",
    "reader_pcm_files",
    "reader_oma",
    "reader_bink",
    "reader_smacker",
    "reader_dv",
    "reader_wavpack",
    "reader_musepack",
    "reader_amr",
    "reader_ape",
    "reader_tta",
    "reader_dsd",
];

/// Whether a reader target's inputs start with an extension byte.
pub fn takes_ext(name: &str) -> bool {
    name.starts_with("reader_elementary")
}

/// Opens one input of reader target `name`.
pub fn open_reader(name: &str, data: &[u8]) -> Option<Box<dyn Reader>> {
    use dovo_av::containers::{bink, dv, elementary, musepack, smacker, wavpack};
    use dovo_av::decoders::audio::{amr, ape, dsd, tta};
    fn boxed<R: Reader + 'static>(r: Option<R>) -> Option<Box<dyn Reader>> {
        r.map(|r| Box::new(r) as Box<dyn Reader>)
    }
    let (ext, data) = if takes_ext(name) { split_ext(data) } else { ("", data) };
    let s = source(data);
    let container = |c: Container| containers::open(s.clone(), c, ext);
    match name {
        "reader_matroska" => container(Container::Matroska),
        "reader_mp4" => container(Container::Mp4),
        "reader_mpeg_ts" => container(Container::MpegTs),
        "reader_mpeg_ps" => container(Container::MpegPs),
        "reader_avi" => container(Container::Avi),
        "reader_flv" => container(Container::Flv),
        "reader_ogg" => container(Container::Ogg),
        "reader_asf" => container(Container::Asf),
        "reader_mxf" => container(Container::Mxf),
        "reader_wtv" => container(Container::Wtv),
        "reader_real_media" => container(Container::RealMedia),
        "reader_elementary" => container(Container::Elementary),
        "reader_elementary_audio" => elementary::audio::open(s, head(data), ext),
        "reader_elementary_video" => elementary::video::open(s, head(data), ext),
        "reader_pcm_files" => elementary::pcm_files::open(s, head(data)),
        "reader_oma" => elementary::oma::open(s, head(data)),
        "reader_bink" => boxed(bink::BinkReader::open(s, "bik")),
        "reader_smacker" => boxed(smacker::SmackerReader::open(s, "smk")),
        "reader_dv" => boxed(dv::DvReader::open(s, "dv")),
        "reader_wavpack" => boxed(wavpack::WavPackReader::open(s)),
        "reader_musepack" => boxed(musepack::MusepackReader::open(s)),
        "reader_amr" => amr::open_reader(s, "amr"),
        "reader_ape" => ape::open_reader(s, "ape"),
        "reader_tta" => tta::open_reader(s, "tta"),
        "reader_dsd" => dsd::open_reader(s, "dsf"),
        _ => panic!("unknown reader target {name}"),
    }
}

/// Runs one input of reader target `name`.
pub fn fuzz_reader(name: &str, data: &[u8]) {
    if let Some(reader) = open_reader(name, data) {
        drive_reader(reader);
    }
}

/// Reads everything a player asks of a reader: metadata, packets, seeks, indexes, filters.
pub fn drive_reader(mut reader: Box<dyn Reader>) {
    let tracks: Vec<Track> = reader.tracks().to_vec();
    let duration = reader.duration_ns();
    let caps = reader.capabilities();
    let _ = reader.container();
    for a in reader.attachments() {
        let _ = (a.name.len(), a.mime.len(), a.data.len());
    }
    for c in reader.chapters() {
        let _ = (c.start_ns, c.title.as_ref().map(String::len));
    }
    let _ = reader.disc_info();
    check_tracks(&tracks);

    read_packets(reader.as_mut(), PACKETS_PER_PASS);

    let video = tracks.iter().find(|t| t.kind == TrackKind::Video).map(|t| t.number);
    let duration = duration.max(0);
    for ns in [0, duration / 2, duration / 3 * 2, duration, duration.saturating_add(1_000_000_000)] {
        reader.seek(ns, video);
        read_packets(reader.as_mut(), 40);
        reader.seek(ns, None);
        read_packets(reader.as_mut(), 10);
    }

    if caps & types::CAP_KEYFRAME_INDEX != 0 {
        for t in &tracks {
            let _ = reader.keyframe_times_ns(t.number);
        }
    }
    if caps & types::CAP_TRACK_FILTER != 0
        && let Some(first) = tracks.first()
    {
        reader.set_track_filter(Some(HashSet::from([first.number])));
        reader.seek(0, None);
        read_packets(reader.as_mut(), 100);
        reader.set_track_filter(None);
        read_packets(reader.as_mut(), 20);
    }
    if caps & types::CAP_MATROSKA_CUES != 0 {
        for t in &tracks {
            let _ = reader.cue_clusters(t.number, 0, duration);
            if let Some(offsets) = reader.cue_cluster_offsets(t.number) {
                for &offset in offsets.iter().take(4) {
                    let _ = reader.packets_in_cluster(offset);
                }
            }
        }
    }
    if caps & types::CAP_KEYFRAME_SCAN != 0
        && let Some(v) = video
    {
        let _ = reader.scan_keyframes(v, &mut |_, _| true);
    }
    if caps & types::CAP_FORMAT_CHANGE_INDEX != 0
        && let Some(v) = video
    {
        let audio: Vec<i64> =
            tracks.iter().filter(|t| t.kind == TrackKind::Audio).map(|t| t.number).collect();
        let _ = reader.format_changes(v, &audio);
    }
}

fn read_packets(reader: &mut dyn Reader, limit: usize) {
    for _ in 0..limit {
        let Some(packet) = reader.next_packet() else { break };
        if let Some(format) = &packet.format {
            check_tracks(std::slice::from_ref(format));
        }
    }
}

fn check_tracks(tracks: &[Track]) {
    for t in tracks {
        assert!(t.sample_rate.is_finite() && t.sample_rate >= 0.0, "track sample rate {}", t.sample_rate);
    }
}

// ---------------------------------------------------------------------------------------------
// Decoders

/// How a target forces its codec into the codec configuration, so mutations stay on that codec.
#[derive(Clone, Copy, Debug)]
pub enum Fix {
    None,
    /// `V_MS/VFW/FOURCC`: a BITMAPINFOHEADER whose biCompression is this value.
    Vfw(u32),
    /// `A_MS/ACM`: a WAVEFORMATEX whose wFormatTag is this value.
    WaveTag(u16),
}

#[derive(Clone, Copy, Debug)]
pub struct Variant {
    pub codec_id: &'static str,
    pub fix: Fix,
}

const fn v(codec_id: &'static str) -> Variant {
    Variant { codec_id, fix: Fix::None }
}

const fn vfw(tag: &[u8; 4]) -> Variant {
    Variant { codec_id: "V_MS/VFW/FOURCC", fix: Fix::Vfw(u32::from_le_bytes(*tag)) }
}

const fn acm(tag: u16) -> Variant {
    Variant { codec_id: "A_MS/ACM", fix: Fix::WaveTag(tag) }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Audio,
    Video,
}

/// One decoder fuzz target: its name (the binary in `fuzz_targets/`) and the configurations it
/// covers.
pub struct DecoderTarget {
    pub name: &'static str,
    pub kind: Kind,
    pub variants: &'static [Variant],
}

const A: Kind = Kind::Audio;
const V: Kind = Kind::Video;

pub const DECODER_TARGETS: &[DecoderTarget] = &[
    DecoderTarget {
        name: "audio_pcm",
        kind: A,
        variants: &[
            v("A_PCM/INT/LIT"),
            v("A_PCM/INT/BIG"),
            v("A_PCM/FLOAT/IEEE"),
            v("A_PCM/FLOAT/IEEE/BE"),
            v("A_PCM/ALAW"),
            v("A_PCM/MULAW"),
        ],
    },
    DecoderTarget { name: "audio_mpeg12", kind: A, variants: &[v("A_MPEG/L1"), v("A_MPEG/L2")] },
    DecoderTarget { name: "audio_cook", kind: A, variants: &[v("A_REAL/COOK")] },
    DecoderTarget { name: "audio_atrac3", kind: A, variants: &[v("A_REAL/ATRC"), acm(0x270)] },
    DecoderTarget { name: "audio_ra144", kind: A, variants: &[v("A_REAL/14_4")] },
    DecoderTarget { name: "audio_ra288", kind: A, variants: &[v("A_REAL/28_8")] },
    DecoderTarget { name: "audio_sipro", kind: A, variants: &[v("A_REAL/SIPR")] },
    DecoderTarget { name: "audio_vorbis", kind: A, variants: &[v("A_VORBIS")] },
    DecoderTarget { name: "audio_wma", kind: A, variants: &[acm(0x160), acm(0x161)] },
    DecoderTarget { name: "audio_wmapro", kind: A, variants: &[acm(0x162)] },
    DecoderTarget { name: "audio_wmalossless", kind: A, variants: &[acm(0x163)] },
    DecoderTarget { name: "audio_wmavoice", kind: A, variants: &[acm(0x0a)] },
    DecoderTarget { name: "audio_opus", kind: A, variants: &[v("A_OPUS")] },
    DecoderTarget { name: "audio_truehd", kind: A, variants: &[v("A_TRUEHD"), v("A_MLP")] },
    DecoderTarget { name: "audio_dts", kind: A, variants: &[v("A_DTS")] },
    DecoderTarget { name: "audio_dts_uhd", kind: A, variants: &[v("A_DTS/UHD")] },
    DecoderTarget {
        name: "audio_amr",
        kind: A,
        variants: &[v("A_AMR/NB"), v("A_AMR/WB"), v("A_QUICKTIME/samr"), v("A_QUICKTIME/sawb")],
    },
    DecoderTarget { name: "audio_ape", kind: A, variants: &[v("A_APE")] },
    DecoderTarget { name: "audio_tta", kind: A, variants: &[v("A_TTA1")] },
    DecoderTarget { name: "audio_wavpack", kind: A, variants: &[v("A_WAVPACK4")] },
    DecoderTarget { name: "audio_musepack", kind: A, variants: &[v("A_MPC"), v("A_MPC8")] },
    DecoderTarget {
        name: "audio_dsd",
        kind: A,
        variants: &[v("A_DSD/LSBF"), v("A_DSD/MSBF"), v("A_DSD/MSBF/INTERLEAVED"), v("A_DST")],
    },
    DecoderTarget { name: "audio_bink", kind: A, variants: &[v("A_BINK")] },
    DecoderTarget { name: "audio_smacker", kind: A, variants: &[v("A_SMACKER")] },
    DecoderTarget { name: "video_mpeg2", kind: V, variants: &[v("V_MPEG2"), v("V_MPEG1")] },
    DecoderTarget { name: "video_theora", kind: V, variants: &[v("V_THEORA")] },
    DecoderTarget { name: "video_vp31", kind: V, variants: &[v("V_QUICKTIME/VP31"), vfw(b"VP31")] },
    DecoderTarget { name: "video_vp8", kind: V, variants: &[v("V_VP8")] },
    DecoderTarget { name: "video_vp9", kind: V, variants: &[v("V_VP9")] },
    DecoderTarget {
        name: "video_mpeg4",
        kind: V,
        variants: &[
            v("V_MPEG4/ISO/ASP"),
            v("V_MPEG4/ISO/SP"),
            v("V_MPEG4/ISO/AP"),
            vfw(b"XVID"),
            vfw(b"DIVX"),
            vfw(b"DX50"),
        ],
    },
    DecoderTarget { name: "video_h263", kind: V, variants: &[v("V_H263"), vfw(b"H263"), vfw(b"I263")] },
    DecoderTarget { name: "video_flv1", kind: V, variants: &[v("V_FLV1")] },
    DecoderTarget { name: "video_msmpeg4", kind: V, variants: &[vfw(b"MPG4"), vfw(b"MP42"), vfw(b"MP43")] },
    DecoderTarget { name: "video_wmv", kind: V, variants: &[vfw(b"WMV1"), vfw(b"WMV2")] },
    DecoderTarget {
        name: "video_vc1",
        kind: V,
        variants: &[v("V_VC1"), vfw(b"WMV3"), vfw(b"WVC1"), vfw(b"WMVA"), vfw(b"WMVP")],
    },
    DecoderTarget { name: "video_mjpeg", kind: V, variants: &[v("V_MJPEG")] },
    DecoderTarget {
        name: "video_rv12",
        kind: V,
        variants: &[v("V_REAL/RV10"), v("V_REAL/RV20"), v("V_REAL/RVTR")],
    },
    DecoderTarget { name: "video_rv34", kind: V, variants: &[v("V_REAL/RV30"), v("V_REAL/RV40")] },
    DecoderTarget {
        name: "video_cineform",
        kind: V,
        variants: &[v("V_CINEFORM"), v("V_CFHD"), v("V_QUICKTIME/CFHD"), vfw(b"CFHD")],
    },
    DecoderTarget { name: "video_cinepak", kind: V, variants: &[vfw(b"cvid"), v("V_QUICKTIME/cvid")] },
    DecoderTarget { name: "video_indeo3", kind: V, variants: &[vfw(b"IV31"), vfw(b"IV32"), v("V_QUICKTIME/IV32")] },
    DecoderTarget { name: "video_indeo4", kind: V, variants: &[vfw(b"IV41")] },
    DecoderTarget { name: "video_indeo5", kind: V, variants: &[vfw(b"IV50")] },
    DecoderTarget { name: "video_msvideo1", kind: V, variants: &[vfw(b"MSVC"), vfw(b"CRAM"), vfw(b"WHAM")] },
    DecoderTarget {
        name: "video_msrle",
        kind: V,
        variants: &[
            Variant { codec_id: "V_MS/VFW/FOURCC", fix: Fix::Vfw(1) },
            Variant { codec_id: "V_MS/VFW/FOURCC", fix: Fix::Vfw(2) },
            vfw(b"MRLE"),
        ],
    },
    DecoderTarget { name: "video_qtrle", kind: V, variants: &[v("V_QUICKTIME/rle ")] },
    DecoderTarget { name: "video_smc", kind: V, variants: &[v("V_QUICKTIME/smc ")] },
    DecoderTarget { name: "video_rpza", kind: V, variants: &[v("V_QUICKTIME/rpza")] },
    DecoderTarget { name: "video_svq1", kind: V, variants: &[v("V_QUICKTIME/SVQ1"), vfw(b"SVQ1")] },
    DecoderTarget { name: "video_svq3", kind: V, variants: &[v("V_QUICKTIME/SVQ3")] },
    DecoderTarget {
        name: "video_dv",
        kind: V,
        variants: &[v("V_DV"), vfw(b"dvsd"), vfw(b"dv50"), vfw(b"dvh1"), v("V_QUICKTIME/dvc "), v("V_QUICKTIME/dvhq")],
    },
    DecoderTarget { name: "video_dnxhd", kind: V, variants: &[v("V_QUICKTIME/AVdn"), v("V_QUICKTIME/AVdh")] },
    DecoderTarget { name: "video_ffv1", kind: V, variants: &[v("V_FFV1"), vfw(b"FFV1")] },
    DecoderTarget { name: "video_huffyuv", kind: V, variants: &[vfw(b"HFYU"), vfw(b"FFVH")] },
    DecoderTarget {
        name: "video_utvideo",
        kind: V,
        variants: &[
            vfw(b"ULRG"),
            vfw(b"ULRA"),
            vfw(b"ULY0"),
            vfw(b"ULY2"),
            vfw(b"ULY4"),
            vfw(b"ULH0"),
            vfw(b"ULH2"),
            vfw(b"ULH4"),
            vfw(b"UQY2"),
            vfw(b"UQRG"),
            vfw(b"UMY2"),
            vfw(b"UMRG"),
        ],
    },
    DecoderTarget {
        name: "video_magicyuv",
        kind: V,
        variants: &[vfw(b"MAGY"), vfw(b"M8RG"), vfw(b"M8Y0"), vfw(b"M8Y4"), vfw(b"M2RG")],
    },
    DecoderTarget { name: "video_bink", kind: V, variants: &[v("V_BINK")] },
    DecoderTarget { name: "video_smacker", kind: V, variants: &[v("V_SMACKER")] },
];

pub fn decoder_target(name: &str) -> &'static DecoderTarget {
    DECODER_TARGETS.iter().find(|t| t.name == name).expect("decoder target listed")
}

/// Field-order codes a track can carry (Matroska FieldOrder).
const FIELD_ORDERS: [i64; 4] = [2, 1, 6, 0];

/// Little-endian reads over the fuzz input; past the end every read is zero.
struct Bytes<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Bytes<'a> {
    fn u8(&mut self) -> u8 {
        let b = self.data.get(self.pos).copied().unwrap_or(0);
        self.pos += 1;
        b
    }
    fn u16(&mut self) -> u16 {
        u16::from_le_bytes([self.u8(), self.u8()])
    }
    fn u32(&mut self) -> u32 {
        u32::from_le_bytes([self.u8(), self.u8(), self.u8(), self.u8()])
    }
    fn take(&mut self, n: usize) -> &'a [u8] {
        let start = self.pos.min(self.data.len());
        let end = start.saturating_add(n).min(self.data.len());
        self.pos = self.pos.saturating_add(n);
        &self.data[start..end]
    }
    fn len_field(&mut self) -> usize {
        match self.u16() {
            0xffff => self.u32() as usize,
            n => n as usize,
        }
    }
    fn done(&self) -> bool {
        self.pos >= self.data.len()
    }
}

const FLAG_PRIVATE: u8 = 1;
const FLAG_FOURCC: u8 = 2;
const FLAG_DISPLAY: u8 = 4;
const FLAG_DURATION: u8 = 8;
const FLAG_FULL_RANGE: u8 = 16;

/// Operations after the header: the low nibble picks one.
pub const OP_PACKET: u8 = 0x00; // 0..=11: one packet (u16 length, 0xffff then u32 for long ones)
const OP_LAST_PACKET: u8 = 11;
const OP_FLUSH: u8 = 12; // audio drain / video flush
const OP_RESET: u8 = 13;
const OP_TIMING: u8 = 14; // audio: output_pts_ns; video: empty packet
/// Video packets: keyframe flag and decode-time flag in the high nibble.
pub const OP_KEYFRAME: u8 = 0x10;
pub const OP_DTS: u8 = 0x20;

/// Most operations one input runs; long seeds stay quick per execution.
const MAX_OPS: usize = 4096;

/// The decoded form of a structured decoder input header.
pub struct DecoderInput {
    pub variant: u8,
    pub track: Track,
}

/// Writes the header of a structured decoder input for `track` as configuration `variant`.
pub fn encode_header(out: &mut Vec<u8>, variant: u8, track: &Track) {
    out.push(variant);
    out.extend_from_slice(&(track.sample_rate.max(0.0).min(u32::MAX as f64) as u32).to_le_bytes());
    out.push(track.channels.clamp(0, 255) as u8);
    out.push(track.bit_depth.unwrap_or(0).clamp(0, 255) as u8);
    out.extend_from_slice(&(track.width.clamp(0, 0xffff) as u16).to_le_bytes());
    out.extend_from_slice(&(track.height.clamp(0, 0xffff) as u16).to_le_bytes());
    let field = FIELD_ORDERS.iter().position(|&f| f == track.field_order).unwrap_or(0) as u8;
    let display = track.display_width.zip(track.display_height);
    let mut flags = field << 5;
    if track.codec_private.is_some() {
        flags |= FLAG_PRIVATE;
    }
    if track.four_cc.as_ref().is_some_and(|f| f.len() == 4) {
        flags |= FLAG_FOURCC;
    }
    if display.is_some() {
        flags |= FLAG_DISPLAY;
    }
    if track.default_duration_ns.is_some() {
        flags |= FLAG_DURATION;
    }
    if track.colour.full_range {
        flags |= FLAG_FULL_RANGE;
    }
    out.push(flags);
    if flags & FLAG_FOURCC != 0 {
        out.extend_from_slice(track.four_cc.as_ref().unwrap().as_bytes());
    }
    if let Some((w, h)) = display {
        out.extend_from_slice(&(w.clamp(0, 0xffff) as u16).to_le_bytes());
        out.extend_from_slice(&(h.clamp(0, 0xffff) as u16).to_le_bytes());
    }
    if let Some(d) = track.default_duration_ns {
        out.extend_from_slice(&(d.clamp(0, u32::MAX as i64) as u32).to_le_bytes());
    }
    if let Some(p) = &track.codec_private {
        encode_len(out, p.len());
        out.extend_from_slice(p);
    }
}

/// Appends one packet operation.
pub fn encode_packet(out: &mut Vec<u8>, op: u8, data: &[u8]) {
    out.push(op);
    encode_len(out, data.len());
    out.extend_from_slice(data);
}

fn encode_len(out: &mut Vec<u8>, n: usize) {
    if n < 0xffff {
        out.extend_from_slice(&(n as u16).to_le_bytes());
    } else {
        out.extend_from_slice(&0xffffu16.to_le_bytes());
        out.extend_from_slice(&(n as u32).to_le_bytes());
    }
}

fn decode_header(b: &mut Bytes, target: &DecoderTarget) -> DecoderInput {
    let variant = b.u8();
    let config = target.variants[variant as usize % target.variants.len()];
    let sample_rate = b.u32() as f64;
    let channels = b.u8() as i64;
    let bit_depth = b.u8();
    let width = b.u16() as i64;
    let height = b.u16() as i64;
    let flags = b.u8();
    let four_cc = (flags & FLAG_FOURCC != 0).then(|| String::from_utf8_lossy(b.take(4)).into_owned());
    let display = (flags & FLAG_DISPLAY != 0).then(|| (b.u16() as i64, b.u16() as i64));
    let duration = (flags & FLAG_DURATION != 0).then(|| b.u32() as i64);
    let codec_private = (flags & FLAG_PRIVATE != 0).then(|| {
        let n = b.len_field();
        b.take(n).to_vec()
    });
    let mut track = Track {
        number: 1,
        kind: if target.kind == Kind::Audio { TrackKind::Audio } else { TrackKind::Video },
        codec_id: config.codec_id.to_string(),
        codec_private,
        four_cc,
        sample_rate,
        channels,
        bit_depth: (bit_depth != 0).then_some(bit_depth as i64),
        width,
        height,
        display_width: display.map(|d| d.0),
        display_height: display.map(|d| d.1),
        default_duration_ns: duration,
        field_order: FIELD_ORDERS[(flags >> 5) as usize & 3],
        ..Track::default()
    };
    track.colour.full_range = flags & FLAG_FULL_RANGE != 0;
    apply_fix(&mut track, config.fix);
    DecoderInput { variant, track }
}

/// Makes the codec configuration name the target's codec, keeping the rest of it.
fn apply_fix(track: &mut Track, fix: Fix) {
    let private = track.codec_private.get_or_insert_with(Vec::new);
    match fix {
        Fix::None => {
            if private.is_empty() {
                track.codec_private = None;
            }
        }
        Fix::Vfw(compression) => {
            if private.len() < 40 {
                let mut header = vec![0u8; 40];
                header[0..4].copy_from_slice(&40u32.to_le_bytes());
                header[4..8].copy_from_slice(&(track.width as u32).to_le_bytes());
                header[8..12].copy_from_slice(&(track.height as u32).to_le_bytes());
                header[12..14].copy_from_slice(&1u16.to_le_bytes());
                header[14..16].copy_from_slice(&24u16.to_le_bytes());
                header.extend_from_slice(private);
                *private = header;
            }
            let current = u32::from_le_bytes(private[16..20].try_into().unwrap());
            let same_tag = current.to_le_bytes().eq_ignore_ascii_case(&compression.to_le_bytes());
            if !same_tag {
                private[16..20].copy_from_slice(&compression.to_le_bytes());
            }
        }
        Fix::WaveTag(tag) => {
            if private.len() < 18 {
                private.resize(18, 0);
            }
            private[0..2].copy_from_slice(&tag.to_le_bytes());
        }
    }
}

/// Which configuration of `target` a real track is, if any (the seed tool's mapping).
pub fn variant_of(target: &DecoderTarget, track: &Track) -> Option<u8> {
    let private = track.codec_private.as_deref().unwrap_or(&[]);
    target
        .variants
        .iter()
        .position(|v| {
            v.codec_id == track.codec_id
                && match v.fix {
                    Fix::None => true,
                    Fix::Vfw(c) => private.len() >= 40 && private[16..20].eq_ignore_ascii_case(&c.to_le_bytes()),
                    Fix::WaveTag(tag) => private.len() >= 18 && private[0..2] == tag.to_le_bytes(),
                }
        })
        .map(|i| i as u8)
}

/// Runs one structured decoder input for `target`.
pub fn fuzz_decoder(name: &str, data: &[u8]) {
    let target = decoder_target(name);
    let mut b = Bytes { data, pos: 0 };
    let input = decode_header(&mut b, target);
    match target.kind {
        Kind::Audio => run_audio(&input.track, &mut b),
        Kind::Video => run_video(&input.track, &mut b),
    }
}

fn run_audio(track: &Track, b: &mut Bytes) {
    let Some(mut dec) = audio::open(track) else { return };
    let _ = (dec.sample_rate(), dec.speakers().len(), dec.frames_per_packet(), dec.pre_roll_ns());
    let mut pts = 0i64;
    for _ in 0..MAX_OPS {
        if b.done() {
            break;
        }
        let op = b.u8();
        match op & 0x0f {
            0..=OP_LAST_PACKET => {
                let n = b.len_field();
                let packet = b.take(n);
                let samples = dec.decode(packet).map(<[f32]>::len);
                check_audio(dec.as_ref(), samples);
            }
            OP_FLUSH => {
                let samples = dec.drain().map(<[f32]>::len);
                check_audio(dec.as_ref(), samples);
            }
            OP_RESET => dec.reset(),
            _ => {
                pts = pts.wrapping_add(i64::from(b.u16()) * 1_000_000);
                let frames = dec.frames_per_packet();
                let _ = dec.output_pts_ns(pts, frames);
            }
        }
    }
    let samples = dec.drain().map(<[f32]>::len);
    check_audio(dec.as_ref(), samples);
}

/// Decoded audio is interleaved: whole frames of `channels` samples, one speaker per channel.
fn check_audio(dec: &dyn audio::AudioDecoder, samples: Option<usize>) {
    let Some(samples) = samples.filter(|&n| n > 0) else { return };
    let (channels, speakers) = (dec.channels(), dec.speakers().len());
    assert!(channels > 0, "audio with no channels");
    assert_eq!(samples % channels, 0, "audio output is not whole frames of {channels} channels");
    assert_eq!(speakers, channels, "speaker layout does not match the channel count");
}

fn run_video(track: &Track, b: &mut Bytes) {
    let Some(mut dec) = video::open(track) else { return };
    let _ = (dec.width(), dec.height());
    let mut pts = 0i64;
    for _ in 0..MAX_OPS {
        if b.done() {
            break;
        }
        let op = b.u8();
        let pictures = match op & 0x0f {
            0..=OP_LAST_PACKET | OP_TIMING => {
                let packet = if op & 0x0f == OP_TIMING {
                    &[][..]
                } else {
                    let n = b.len_field();
                    b.take(n)
                };
                pts += 40_000_000;
                let dts = (op & OP_DTS != 0).then_some(pts - 80_000_000);
                dec.decode(packet, pts, dts, op & OP_KEYFRAME != 0)
            }
            OP_FLUSH => dec.flush(),
            _ => {
                dec.reset();
                Vec::new()
            }
        };
        pictures.iter().for_each(check_picture);
    }
    dec.flush().iter().for_each(check_picture);
}

/// The platform layers read `height` rows of `width` samples at `stride` from each plane (chroma
/// subsampled by the shifts): every picture must hold that many samples.
fn check_picture(p: &video::VideoPicture) {
    assert!(p.width > 0 && p.height > 0, "empty picture {}x{}", p.width, p.height);
    assert!(p.chroma_shift_x <= 2 && p.chroma_shift_y <= 2, "chroma shift out of range");
    let (y, cb, cr, ys, cs) = match &p.planes {
        video::PicturePlanes::U8 { y, cb, cr, y_stride, c_stride } => (y.len(), cb.len(), cr.len(), *y_stride, *c_stride),
        video::PicturePlanes::U16 { y, cb, cr, y_stride, c_stride } => (y.len(), cb.len(), cr.len(), *y_stride, *c_stride),
    };
    let needed = |stride: usize, w: usize, h: usize| stride * (h - 1) + w;
    assert!(ys >= p.width && y >= needed(ys, p.width, p.height), "luma plane too small");
    let cw = (p.width + (1 << p.chroma_shift_x) - 1) >> p.chroma_shift_x;
    let ch = (p.height + (1 << p.chroma_shift_y) - 1) >> p.chroma_shift_y;
    for plane in [cb, cr] {
        if plane != 0 {
            assert!(cs >= cw && plane >= needed(cs, cw, ch), "chroma plane too small");
        }
    }
}
