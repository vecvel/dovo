// OWNER: NAT-07
//
// The native engine's container readers behind one interface (docs/v1.2/player/NATIVE_ENGINE.md,
// step 5a). Every reader (Matroska / WebM, MPEG-TS / M2TS, MPEG-PS / VOB, AVI, FLV, Ogg, ASF, and
// MP4 / QuickTime for the files AVPlayer refuses) turns its file into the same tracks and compressed
// packets, so the player, the probe, the snapshot and the MP4 rewrap writer never look at the
// container.
//
// The common vocabulary for codecs is the Matroska codec id ("V_MPEG4/ISO/AVC" with an avcC record,
// "A_AAC" with an AudioSpecificConfig, "A_AC3", "A_DTS", "S_HDMV/PGS", …): a reader converts its
// own codec tags and configuration into that form (Annex B video gets an avcC / hvcC built from its
// parameter sets, ADTS loses its headers), so NativeFormats has one table for every container.
// Codecs the engine can't decode yet still get an id, so the probe refuses the file by name and it
// stays with libmpv.
//
// One reader belongs to one queue at a time. Nothing is logged (rule 30).

import CoreMedia
import Foundation

/// One track of a file.
public struct MediaTrack {
  enum Kind: Int {
    case video = 1
    case audio = 2
    case subtitle = 17
    case other = 0
  }

  /// The reader's id for the track (Matroska track number, MPEG-TS PID, AVI / ASF stream number…);
  /// packets carry it.
  var number = 0
  var kind: Kind = .other
  /// The codec as a Matroska codec id (see the file comment).
  var codecId = ""
  /// The codec configuration in the form Matroska stores it (avcC, hvcC, AudioSpecificConfig, …).
  var codecPrivate: Data?
  /// The container's FourCC for the codec (AVI / VFW tracks), upper-cased: some decoders follow the encoder it names.
  var fourCC: String?
  var language: String?
  var name: String?
  var isDefault = true
  var isForced = false
  var isEnabled = true
  var defaultDurationNs: Int64?
  var width = 0
  var height = 0
  var displayWidth: Int?
  var displayHeight: Int?
  /// FlagInterlaced (0 undetermined, 1 interlaced, 2 progressive) and FieldOrder (0 progressive,
  /// 1 top first, 2 undetermined, 6 bottom first, 9 / 14 bottom / top first swapped in storage).
  var interlaced = 0
  var fieldOrder = 2
  var sampleRate: Double = 0
  var outputSampleRate: Double?
  var channels = 0
  var bitDepth: Int?
  /// Bytes the muxer stripped from the start of every frame (header-stripping compression).
  var strippedHeader: Data?
  /// A content encoding the reader can't undo (zlib, encryption): the track can't be used.
  var unsupportedEncoding = false
  /// Opus/AAC priming to drop at the start (CodecDelay).
  var codecDelayNs: Int64 = 0
  var colour = MediaColour()
  /// A Dolby Vision configuration record (`dvcC` / `dvvC`) and its type.
  var dolbyVision: (type: String, record: Data)?
}

/// A video track's colour (ISO/IEC 23091-2 code points, SMPTE ST 2086 / CTA-861.3).
struct MediaColour {
  var matrix: Int?
  var transfer: Int?
  var primaries: Int?
  var fullRange = false
  var maxCll: Int?
  var maxFall: Int?
  /// Primaries R, G, B and the white point as CIE xy, then max and min luminance (cd/m²).
  var mastering: [Double]?
}

/// One attached file (fonts for SSA/ASS subtitles).
public struct MediaAttachment {
  let name: String
  let mime: String
  let data: Data
}

/// One compressed frame.
public struct MediaPacket {
  let track: Int
  let ptsNs: Int64
  let durationNs: Int64?
  let keyframe: Bool
  let data: Data
  /// The decode time, for containers that store one (MPEG-TS, FLV); nil: the MP4 writer rebuilds it
  /// from the presentation times.
  var dtsNs: Int64? = nil
  /// Encoder padding at the end of the decoded audio, to cut (Matroska DiscardPadding, the end
  /// granule of the last Ogg page, an MPEG-TS Opus end trim).
  var discardPaddingNs: Int64 = 0
  /// Decoded only so later frames decode (an MP4 edit list's lead-in before its window, or a
  /// reference picture past it): its picture or sound is not presented.
  var decodeOnly = false
  /// Decoded audio before this time is cut (a chained Ogg link's pre-skip, which would otherwise
  /// overlap the end of the link before it); nil: only what lies before the start or a seek target.
  var trimBeforeNs: Int64? = nil
  /// The audio's exact length when the container states one for this very packet (a Matroska
  /// BlockDuration on an unlaced block, the part of an MP4 sample an edit keeps) and how precise
  /// the statement is (two container ticks: rounded timestamps): decoded audio longer than that by
  /// more than the precision is padding.
  var statedDuration: (ns: Int64, precisionNs: Int64)? = nil

