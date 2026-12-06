// Dovo media engine core: the C interface of the Rust core (packages/dovo_engine/core),
// which every platform layer calls. Kept in step with ffi/src/ by hand; a unit test
// there checks the struct layouts this header declares.
//
// Threads: a reader belongs to one thread at a time. Pointers a call hands out (track fields,
// attachment bytes, the format of a packet) stay valid until the next call on the same reader;
// copy what you keep. A packet's payload is the caller's: release it with dovo_buffer_free.
//
// Faults: every call runs under a fault guard. A reader that meets a fault in its own code (a
// bad index, a broken invariant) ends there: its calls return no more packets, and
// dovo_reader_fault describes it. A decoder that meets one stops until its next reset. Each fault
// is also counted (dovo_core_faults) so test harnesses can fail on it. Nothing is ever logged.
// Handles may be NULL: calls on them return nothing.

#ifndef DOVO_CORE_H
#define DOVO_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// An absent optional integer field.
#define DOVO_NONE INT64_MIN

/// Bytes the core owns (NULL: absent).
typedef struct DovoBytes {
  const uint8_t *ptr;
  size_t len;
} DovoBytes;

/// Bytes handed to the caller: release with dovo_buffer_free.
typedef struct DovoBuffer {
  uint8_t *ptr;
  size_t len;
  size_t cap;
} DovoBuffer;

/// Times (ns) handed to the caller: release with dovo_times_free.
typedef struct DovoTimes {
  int64_t *ptr;
  size_t len;
  size_t cap;
} DovoTimes;

/// A byte source the platform provides (an HTTP link, bytes in memory). The core calls it from
/// the reader's thread, and from a background thread only through a reopened source.
typedef struct DovoSource {
  void *context;
  int64_t size;
  /// Fills `out` with `count` bytes at `offset`: 1, or 0 past the end or on a read error.
  int32_t (*read)(void *context, int64_t offset, uint8_t *out, size_t count);
  /// A second, independent source over the same bytes in `*out`: 1, or 0 when there is none.
  /// May be NULL.
  int32_t (*reopen)(void *context, struct DovoSource *out);
  /// The core is done with `context`. May be NULL.
  void (*release)(void *context);
} DovoSource;

/// One track; strings are UTF-8 (ptr NULL: absent), integers DOVO_NONE when absent, doubles
/// NaN when absent.
typedef struct DovoTrack {
  int64_t number;
  int32_t kind;
  uint8_t is_default;
  uint8_t is_forced;
  uint8_t is_enabled;
  uint8_t unsupported_encoding;
  DovoBytes codec_id;
  DovoBytes codec_private;
  DovoBytes four_cc;
  DovoBytes language;
  DovoBytes name;
  int64_t default_duration_ns;
  int64_t width;
  int64_t height;
  int64_t display_width;
  int64_t display_height;
  int64_t interlaced;
  int64_t field_order;
  double sample_rate;
  double output_sample_rate;
  int64_t channels;
  int64_t bit_depth;
  DovoBytes stripped_header;
  int64_t codec_delay_ns;
  int64_t colour_matrix;
  int64_t colour_transfer;
  int64_t colour_primaries;
  int64_t max_cll;
  int64_t max_fall;
  uint8_t full_range;
  /// The mastering display (10 values) or NULL.
  const double *mastering;
  size_t mastering_len;
  DovoBytes dolby_vision_type;
  DovoBytes dolby_vision_record;
} DovoTrack;

/// One packet. `format` is the track's new configuration from this packet on, or NULL.
typedef struct DovoPacket {
  int64_t track;
  int64_t pts_ns;
  int64_t duration_ns;
  int64_t dts_ns;
  int64_t discard_padding_ns;
  int64_t trim_before_ns;
  int64_t stated_ns;
  int64_t stated_precision_ns;
  uint8_t keyframe;
  uint8_t decode_only;
  DovoBuffer data;
  const DovoTrack *format;
} DovoPacket;

