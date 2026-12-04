//! The readers' common vocabulary: tracks, packets, attachments and chapters, and the reader
//! interface every container implements.
//!
//! Codecs are named by their Matroska codec id ("V_MPEG4/ISO/AVC" with an avcC record, "A_AAC"
//! with an AudioSpecificConfig, …): a reader converts its own codec tags and configuration into
//! that form, so the formats table has one entry per codec whatever the container.

/// What a track carries (the values are the platform layers').
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
#[repr(i32)]
pub enum TrackKind {
    #[default]
    Other = 0,
    Video = 1,
    Audio = 2,
    Subtitle = 17,
}

/// A video track's colour (ISO/IEC 23091-2 code points, SMPTE ST 2086 / CTA-861.3).
#[derive(Clone, Debug, PartialEq, Default)]
pub struct Colour {
    pub matrix: Option<i64>,
    pub transfer: Option<i64>,
    pub primaries: Option<i64>,
    pub full_range: bool,
    pub max_cll: Option<i64>,
    pub max_fall: Option<i64>,
    /// Primaries R, G, B and the white point as CIE xy, then max and min luminance (cd/m²).
    pub mastering: Option<Vec<f64>>,
}

/// One track of a file.
#[derive(Clone, Debug, PartialEq)]
pub struct Track {
    /// The reader's id for the track (Matroska track number, MPEG-TS PID, AVI / ASF stream
    /// number…); packets carry it.
    pub number: i64,
    pub kind: TrackKind,
    /// The codec as a Matroska codec id.
    pub codec_id: String,
    /// The codec configuration in the form Matroska stores it (avcC, hvcC, AudioSpecificConfig…).
    pub codec_private: Option<Vec<u8>>,
    /// The container's FourCC for the codec (AVI / VFW tracks), upper-cased.
    pub four_cc: Option<String>,
    pub language: Option<String>,
    pub name: Option<String>,
    pub is_default: bool,
    pub is_forced: bool,
    pub is_enabled: bool,
    pub default_duration_ns: Option<i64>,
    pub width: i64,
    pub height: i64,
    pub display_width: Option<i64>,
    pub display_height: Option<i64>,
    /// FlagInterlaced (0 undetermined, 1 interlaced, 2 progressive) and FieldOrder (0
    /// progressive, 1 top first, 2 undetermined, 6 bottom first, 9 / 14 swapped in storage).
    pub interlaced: i64,
    pub field_order: i64,
    pub sample_rate: f64,
    pub output_sample_rate: Option<f64>,
    pub channels: i64,
    pub bit_depth: Option<i64>,
    /// Bytes the muxer stripped from the start of every frame (header-stripping compression).
    pub stripped_header: Option<Vec<u8>>,
    /// A content encoding the reader can't undo (encryption): the track can't be used.
    pub unsupported_encoding: bool,
    /// Opus/AAC priming to drop at the start (CodecDelay).
    pub codec_delay_ns: i64,
    pub colour: Colour,
    /// A Dolby Vision configuration record (`dvcC` / `dvvC`) and its box type.
    pub dolby_vision: Option<(String, Vec<u8>)>,
}

impl Default for Track {
    fn default() -> Track {
        Track {
            number: 0,
            kind: TrackKind::Other,
            codec_id: String::new(),
            codec_private: None,
            four_cc: None,
            language: None,
            name: None,
            is_default: true,
            is_forced: false,
            is_enabled: true,
            default_duration_ns: None,
            width: 0,
            height: 0,
            display_width: None,
            display_height: None,
            interlaced: 0,
            field_order: 2,
            sample_rate: 0.0,
            output_sample_rate: None,
            channels: 0,
            bit_depth: None,
            stripped_header: None,
            unsupported_encoding: false,
            codec_delay_ns: 0,
            colour: Colour::default(),
            dolby_vision: None,
        }
    }
}

/// One compressed frame.
#[derive(Clone, Debug, PartialEq, Default)]
pub struct Packet {
    pub track: i64,
    pub pts_ns: i64,
    pub duration_ns: Option<i64>,
    pub keyframe: bool,
    pub data: Vec<u8>,
    /// The decode time, for containers that store one (MPEG-TS, FLV).
    pub dts_ns: Option<i64>,
    /// Encoder padding at the end of the decoded audio, to cut.
    pub discard_padding_ns: i64,
    /// Decoded only so later frames decode; not presented.
    pub decode_only: bool,
    /// Decoded audio before this time is cut (a chained Ogg link's pre-skip).
    pub trim_before_ns: Option<i64>,
    /// The audio's exact length when the container states one for this packet, and its precision.
    pub stated_duration: Option<(i64, i64)>,
    /// The track's configuration from this packet on, when it changed mid-stream.
    pub format: Option<Box<Track>>,
}

/// One attached file (fonts for SSA/ASS subtitles).
#[derive(Clone, Debug, PartialEq)]
pub struct Attachment {
    pub name: String,
    pub mime: String,
    pub data: Vec<u8>,
}

/// One chapter on the reader's timeline.
#[derive(Clone, Debug, PartialEq)]
pub struct Chapter {
    pub start_ns: i64,
    pub title: Option<String>,
}