  /// [sample], this packet's decoded audio, without what lies before [fromNs] (a seek target, the
  /// start of the timeline) and without the padding the container marks at its end; nil when
  /// nothing is left.
  func trimmedAudio(_ sample: CMSampleBuffer, fromNs: Int64) -> CMSampleBuffer? {
    NativePcm.trim(sample, fromNs: max(fromNs, trimBeforeNs ?? fromNs), endPaddingNs: max(0, discardPaddingNs),
                   stated: statedDuration)
  }
  /// The track's configuration from this packet on, when it changed mid-stream (a new PMT or
  /// sequence header, a new AAC config, the next link of a chained Ogg file): the player builds a new
  /// format description or decoder from it. Same track number, same kind.
  var format: MediaTrack? = nil
}

/// One chapter on the reader's timeline.
struct MediaChapter: Equatable {
  let startNs: Int64
  let title: String?
}

/// A reader that knows the file's chapters (a Blu-ray playlist's marks).
protocol MediaChapterProviding: AnyObject {
  var chapters: [MediaChapter] { get }
}

/// A reader that plays a disc (a Blu-ray playlist, a DVD title set) rather than one file.
protocol MediaDiscInfo: AnyObject {
  /// "Blu-ray" or "DVD".
  var discName: String { get }
  /// The bytes the disc's streams take (for the statistics' average bit rate).
  var discBytes: Int64 { get }
}

/// The containers the engine reads.
enum MediaContainer: String {
  case matroska, mpegTs, mpegPs, avi, flv, ogg, asf, mp4
  /// MXF (MxfDemuxer), Windows Recorded TV (WtvDemuxer).
  case mxf, wtv
  /// A raw elementary stream, and a plain audio file (WAV / AIFF / CAF…) (ElementaryStreams).
  case elementary, audioFile
  case realMedia
}

/// A container reader: tracks, length and compressed packets in storage order.
protocol MediaReader: AnyObject {
  var container: MediaContainer { get }
  var tracks: [MediaTrack] { get }
  /// The length in nanoseconds (0 when unknown).
  var durationNs: Int64 { get }
  /// Fonts for SSA/ASS subtitles (Matroska only so far).
  var attachments: [MediaAttachment] { get }

  /// Moves to the last keyframe at or before [ns] (of [videoTrack] when given), or the start.
  func seek(toNs ns: Int64, videoTrack: Int?)

  /// The next packet in storage order, or nil at the end.
  func nextPacket() -> MediaPacket?
}

extension MediaReader {
  var attachments: [MediaAttachment] { [] }

  func track(number: Int) -> MediaTrack? { tracks.first { $0.number == number } }
}

// Older names, kept while code written against the Matroska-only engine moves over.
typealias MkvTrack = MediaTrack
typealias MkvPacket = MediaPacket
typealias MkvAttachment = MediaAttachment

/// Opens the right reader for a file or link.
enum MediaReaders {
  /// Extensions the engine tries; the first bytes decide the reader (a mislabelled file still opens).
  static let extensions: Set<String> = [
    "mkv", "webm", "ts", "m2ts", "mts", "m2t", "tsv", "avi", "flv", "ogg", "ogv", "oga", "opus", "asf", "wmv", "wma",
    "mpg", "mpeg", "vob", "m2p",
    "dovomerge",
    // MXF, Windows recordings, raw video streams and the audio formats AVPlayer doesn't play.
    "mxf", "wtv", "dvr-ms", "h264", "264", "avc", "h265", "hevc", "265", "vvc", "266", "ivf", "obu", "y4m", "m2v", "mpv",
    "vc1", "rcv", "h263", "263",
    "dv", "dif", "bik", "bk2", "smk",
    "dts", "dtshd", "mlp", "thd", "w64", "rf64", "bw64",
    "amr", "awb", "ape", "tta", "wv", "mpc", "dsf", "dff", "at3", "oma", "aa3",
    "rm", "rmvb", "ra",
  ]