/// Packets handed to the caller: release each packet's `data` with `dovo_buffer_free`, then
/// release the list with `dovo_packets_free`.
typedef struct DovoPacketList {
  DovoPacket *ptr;
  size_t len;
  size_t cap;
} DovoPacketList;

typedef struct DovoReader DovoReader;

/// Containers, in the platform layers' order.
enum {
  DOVO_CONTAINER_MATROSKA = 0,
  DOVO_CONTAINER_MPEG_TS = 1,
  DOVO_CONTAINER_MPEG_PS = 2,
  DOVO_CONTAINER_AVI = 3,
  DOVO_CONTAINER_FLV = 4,
  DOVO_CONTAINER_OGG = 5,
  DOVO_CONTAINER_ASF = 6,
  DOVO_CONTAINER_MP4 = 7,
  DOVO_CONTAINER_MXF = 8,
  DOVO_CONTAINER_WTV = 9,
  DOVO_CONTAINER_ELEMENTARY = 10,
  DOVO_CONTAINER_AUDIO_FILE = 11,
  DOVO_CONTAINER_REAL_MEDIA = 12,
};

/// The core's version (the crate's), as "major.minor.patch".
const char *dovo_core_version(void);

/// Faults met since the process started, on any thread (see "Faults" above). Count only: to
/// judge one reader, ask dovo_reader_fault.
uint64_t dovo_core_faults(void);

/// The description of the last fault, NUL-terminated, into `out` (at most `cap` bytes); its
/// length, 0 when there was none.
size_t dovo_core_last_fault(char *out, size_t cap);

/// The reader of `container` over `source` (the core takes it, releasing it even on failure);
/// `extension` (lower case, without the dot; may be NULL) breaks ties. NULL when the bytes are
/// not that container.
DovoReader *dovo_reader_open(DovoSource source, int32_t container, const char *extension);

/// The same over a local file the core opens itself (`path` is UTF-8).
DovoReader *dovo_reader_open_file(const char *path, int32_t container, const char *extension);

void dovo_reader_free(DovoReader *reader);

/// The description of the fault that ended `reader`, NUL-terminated, into `out` (at most `cap`
/// bytes); its length, 0 while the reader is whole.
size_t dovo_reader_fault(const DovoReader *reader, char *out, size_t cap);

/// The reader's DOVO_CONTAINER_*, or -1 for NULL.
int32_t dovo_reader_container(const DovoReader *reader);

/// The length in nanoseconds (0 when unknown).
int64_t dovo_reader_duration_ns(const DovoReader *reader);

/// Changes whenever the track list changes (a reader may learn tracks as it reads).
uint64_t dovo_reader_tracks_version(const DovoReader *reader);

size_t dovo_reader_track_count(const DovoReader *reader);

/// Track `index` into `*out`: 1, or 0 when out of range.
int32_t dovo_reader_track(const DovoReader *reader, size_t index, DovoTrack *out);

size_t dovo_reader_attachment_count(const DovoReader *reader);

/// Attachment `index`: 1, or 0 when out of range.
int32_t dovo_reader_attachment(const DovoReader *reader, size_t index, DovoBytes *name, DovoBytes *mime,
                               DovoBytes *data);

/// Moves to the last keyframe at or before `ns` (of `video_track` when not DOVO_NONE).
void dovo_reader_seek(DovoReader *reader, int64_t ns, int64_t video_track);

/// The next packet in storage order into `*out`: 1, or 0 at the end.
int32_t dovo_reader_next_packet(DovoReader *reader, DovoPacket *out);