/// The containers the engine reads (the values are the platform layers').
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum Container {
    Matroska = 0,
    MpegTs = 1,
    MpegPs = 2,
    Avi = 3,
    Flv = 4,
    Ogg = 5,
    Asf = 6,
    Mp4 = 7,
    Mxf = 8,
    Wtv = 9,
    Elementary = 10,
    AudioFile = 11,
    RealMedia = 12,
}

impl Container {
    pub fn from_raw(v: i32) -> Option<Container> {
        use Container::*;
        [Matroska, MpegTs, MpegPs, Avi, Flv, Ogg, Asf, Mp4, Mxf, Wtv, Elementary, AudioFile, RealMedia]
            .into_iter()
            .find(|c| *c as i32 == v)
    }
}

use std::collections::HashSet;

/// A container reader: tracks, length and compressed packets in storage order. One reader
/// belongs to one thread at a time.
pub trait Reader: Send {
    fn container(&self) -> Container;
    fn tracks(&self) -> &[Track];
    /// The length in nanoseconds (0 when unknown).
    fn duration_ns(&self) -> i64;
    /// Fonts for SSA/ASS subtitles.
    fn attachments(&self) -> &[Attachment] {
        &[]
    }
    /// Moves to the last keyframe at or before `ns` (of `video_track` when given), or the start.
    fn seek(&mut self, ns: i64, video_track: Option<i64>);
    /// The next packet in storage order, or None at the end.
    fn next_packet(&mut self) -> Option<Packet>;

    /// What this reader offers beyond packets (CAP_* bits).
    fn capabilities(&self) -> u32 {
        0
    }

    /// Indexed keyframe presentation times of `track` in ns, ascending (CAP_KEYFRAME_INDEX); empty
    /// when the track has none.
    fn keyframe_times_ns(&mut self, _track: i64) -> Option<Vec<i64>> {
        None
    }

    /// Restricts packet reading to `tracks`, or None to read all (CAP_TRACK_FILTER).
    fn set_track_filter(&mut self, _tracks: Option<HashSet<i64>>) {}

    /// Matroska cue cluster (times, offsets) for `track` in `[from_ns, to_ns]` (CAP_MATROSKA_CUES).
    fn cue_clusters(&mut self, _track: i64, _from_ns: i64, _to_ns: i64) -> Option<(Vec<i64>, Vec<i64>)> {
        None
    }

    /// Matroska cue cluster offsets for `track` in file order (CAP_MATROSKA_CUES).
    fn cue_cluster_offsets(&mut self, _track: i64) -> Option<Vec<i64>> {
        None
    }

    /// Packets of the Matroska cluster at `offset`, leaving the reader's position unchanged
    /// (CAP_MATROSKA_CUES).
    fn packets_in_cluster(&mut self, _offset: i64) -> Option<Vec<Packet>> {
        None
    }

    /// Chapters on the reader's timeline (CAP_CHAPTERS).
    fn chapters(&self) -> &[Chapter] {
        &[]
    }

    /// Disc medium name ("Blu-ray" / "DVD") and size in bytes (CAP_DISC_INFO).
    fn disc_info(&self) -> Option<(&'static str, i64)> {
        None
    }

    /// Fast keyframe scan across the stream (CAP_KEYFRAME_SCAN).
    fn scan_keyframes(&mut self, _video_track: i64, _progress: &mut dyn FnMut(i64, bool) -> bool) -> Option<KeyframeScan> {
        None
    }

    /// Table-derived configuration change points (CAP_FORMAT_CHANGE_INDEX).
    fn format_changes(&mut self, _video_track: i64, _audio_tracks: &[i64]) -> Vec<FormatChange> {
        Vec::new()
    }
}

/// Keyframe presentation times, configuration change points, and end timestamp (ns).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct KeyframeScan {
    pub keys: Vec<i64>,
    pub changes: Vec<i64>,
    pub end_ns: i64,
}

/// Where a file's configuration changes from its container tables, and what it changes to.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct FormatChange {
    pub ns: i64,
    pub video: Option<Track>,
    pub audio: Vec<(i64, Track)>,
}

/// The reader knows its keyframes without reading the file (Reader::keyframe_times_ns).
pub const CAP_KEYFRAME_INDEX: u32 = 1;
/// The reader can skip packets for unselected tracks (Reader::set_track_filter).
pub const CAP_TRACK_FILTER: u32 = 2;
/// The reader exposes Matroska cluster cue queries and cluster packet reads.
pub const CAP_MATROSKA_CUES: u32 = 4;
/// The reader supports fast keyframe scanning (Reader::scan_keyframes).
pub const CAP_KEYFRAME_SCAN: u32 = 8;
/// The reader exposes chapter markers (Reader::chapters).
pub const CAP_CHAPTERS: u32 = 16;
/// The reader exposes disc name and byte size (Reader::disc_info).
pub const CAP_DISC_INFO: u32 = 32;
/// The reader knows configuration change points from its tables (Reader::format_changes).
pub const CAP_FORMAT_CHANGE_INDEX: u32 = 64;