  /// MP4 / QuickTime and the audio files AVPlayer plays itself (it keeps them: AirPlay, Now
  /// Playing), so the engine reads them only when AVPlayer refuses one; 3GP / 3G2 go through the
  /// MP4 reader, a raw MPEG-4 .m4v stream through the raw stream reader.
  static let fallbackExtensions: Set<String> = [
    "mp4", "m4v", "mov", "3gp", "3g2", "3gpp", "3gpp2", "mp3", "aac", "adts", "ac3", "eac3", "ec3", "wav", "aif", "aiff",
    "aifc", "caf", "flac",
  ]

  /// A local file or an http(s) link with one of [extensions], or a disc: an `.iso` image, a
  /// Blu-ray `index.bdmv`, or a local folder (a disc root, its BDMV or VIDEO_TS folder).
  static func isCandidate(_ url: URL) -> Bool {
    (extensions.contains(url.pathExtension.lowercased()) && isReadable(url)) || CoreMediaReader.isDiscCandidate(url)
  }

  /// A local file or an http(s) link with one of [fallbackExtensions].
  static func isFallbackCandidate(_ url: URL) -> Bool {
    fallbackExtensions.contains(url.pathExtension.lowercased()) && isReadable(url)
  }

  private static func isReadable(_ url: URL) -> Bool {
    if url.isFileURL { return true }
    let scheme = url.scheme?.lowercased()
    return scheme == "http" || scheme == "https"
  }

  /// The reader for [url], or nil when no reader knows the file.
  static func open(_ url: URL) -> MediaReader? { try? openChecked(url) }

  /// The reader for [url]; nil when no reader knows it, a DiscError when it is a disc that can't
  /// play (encrypted, no title).
  static func openChecked(_ url: URL) throws -> MediaReader? {
    if url.pathExtension.lowercased() == "dovomerge" {
      return ArchiveSequenceReader.openManifest(at: url)
    }
    if CoreMediaReader.isDiscCandidate(url) {
      return try CoreMediaReader.openDisc(url)
    }
    guard let source = ByteSources.open(url) else { return nil }
    let reopen: (() -> MediaByteSource?)? = url.isFileURL ? { ByteSources.open(url) } : nil
    return open(source, extension: url.pathExtension.lowercased(), reopen: reopen)
  }

  /// The reader for [source]: by its first bytes, with [ext] breaking ties (MPEG-TS has no magic
  /// at offset 0 when it starts mid-packet).
  static func open(_ source: MediaByteSource, extension ext: String = "", reopen: (() -> MediaByteSource?)? = nil) -> MediaReader? {
    guard let head = source.read(0, Int(min(source.size, 1024))) else { return nil }
    switch sniff([UInt8](head)) {
    case .matroska: return CoreMediaReader.open(source, container: .matroska, extension: ext, reopen: reopen)
    case .mpegTs: return CoreMediaReader.open(source, container: .mpegTs, extension: ext, reopen: reopen)
    case .mpegPs: return CoreMediaReader.open(source, container: .mpegPs, extension: ext, reopen: reopen)
    case .avi: return CoreMediaReader.open(source, container: .avi, extension: ext, reopen: reopen)
    case .flv: return CoreMediaReader.open(source, container: .flv, extension: ext, reopen: reopen)
    case .ogg: return CoreMediaReader.open(source, container: .ogg, extension: ext, reopen: reopen)
    case .asf: return CoreMediaReader.open(source, container: .asf, extension: ext, reopen: reopen)
    case .mp4: return CoreMediaReader.open(source, container: .mp4, extension: ext, reopen: reopen)
    case .mxf: return CoreMediaReader.open(source, container: .mxf, extension: ext, reopen: reopen)
    case .wtv: return CoreMediaReader.open(source, container: .wtv, extension: ext, reopen: reopen)
    case .elementary:
      return CoreMediaReader.open(source, container: .elementary, extension: ext, reopen: reopen)
    case .audioFile:
      return CoreMediaReader.open(source, container: .audioFile, extension: ext, reopen: reopen)
    case .realMedia: return CoreMediaReader.open(source, container: .realMedia, extension: ext, reopen: reopen)
    case nil:
      // A transport stream that starts mid-packet resyncs inside the reader.
      if ["ts", "m2ts", "mts", "m2t", "tsv"].contains(ext) {
        return CoreMediaReader.open(source, container: .mpegTs, extension: ext, reopen: reopen)
      }
      // A program stream whose first pack isn't at offset 0 (the reader finds it).
      if ["mpg", "mpeg", "vob", "m2p"].contains(ext) {
        return CoreMediaReader.open(source, container: .mpegPs, extension: ext, reopen: reopen)
      }
      // MXF with a run-in before its header partition.
      if ext == "mxf" { return CoreMediaReader.open(source, container: .mxf, extension: ext, reopen: reopen) }
      // Raw streams and plain audio files have no common signature: each format checks its own.
      return CoreMediaReader.open(source, container: .elementary, extension: ext, reopen: reopen)
    }
  }