/// What a reader offers beyond packets.
enum {
  /// dovo_reader_keyframe_times answers from an index, without reading the file.
  DOVO_CAP_KEYFRAME_INDEX = 1,
  /// dovo_reader_set_track_filter skips packets of unselected tracks.
  DOVO_CAP_TRACK_FILTER = 2,
  /// Matroska cluster cue queries and cluster packet reads.
  DOVO_CAP_MATROSKA_CUES = 4,
  /// dovo_reader_scan_keyframes runs a fast keyframe pass.
  DOVO_CAP_KEYFRAME_SCAN = 8,
  /// dovo_reader_chapter_count / dovo_reader_chapter expose chapter markers.
  DOVO_CAP_CHAPTERS = 16,
  /// dovo_reader_disc_info exposes disc medium name and byte size.
  DOVO_CAP_DISC_INFO = 32,
  /// dovo_reader_format_changes exposes configuration change points from container tables.
  DOVO_CAP_FORMAT_CHANGE_INDEX = 64,
};

/// Result status from dovo_disc_open_*.
enum {
  DOVO_DISC_OK = 0,
  DOVO_DISC_NOT_DISC = 1,
  DOVO_DISC_ENCRYPTED = 2,
  DOVO_DISC_NO_TITLE = 3,
};

uint32_t dovo_reader_capabilities(const DovoReader *reader);

/// The indexed keyframe presentation times of `track` (ns, ascending; empty when it has none)
/// into `*out`: 1, or 0 when the reader has no index.
int32_t dovo_reader_keyframe_times(DovoReader *reader, int64_t track, DovoTimes *out);

/// Restricts reading to `tracks[0..count]` (NULL clears the filter).
void dovo_reader_set_track_filter(DovoReader *reader, const int64_t *tracks, size_t count);

/// Matroska cue clusters for `track` in `[from_ns, to_ns]`: 1, or 0 when unsupported.
int32_t dovo_reader_cue_clusters(DovoReader *reader, int64_t track, int64_t from_ns, int64_t to_ns,
                                 DovoTimes *out_times, DovoTimes *out_offsets);

/// Matroska cue cluster offsets for `track` in file order: 1, or 0 when unsupported.
int32_t dovo_reader_cue_cluster_offsets(DovoReader *reader, int64_t track, DovoTimes *out_offsets);

/// Packets of the Matroska cluster at `offset`: 1, or 0 when unsupported.
int32_t dovo_reader_packets_in_cluster(DovoReader *reader, int64_t offset, DovoPacketList *out);

size_t dovo_reader_chapter_count(const DovoReader *reader);

/// Chapter `index`: 1, or 0 when out of range.
int32_t dovo_reader_chapter(const DovoReader *reader, size_t index, int64_t *out_start_ns, DovoBytes *out_title);

/// Disc name and byte size: 1, or 0 when not a disc reader.
int32_t dovo_reader_disc_info(const DovoReader *reader, DovoBytes *out_name, int64_t *out_bytes);

typedef uint8_t (*DovoKeyframeProgress)(void *ctx, int64_t pts_ns, uint8_t change);

/// Runs the fast keyframe pass on `video_track`: 1, or 0 when cancelled / unsupported.
int32_t dovo_reader_scan_keyframes(DovoReader *reader, int64_t video_track, DovoKeyframeProgress progress, void *ctx,
                                   DovoTimes *out_keys, DovoTimes *out_changes, int64_t *out_end_ns);

/// Detects MPEG-TS packet size (188/192/204) and first packet offset: 1, or 0 when not TS.
int32_t dovo_ts_packet_layout(const uint8_t *head, size_t len, int64_t *out_size, int64_t *out_start);

/// 1 when `path` is a disc candidate (.iso, .bdmv, .ifo, or directory).
int32_t dovo_disc_is_candidate(const char *path);

/// Opens a Blu-ray or DVD disc at `path`; sets `*out_error` to DOVO_DISC_*.
DovoReader *dovo_disc_open_path(const char *path, int32_t *out_error);

/// Opens a Blu-ray or DVD `.iso` via `source` (taking ownership of `source`); sets `*out_error`.
DovoReader *dovo_disc_open_iso(DovoSource source, const char *key, int32_t *out_error);

/// Lists UDF directory entries (`\n`-separated names) in an `.iso` file: 1, or 0 on failure.
int32_t dovo_udf_entries(const char *iso_path, const char *dir, DovoBuffer *out_names);

/// Blu-ray disc titles/streams/duplicates summary for diagnostics/checks; sets `*out_error`.
int32_t dovo_bluray_summary(const char *path, int32_t *out_error, DovoBuffer *out_lines);

/// Releases a payload the core handed out.
void dovo_buffer_free(DovoBuffer buffer);

/// Releases times the core handed out.
void dovo_times_free(DovoTimes times);

/// Releases a packet list array the core handed out.
void dovo_packets_free(DovoPacketList packets);

/// Format changes from a reader's tables (CAP_FORMAT_CHANGE_INDEX).
typedef struct DovoFormatChanges DovoFormatChanges;

/// Queries table-derived format changes for `video_track` and `audio_tracks[0..audio_count]`:
/// NULL when none, unsupported, or on fault. Release non-NULL handles with dovo_format_changes_free.
DovoFormatChanges *dovo_reader_format_changes(DovoReader *reader, int64_t video_track,
                                              const int64_t *audio_tracks, size_t audio_count);

size_t dovo_format_changes_count(const DovoFormatChanges *changes);
int64_t dovo_format_changes_ns(const DovoFormatChanges *changes, size_t index);
/// Copies the video configuration at `index` into `*out` (1, or 0 when unchanged).
/// Borrowed fields remain valid until `changes` is freed.
int32_t dovo_format_changes_video(const DovoFormatChanges *changes, size_t index, DovoTrack *out);
size_t dovo_format_changes_audio_count(const DovoFormatChanges *changes, size_t index);
/// Copies audio configuration `audio_index` at `index` into `*out` (1, or 0 when out of range).
/// Borrowed fields remain valid until `changes` is freed.
int32_t dovo_format_changes_audio(const DovoFormatChanges *changes, size_t index, size_t audio_index,
                                  int64_t *out_track_number, DovoTrack *out);
void dovo_format_changes_free(DovoFormatChanges *changes);

/// Software audio decoder outputting interleaved float32 PCM (and, for lossless codecs, int32).
typedef struct DovoAudioDecoder DovoAudioDecoder;

/// Opens a Rust software audio decoder for the given codec and stream parameters, or NULL when
/// unsupported. `codec_private` may be NULL (`codec_private_len == 0`); `bit_depth` is `DOVO_NONE`
/// when absent.
DovoAudioDecoder *dovo_audio_decoder_open(const uint8_t *codec_id, size_t codec_id_len,
                                          const uint8_t *codec_private, size_t codec_private_len,
                                          double sample_rate, int64_t channels,
                                          int64_t bit_depth, int64_t codec_delay_ns);

double dovo_audio_decoder_sample_rate(const DovoAudioDecoder *decoder);
int32_t dovo_audio_decoder_channels(const DovoAudioDecoder *decoder);
/// Copies CoreAudio `AudioChannelLabel` speaker values into `out[0..cap]`; returns total count.
int32_t dovo_audio_decoder_speakers(const DovoAudioDecoder *decoder, uint32_t *out, int32_t cap);
size_t dovo_audio_decoder_frames_per_packet(const DovoAudioDecoder *decoder);
int64_t dovo_audio_decoder_pre_roll_ns(const DovoAudioDecoder *decoder);
int64_t dovo_audio_decoder_output_pts_ns(DovoAudioDecoder *decoder, int64_t input_pts_ns,
                                         size_t frames);

/// Decodes one compressed packet, returning interleaved float32 PCM (`*out_frames *
/// *out_channels` floats) valid until the next call on `decoder`, or NULL when nothing is
/// produced. `*out_channels` is the channel count of this buffer: a stream may change its layout
/// mid-stream (re-read the speakers when it differs from the last one).
const float *dovo_audio_decoder_decode(DovoAudioDecoder *decoder, const uint8_t *data, size_t len,
                                       size_t *out_frames, size_t *out_channels);

/// Drains buffered trailing frames at stream end, or NULL when empty.
const float *dovo_audio_decoder_drain(DovoAudioDecoder *decoder, size_t *out_frames,
                                      size_t *out_channels);