  /// The container whose signature [head] starts with.
  static func sniff(_ head: [UInt8]) -> MediaContainer? {
    func at(_ offset: Int, _ bytes: [UInt8]) -> Bool {
      offset + bytes.count <= head.count && Array(head[offset..<(offset + bytes.count)]) == bytes
    }
    if at(0, [0x1A, 0x45, 0xDF, 0xA3]) { return .matroska }
    if at(0, Array("RIFF".utf8)), at(8, Array("AVI ".utf8)) || at(8, Array("AVIX".utf8)) { return .avi }
    if at(0, Array("FLV".utf8)), head.count > 3, head[3] == 1 { return .flv }
    if at(0, Array("OggS".utf8)) { return .ogg }
    if at(0, [0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11, 0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C]) { return .asf }
    if at(0, [0x00, 0x00, 0x01, 0xBA]) { return .mpegPs }
    if at(0, [0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02]) { return .mxf }
    if at(0, [0xB7, 0xD8, 0x00, 0x20, 0x37, 0x49, 0xDA, 0x11, 0xA6, 0x4E, 0x00, 0x07, 0xE9, 0x5E, 0xAD, 0x8D]) { return .wtv }
    if ["RIFF", "RF64", "BW64"].contains(where: { at(0, Array($0.utf8)) }), at(8, Array("WAVE".utf8)) { return .audioFile }
    if at(0, Array("FORM".utf8)), at(8, Array("AIFF".utf8)) || at(8, Array("AIFC".utf8)) { return .audioFile }
    if at(0, Array("caff".utf8)) || at(0, Array("riff".utf8)) { return .audioFile }
    if ["fLaC", "DKIF", "YUV4MPEG2 ", "BIK", "KB2", "SMK2", "SMK4", "#!AMR", "MAC ", "TTA1", "DSD ", "wvpk", "MP+", "MPCK", "ea3", "EA3"].contains(where: { at(0, Array($0.utf8)) }) { return .elementary }
    if at(0, Array("FRM8".utf8)), at(12, Array("DSD ".utf8)) { return .elementary }
    if at(0, Array(".RMF".utf8)) || at(0, Array(".RMP".utf8)) || at(0, [0x2E, 0x72, 0x61, 0xFD]) { return .realMedia }
    // ISO base media / QuickTime: a known box type in the first box header.
    if head.count >= 8, ["ftyp", "moov", "mdat", "free", "wide", "skip", "pnot", "styp", "sidx"].contains(where: { at(4, Array($0.utf8)) }) {
      return .mp4
    }
    if CoreMediaReader.isTsLayout(head) { return .mpegTs }
    return nil
  }
}

/// Sequential reads over a MediaByteSource through a reusable buffer: the small header reads of
/// RIFF, ASF, FLV and Ogg cost no source call each.
final class SourceCursor {
  let source: MediaByteSource
  private(set) var position: Int64 = 0
  private var buffer = Data()
  private var bufferStart: Int64 = 0
  private let chunk: Int

  init(_ source: MediaByteSource, chunk: Int = 256 * 1024) {
    self.source = source
    self.chunk = chunk
  }

  var size: Int64 { source.size }
  var remaining: Int64 { source.size - position }
  var atEnd: Bool { position >= source.size }

  func seek(_ offset: Int64) { position = max(0, min(offset, source.size)) }

  func skip(_ count: Int64) { seek(Bytes.add(position, count)) }

  /// [count] bytes from the position (the position moves past them), or nil past the end.
  func read(_ count: Int) -> Data? {
    guard let data = peek(count) else { return nil }
    position += Int64(count)
    return data
  }