/// Bits per sample of the decoder's integer output (lossless codecs that compute integer PCM,
/// so their samples are bit-exact at this interface), or 0 when it has float output only.
int32_t dovo_audio_decoder_integer_bits(const DovoAudioDecoder *decoder);

/// dovo_audio_decoder_decode for decoders with integer output: interleaved int32 samples,
/// left-justified (the sample's top bit at bit 31; the low 32 - integer_bits bits are zero).
/// Decode a stream through one of the two calls, not both.
const int32_t *dovo_audio_decoder_decode_i32(DovoAudioDecoder *decoder, const uint8_t *data, size_t len,
                                             size_t *out_frames, size_t *out_channels);

/// dovo_audio_decoder_drain for dovo_audio_decoder_decode_i32.
const int32_t *dovo_audio_decoder_drain_i32(DovoAudioDecoder *decoder, size_t *out_frames,
                                            size_t *out_channels);

/// The programme loudness the stream's metadata states (LKFS; DTS:X), once decoding has read it,
/// or NaN when it states none.
double dovo_audio_decoder_stated_loudness(const DovoAudioDecoder *decoder);

/// Loudness normalisation to `target_lkfs` (NaN: off) and dynamic range compression with
/// `dynamic_range` (DOVO_DYNAMIC_RANGE_*, negative: off), driven by the stream's loudness and
/// dynamics metadata for codecs that carry it (DTS:X); both off by default (the stream as mastered).
void dovo_audio_decoder_set_loudness(DovoAudioDecoder *decoder, double target_lkfs, int32_t dynamic_range);

enum {
  DOVO_DYNAMIC_RANGE_LOW = 0,
  DOVO_DYNAMIC_RANGE_MEDIUM = 1,
  DOVO_DYNAMIC_RANGE_HIGH = 2,
};

void dovo_audio_decoder_reset(DovoAudioDecoder *decoder);
void dovo_audio_decoder_free(DovoAudioDecoder *decoder);

/// Interlaced field order of a decoded video picture.
enum {
  DOVO_FIELD_PROGRESSIVE = 0,
  DOVO_FIELD_TOP_FIRST = 1,
  DOVO_FIELD_BOTTOM_FIRST = 2,
};

/// Chroma siting of a decoded video picture.
enum {
  DOVO_CHROMA_SITING_LEFT = 0,
  DOVO_CHROMA_SITING_CENTER = 1,
  DOVO_CHROMA_SITING_TOP_LEFT = 2,
};

/// One decoded video picture in top-down planar YCbCr or G/B/R format.
/// Plane pointers are valid until the next decode, flush, reset, or free call on the decoder.
/// When `is_u16` is non-zero, `y`, `cb`, `cr` point to `uint16_t` samples and strides and
/// lengths count `uint16_t` elements; otherwise they point to `uint8_t` bytes and count bytes.
/// `y_len` is the luma plane's length, `c_len` each chroma plane's. Chroma shifts are 0 or 1 (0
/// for G/B/R); the core hands out only pictures whose planes hold `height` rows of `width`
/// samples and `(height + chroma_shift_y) >> chroma_shift_y` rows of `(width + chroma_shift_x)
/// >> chroma_shift_x` samples at their strides.
typedef struct DovoVideoPicture {
  int64_t pts_ns;
  int64_t duration_ns;
  int64_t colour_primaries;
  int64_t colour_transfer;
  int64_t colour_matrix;
  const void *y;
  const void *cb;
  const void *cr;
  size_t y_len;
  size_t c_len;
  size_t y_stride;
  size_t c_stride;
  size_t width;
  size_t height;
  uint32_t sar_h;
  uint32_t sar_v;
  uint8_t bit_depth;
  uint8_t is_u16;
  uint8_t chroma_shift_x;
  uint8_t chroma_shift_y;
  uint8_t is_rgb;
  uint8_t field_order;
  uint8_t repeat_first_field;
  uint8_t full_range;
  uint8_t chroma_siting;
} DovoVideoPicture;

/// Software video decoder outputting top-down planar pictures.
typedef struct DovoVideoDecoder DovoVideoDecoder;

/// Opens a Rust software video decoder for `track`, or NULL when unsupported.
DovoVideoDecoder *dovo_video_decoder_open(const DovoTrack *track);

size_t dovo_video_decoder_width(const DovoVideoDecoder *decoder);
size_t dovo_video_decoder_height(const DovoVideoDecoder *decoder);

/// Decodes one compressed packet (`dts_ns` is `DOVO_NONE` when absent), returning the number of
/// pictures ready to read via `dovo_video_decoder_picture`.
size_t dovo_video_decoder_decode(DovoVideoDecoder *decoder, const uint8_t *data, size_t len,
                                 int64_t pts_ns, int64_t dts_ns, uint8_t keyframe);

/// Flushes buffered pictures at stream end, returning the number of pictures ready to read via
/// `dovo_video_decoder_picture`.
size_t dovo_video_decoder_flush(DovoVideoDecoder *decoder);

/// Copies picture `index` from the last `decode` or `flush` call into `*out`: 1, or 0 when out
/// of range or on failure. Plane pointers remain valid until the next call on `decoder`.
int32_t dovo_video_decoder_picture(const DovoVideoDecoder *decoder, size_t index,
                                   DovoVideoPicture *out);

void dovo_video_decoder_reset(DovoVideoDecoder *decoder);
void dovo_video_decoder_free(DovoVideoDecoder *decoder);


// MARK: - Images
//
// Pictures are opened as sources (a file's bytes, described without decoding), then worked on by
// recipes: one binary description of a whole job (what to start from, the operations, how to
// save), written by the platform layer and read by the core (format: image/src/recipe/mod.rs).
// Work runs in a job: its limits, cancel flag, progress and the last result's code and message.
// The calls that do the work block, so call them off the UI thread; cancel, progress and error
// may be called from another thread meanwhile. Sources may be shared between threads.

#define DOVO_IMG_OK 0
/// The recipe can't be read, or asks for something its inputs don't have.
#define DOVO_IMG_RECIPE 1
/// An input is damaged or isn't a picture.
#define DOVO_IMG_INVALID 2
/// A format or feature this engine (or this device) doesn't have.
#define DOVO_IMG_UNSUPPORTED 3
#define DOVO_IMG_TOO_LARGE 4
#define DOVO_IMG_CANCELLED 5
/// A file couldn't be read or written.
#define DOVO_IMG_IO 6
/// The platform tried and failed (HEIC, subject, text).
#define DOVO_IMG_PLATFORM 7
/// A fault in the core's own code.
#define DOVO_IMG_FAULT 8
/// A NULL handle or an argument out of range.
#define DOVO_IMG_ARGUMENT 9

/// Tightly packed 8-bit samples, `frames` pictures of `width` x `height` stacked top to bottom:
/// release with dovo_img_pixels_free.
typedef struct DovoImgPixels {
  uint8_t *ptr;
  size_t len;
  size_t cap;
  uint32_t width;
  uint32_t height;
  /// 1 gray, 4 RGBA (straight alpha).
  uint32_t channels;
  uint32_t frames;
} DovoImgPixels;

/// Zeroed pixels (1 or 4 channels) for the platform to fill and hand back; empty when too large.
DovoImgPixels dovo_img_pixels_new(uint32_t width, uint32_t height, uint32_t channels);
void dovo_img_pixels_free(DovoImgPixels pixels);
/// Zeroed bytes for the platform to fill and hand back; empty past 1 GB.
DovoBuffer dovo_img_buffer_new(size_t len);