  /// [count] bytes from the position without moving it.
  func peek(_ count: Int) -> Data? {
    guard count >= 0, Int64(count) <= source.size - position else { return nil }
    if count == 0 { return Data() }
    let bufferEnd = bufferStart + Int64(buffer.count)
    if position >= bufferStart, position + Int64(count) <= bufferEnd {
      let start = Int(position - bufferStart)
      return buffer.subdata(in: start..<(start + count))
    }
    if count > chunk / 2 { return source.read(position, count) }
    guard let fresh = source.read(position, Int(min(Int64(chunk), source.size - position))) else { return nil }
    buffer = fresh
    bufferStart = position
    return buffer.subdata(in: 0..<count)
  }

  func u8() -> UInt8? { read(1)?.first }

  func u16le() -> UInt16? { read(2).map { UInt16($0[$0.startIndex]) | UInt16($0[$0.startIndex + 1]) << 8 } }

  func u32le() -> UInt32? { read(4).map { Bytes.u32le($0, 0) } }

  func u64le() -> UInt64? { read(8).map { UInt64(Bytes.u32le($0, 0)) | UInt64(Bytes.u32le($0, 4)) << 32 } }

  func u16be() -> UInt16? { read(2).map { UInt16($0[$0.startIndex]) << 8 | UInt16($0[$0.startIndex + 1]) } }

  func u24be() -> UInt32? { read(3).map { Bytes.be($0, 0, 3) } }

  func u32be() -> UInt32? { read(4).map { Bytes.be($0, 0, 4) } }
}

/// Integer reads from Data at an offset relative to its start index.
enum Bytes {
  static func be(_ d: Data, _ offset: Int, _ count: Int) -> UInt32 {
    var v: UInt32 = 0
    let base = d.startIndex + offset
    for i in 0..<count { v = v << 8 | UInt32(d[base + i]) }
    return v
  }

  static func u16le(_ d: Data, _ offset: Int) -> UInt16 {
    let base = d.startIndex + offset
    return UInt16(d[base]) | UInt16(d[base + 1]) << 8
  }

  static func u32le(_ d: Data, _ offset: Int) -> UInt32 {
    let base = d.startIndex + offset
    return UInt32(d[base]) | UInt32(d[base + 1]) << 8 | UInt32(d[base + 2]) << 16 | UInt32(d[base + 3]) << 24
  }

  static func u64le(_ d: Data, _ offset: Int) -> UInt64 {
    UInt64(u32le(d, offset)) | UInt64(u32le(d, offset + 4)) << 32
  }

  /// A 64-bit size, count or time from a file as a signed value, capped at 2^48 so that sums and
  /// small products with it can't overflow (no real file comes near).
  static func i64le(_ d: Data, _ offset: Int) -> Int64 { Int64(min(u64le(d, offset), 1 << 48)) }

  /// A time or offset computed in floating point from file fields, as an integer: 0 for a value
  /// that is not a number, and never beyond ±2^60 (so a later sum can't overflow).
  static func ns(_ v: Double) -> Int64 {
    guard v.isFinite else { return 0 }
    return Int64(max(-1.152921504606847e18, min(1.152921504606847e18, v)))
  }

  /// A size computed in floating point from file fields, as an integer (0 … 2^31).
  static func int(_ v: Double) -> Int {
    guard v.isFinite else { return 0 }
    return Int(max(0, min(2_147_483_648, v)))
  }

  /// A product of file fields that stays within ±2^60 instead of overflowing.
  static func mul(_ a: Int64, _ b: Int64) -> Int64 {
    let (value, overflow) = a.multipliedReportingOverflow(by: b)
    let limit: Int64 = 1 << 60
    if overflow { return (a < 0) == (b < 0) ? limit : -limit }
    return max(-limit, min(limit, value))
  }

  /// A sum of file fields that stays within ±2^60 instead of overflowing.
  static func add(_ a: Int64, _ b: Int64) -> Int64 {
    let (value, overflow) = a.addingReportingOverflow(b)
    let limit: Int64 = 1 << 60
    if overflow { return a < 0 ? -limit : limit }
    return max(-limit, min(limit, value))
  }

  static func u16le(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }

  static func u32le(_ b: [UInt8], _ i: Int) -> Int {
    Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
  }

  static func u16be(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }

  static func u32be(_ b: [UInt8], _ i: Int) -> Int {
    Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
  }

  /// A little-endian FourCC as text ("avc1", "H264").
  static func fourCC(_ value: UInt32) -> String {
    String(bytes: (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }, encoding: .ascii) ?? ""
  }
}