/// What the platform layer does itself; a NULL entry is a feature this device doesn't have. Each
/// returns 0 on success. Outputs are made with dovo_img_pixels_new / dovo_img_buffer_new and
/// become the core's, on failure too. Called from any thread.
typedef struct DovoImgPlatform {
  /// Decodes a file the core has no reader for (HEIC), as stored (not turned upright), into
  /// RGBA; `max_pixels` (0: full size) allows a smaller copy. Sets the EXIF orientation (1-8)
  /// and the ICC profile of the space it decoded into (left empty: sRGB).
  int32_t (*decode)(const uint8_t *data, size_t len, uint64_t max_pixels, DovoImgPixels *out,
                    uint32_t *orientation, DovoBuffer *icc);
  /// Writes a HEIC file of a gray or RGBA picture in the space `icc` describes (empty: sRGB),
  /// with the EXIF and XMP of `carrier` (a tiny JPEG holding them; empty: none).
  int32_t (*encode_heic)(const DovoImgPixels *picture, const uint8_t *icc, size_t icc_len,
                         const uint8_t *carrier, size_t carrier_len, uint8_t quality,
                         DovoBuffer *out);
  /// A gray matte of the RGBA picture's subject, the picture's size: 255 on the subject.
  int32_t (*subject_matte)(const DovoImgPixels *picture, DovoImgPixels *out);
  /// The outlines of UTF-8 `text` in `font` (a font file's path or a font's name; empty: the
  /// system font) at `size` pixels, its first line's top at y = 0, y down, lines broken at
  /// `max_width` (0: only at line breaks), aligned 0 start, 1 centre, 2 end; written as a recipe
  /// path (count u32, then the commands).
  int32_t (*text_path)(const uint8_t *text, size_t text_len, const uint8_t *font, size_t font_len,
                       double size, double max_width, int32_t align, DovoBuffer *out);
  /// The RGBA picture's subject as gray mattes stacked top to bottom, each the picture's size:
  /// all of it first, then each thing found in front (a person, an animal, an object) on its own;
  /// the first alone when nothing is found.
  int32_t (*subject_instances)(const DovoImgPixels *picture, DovoImgPixels *out);
  /// Where the RGBA picture has text: a gray matte of its size, 255 over each line found.
  int32_t (*text_regions)(const DovoImgPixels *picture, DovoImgPixels *out);
} DovoImgPlatform;

/// Sets the platform's table (copied); NULL removes it.
void dovo_img_set_platform(const DovoImgPlatform *table);

#define DOVO_IMG_FEATURE_DECODE 1
#define DOVO_IMG_FEATURE_HEIC 2
#define DOVO_IMG_FEATURE_SUBJECT 4
#define DOVO_IMG_FEATURE_TEXT 8
#define DOVO_IMG_FEATURE_INSTANCES 16
#define DOVO_IMG_FEATURE_FIND_TEXT 32

/// What the platform does: DOVO_IMG_FEATURE_* bits.
uint32_t dovo_img_features(void);

/// Sets the size in bytes of the cache of pictures reused while a recipe is edited (layers,
/// subject mattes); 0 empties it. 96 MB at first.
void dovo_img_cache_limit(uint64_t bytes);

typedef struct DovoImgSource DovoImgSource;

/// Opens the picture file at `path` (UTF-8): NULL with `*error` set when it can't be read or
/// isn't a picture the core knows.
DovoImgSource *dovo_img_open_path(const char *path, int32_t *error);
/// Opens a picture file held in memory (copied).
DovoImgSource *dovo_img_open_memory(const uint8_t *data, size_t len, int32_t *error);
void dovo_img_source_free(DovoImgSource *source);

/// What the file says about itself, as a UTF-8 JSON object (release with dovo_buffer_free):
/// format, width, height (as stored), orientation (1-8), displayWidth, displayHeight (upright),
/// frames, animated, loops (null: plays once; 0: forever), durationMs, hasAlpha, bits, bytes,
/// hasProfile, hasExif, hasXmp, hasLocation, profile, make, model, taken (null when absent).
DovoBuffer dovo_img_info(const DovoImgSource *source);

typedef struct DovoImgJob DovoImgJob;

DovoImgJob *dovo_img_job_new(void);
/// Released after its work returned.
void dovo_img_job_free(DovoImgJob *job);
/// Caps the pictures the job reads or makes: pixels and bytes of samples (0: the default,
/// 400 MP and 2 GB).
void dovo_img_job_set_limits(DovoImgJob *job, uint64_t max_pixels, uint64_t max_bytes);
/// A folder for tiles of steps that read out of order (rotations, perspective); NULL: none.
void dovo_img_job_set_scratch(DovoImgJob *job, const char *path);
/// Stops the job's work at its next check (it returns DOVO_IMG_CANCELLED); stays set.
void dovo_img_job_cancel(const DovoImgJob *job);
/// The share of the current work done, 0 to 1.
float dovo_img_job_progress(const DovoImgJob *job);
/// The last work's result (DOVO_IMG_OK or an error), its message copied NUL-terminated into
/// `out` (at most `cap` bytes).
int32_t dovo_img_job_error(const DovoImgJob *job, char *out, size_t cap);

/// The recipe's result at most `max_pixels` large, as RGBA in the picture's own colour space:
/// the result code.
int32_t dovo_img_preview(const DovoImgJob *job, const uint8_t *recipe, size_t recipe_len,
                         const DovoImgSource *const *sources, size_t count, uint64_t max_pixels,
                         DovoImgPixels *out);
/// The subject of an 8-bit RGBA picture as gray mattes stacked in `out`, each the picture's size,
/// `out.frames` of them: all of it first (its edge fitted to the picture, and with `flags` bit 0
/// the text near it kept), then each thing found in front on its own, then (bit 0) each block of
/// text on its own (DOVO_IMG_FEATURE_INSTANCES, text with DOVO_IMG_FEATURE_FIND_TEXT): the
/// result code.
int32_t dovo_img_subject_instances(const DovoImgJob *job, const DovoImgPixels *picture,
                                   uint32_t flags, DovoImgPixels *out);
/// Frames `first ..` (at most `count`) of an animated GIF, PNG or WebP, each fitted into
/// `max_pixels` (0: full size), as RGBA stacked in `out`, and their delays in `delays_ms`
/// (`count` entries; NULL: not wanted).
int32_t dovo_img_frames(const DovoImgJob *job, const DovoImgSource *source, uint32_t first,
                        uint32_t count, uint64_t max_pixels, DovoImgPixels *out,
                        uint32_t *delays_ms);
/// Runs the recipe and saves it as its OUTPUT says into `path` (UTF-8). A recipe that saves one
/// file per frame needs `{n}` in the path, replaced by each frame's number from 1 (zero-padded
/// to the same width). Files are written beside their path and moved into place when complete.
int32_t dovo_img_run(const DovoImgJob *job, const uint8_t *recipe, size_t recipe_len,
                     const DovoImgSource *const *sources, size_t count, const char *path);
/// Runs a recipe that saves one file into `out` (release with dovo_buffer_free).
int32_t dovo_img_run_to_buffer(const DovoImgJob *job, const uint8_t *recipe, size_t recipe_len,
                               const DovoImgSource *const *sources, size_t count,
                               DovoBuffer *out);

// MARK: - Drawing bench

/// The drawing bench (apple/Bench/DrawBench.swift): only in a core built with the draw-bench
/// feature (scripts/engine_bench/run.sh --draw), never in the app.
typedef struct DovoDrawBench DovoDrawBench;
/// Opens a scene file (UTF-8 path; fonts beside it). NULL when it can't be read.
DovoDrawBench *dovo_draw_bench_open(const char *path);
/// Draws the scene `repeats` times into an 8-bit page, whole (`threads` 0) or in bands on
/// `threads` threads: milliseconds per drawing, -1 on failure; the page's hash in `hash`.
double dovo_draw_bench_run(DovoDrawBench *bench, uint32_t threads, uint32_t repeats, uint64_t *hash);
void dovo_draw_bench_free(DovoDrawBench *bench);

#ifdef __cplusplus
}
#endif

#endif
