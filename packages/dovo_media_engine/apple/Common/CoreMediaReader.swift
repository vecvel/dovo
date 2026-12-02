// OWNER: NAT-07
//
// The engine core's container readers (packages/dovo_media_engine/core, Rust, through
// core/include/dovo_core.h) behind the MediaReader interface, so the player, the probe, the
// packager and the rewrap writer use them exactly as they used the Swift readers they replace.
// Local files are opened by the core itself; any other source (an http(s) link, bytes in memory)
// is read through callbacks into the Swift source. Nothing is logged (rule 30).

import Foundation
#if canImport(DovoCore)
import DovoCore
#endif

/// Why a disc doesn't open.
public enum DiscError: Error, Equatable {
  /// AACS / BD+ or CSS protected content: never played, never worked around.
  case encrypted
  /// No title worth playing (every playlist shorter than a minute, or none readable).
  case noTitle

  /// The message the player shows (no path in it).
  public var message: String {
    switch self {
    case .encrypted: return "encrypted disc"
    case .noTitle: return "no playable title on the disc"
    }
  }
}

/// A reader of the engine core.
class CoreMediaReader: MediaReader {
  fileprivate let handle: OpaquePointer
  let container: MediaContainer
  private var cachedTracks: [MediaTrack] = []
  private var tracksVersion: UInt64 = 0
  private var faultReported = false

  /// Called with the core's description when one of its readers meets a fault (the reader then
  /// ends). Test harnesses set it to fail loudly; the app leaves it unset.
  static var onFault: ((String) -> Void)?

  fileprivate init(handle: OpaquePointer, container: MediaContainer) {
    self.handle = handle
    self.container = container
  }

  deinit { dovo_reader_free(handle) }

  /// The core's reader of [container] over [source]; nil when the bytes are not that container.
  /// [reopen] gives a second source over the same bytes for work on another thread.
  static func open(_ source: MediaByteSource, container: MediaContainer, extension ext: String,
                   reopen: (() -> MediaByteSource?)? = nil) -> MediaReader? {
    let raw = Int32(code(container))
    let before = dovo_core_faults()
    let opened: OpaquePointer?
    if let file = source as? FileByteSource {
      opened = dovo_reader_open_file(file.path, raw, ext)
    } else {
      opened = dovo_reader_open(CoreSource.callbacks(source, reopen: reopen), raw, ext)
    }
    guard let handle = opened else {
      reportFault(since: before)
      return nil
    }
    return wrap(handle: handle, container: container)
  }

  private static func wrap(handle: OpaquePointer, container: MediaContainer) -> MediaReader {
    let capabilities = dovo_reader_capabilities(handle)
    if capabilities & UInt32(DOVO_CAP_DISC_INFO) != 0 {
      return CoreDiscReader(handle: handle, container: container)
    }
    if capabilities & UInt32(DOVO_CAP_MATROSKA_CUES) != 0 {
      return CoreMatroskaReader(handle: handle, container: container)
    }
    if capabilities & UInt32(DOVO_CAP_FORMAT_CHANGE_INDEX) != 0 {
      return CoreMp4MediaReader(handle: handle, container: container)
    }
    if capabilities & UInt32(DOVO_CAP_KEYFRAME_INDEX) != 0 {
      return CoreIndexedMediaReader(handle: handle, container: container)
    }
    if capabilities & UInt32(DOVO_CAP_KEYFRAME_SCAN) != 0 {
      return CoreTsMediaReader(handle: handle, container: container)
    }
    return CoreMediaReader(handle: handle, container: container)
  }

  static func isDiscCandidate(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    if ["iso", "bdmv", "ifo"].contains(ext) {
      if url.isFileURL { return true }
      let scheme = url.scheme?.lowercased()
      return (scheme == "http" || scheme == "https") && ext == "iso"
    }
    guard url.isFileURL else { return false }
    return dovo_disc_is_candidate(url.path) == 1
  }

  static func openDisc(_ url: URL) throws -> MediaReader? {
    var err: Int32 = Int32(DOVO_DISC_NOT_DISC)
    let before = dovo_core_faults()
    let opened: OpaquePointer?
    if url.pathExtension.lowercased() == "iso", !url.isFileURL {
      guard let source = ByteSources.open(url) else { return nil }
      opened = dovo_disc_open_iso(CoreSource.callbacks(source, reopen: { ByteSources.open(url) }), url.absoluteString, &err)
    } else {
      guard url.isFileURL else { return nil }
      opened = dovo_disc_open_path(url.path, &err)
    }
    if err == Int32(DOVO_DISC_ENCRYPTED) { throw DiscError.encrypted }
    if err == Int32(DOVO_DISC_NO_TITLE) { throw DiscError.noTitle }
    guard let handle = opened else {
      reportFault(since: before)
      return nil
    }
    let container = mediaContainer(dovo_reader_container(handle)) ?? .mpegTs
    return wrap(handle: handle, container: container)
  }

  static func isTsLayout(_ head: [UInt8]) -> Bool {
    head.withUnsafeBufferPointer { buf in
      guard let base = buf.baseAddress else { return false }
      return dovo_ts_packet_layout(base, buf.count, nil, nil) == 1
    }
  }

  private static func mediaContainer(_ raw: Int32) -> MediaContainer? {
    switch raw {
    case Int32(DOVO_CONTAINER_MATROSKA): return .matroska
    case Int32(DOVO_CONTAINER_MPEG_TS): return .mpegTs
    case Int32(DOVO_CONTAINER_MPEG_PS): return .mpegPs
    case Int32(DOVO_CONTAINER_AVI): return .avi
    case Int32(DOVO_CONTAINER_FLV): return .flv
    case Int32(DOVO_CONTAINER_OGG): return .ogg
    case Int32(DOVO_CONTAINER_ASF): return .asf
    case Int32(DOVO_CONTAINER_MP4): return .mp4
    case Int32(DOVO_CONTAINER_MXF): return .mxf
    case Int32(DOVO_CONTAINER_WTV): return .wtv
    case Int32(DOVO_CONTAINER_ELEMENTARY): return .elementary
    case Int32(DOVO_CONTAINER_AUDIO_FILE): return .audioFile
    case Int32(DOVO_CONTAINER_REAL_MEDIA): return .realMedia
    default: return nil
    }
  }

  private static func code(_ container: MediaContainer) -> Int {
    switch container {
    case .matroska: return Int(DOVO_CONTAINER_MATROSKA)
    case .mpegTs: return Int(DOVO_CONTAINER_MPEG_TS)
    case .mpegPs: return Int(DOVO_CONTAINER_MPEG_PS)
    case .avi: return Int(DOVO_CONTAINER_AVI)
    case .flv: return Int(DOVO_CONTAINER_FLV)
    case .ogg: return Int(DOVO_CONTAINER_OGG)
    case .asf: return Int(DOVO_CONTAINER_ASF)
    case .mp4: return Int(DOVO_CONTAINER_MP4)
    case .mxf: return Int(DOVO_CONTAINER_MXF)
    case .wtv: return Int(DOVO_CONTAINER_WTV)
    case .elementary: return Int(DOVO_CONTAINER_ELEMENTARY)
    case .audioFile: return Int(DOVO_CONTAINER_AUDIO_FILE)
    case .realMedia: return Int(DOVO_CONTAINER_REAL_MEDIA)
    }
  }

  /// A fault while opening (no reader to ask): the core's count tells, as the harness opens one
  /// reader at a time.
  private static func reportFault(since before: UInt64) {
    guard let onFault, dovo_core_faults() > before else { return }
    var text = [CChar](repeating: 0, count: 512)
    let n = dovo_core_last_fault(&text, text.count)
    onFault(n > 0 ? String(cString: text) : "fault")
  }

  /// A fault in this reader ended it; the harness hears of it once. Faults in other readers
  /// (on other threads) are theirs.
  fileprivate func checkFaults() {
    guard !faultReported, let onFault = Self.onFault else { return }
    var text = [CChar](repeating: 0, count: 512)
    guard dovo_reader_fault(handle, &text, text.count) > 0 else { return }
    faultReported = true
    onFault(String(cString: text))
  }

  var tracks: [MediaTrack] {
    let version = dovo_reader_tracks_version(handle)
    if version != tracksVersion {
      tracksVersion = version
      let count = dovo_reader_track_count(handle)
      var out: [MediaTrack] = []
      out.reserveCapacity(count)
      var t = DovoTrack()
      for i in 0..<count where dovo_reader_track(handle, i, &t) == 1 { out.append(Self.track(t)) }
      cachedTracks = out
    }
    return cachedTracks
  }

  var durationNs: Int64 { dovo_reader_duration_ns(handle) }

  private(set) lazy var attachments: [MediaAttachment] = {
    var out: [MediaAttachment] = []
    var name = DovoBytes(), mime = DovoBytes(), data = DovoBytes()
    for i in 0..<dovo_reader_attachment_count(handle) where dovo_reader_attachment(handle, i, &name, &mime, &data) == 1 {
      out.append(MediaAttachment(name: Self.string(name) ?? "", mime: Self.string(mime) ?? "", data: Self.data(data) ?? Data()))
    }
    return out
  }()

  func seek(toNs ns: Int64, videoTrack: Int?) {
    dovo_reader_seek(handle, ns, videoTrack.map(Int64.init) ?? Int64.min)
    checkFaults()
  }

  func nextPacket() -> MediaPacket? {
    var p = DovoPacket()
    guard dovo_reader_next_packet(handle, &p) == 1 else {
      checkFaults()
      return nil
    }
    return Self.packet(p)
  }

  fileprivate static func packet(_ p: DovoPacket) -> MediaPacket {
    let data: Data
    if let ptr = p.data.ptr, p.data.cap > 0 {
      let buffer = p.data
      data = Data(bytesNoCopy: ptr, count: buffer.len, deallocator: .custom { _, _ in dovo_buffer_free(buffer) })
    } else {
      data = Data()
    }
    var packet = MediaPacket(track: Int(p.track), ptsNs: p.pts_ns, durationNs: optional(p.duration_ns),
                             keyframe: p.keyframe != 0, data: data, dtsNs: optional(p.dts_ns))
    packet.discardPaddingNs = p.discard_padding_ns
    packet.decodeOnly = p.decode_only != 0
    packet.trimBeforeNs = optional(p.trim_before_ns)
    if let ns = optional(p.stated_ns) { packet.statedDuration = (ns, p.stated_precision_ns) }
    if let format = p.format { packet.format = track(format.pointee) }
    return packet
  }

  // MARK: - Conversions

  private static func optional(_ v: Int64) -> Int64? { v == Int64.min ? nil : v }

  private static func optionalInt(_ v: Int64) -> Int? { v == Int64.min ? nil : Int(v) }

  fileprivate static func string(_ b: DovoBytes) -> String? {
    guard let ptr = b.ptr else { return nil }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: b.len), as: UTF8.self)
  }

  fileprivate static func data(_ b: DovoBytes) -> Data? {
    guard let ptr = b.ptr else { return nil }
    return Data(bytes: ptr, count: b.len)
  }

  fileprivate static func track(_ t: DovoTrack) -> MediaTrack {
    var m = MediaTrack()
    m.number = Int(t.number)
    m.kind = MediaTrack.Kind(rawValue: Int(t.kind)) ?? .other
    m.codecId = string(t.codec_id) ?? ""
    m.codecPrivate = data(t.codec_private)
    m.fourCC = string(t.four_cc)
    m.language = string(t.language)
    m.name = string(t.name)
    m.isDefault = t.is_default != 0
    m.isForced = t.is_forced != 0
    m.isEnabled = t.is_enabled != 0
    m.defaultDurationNs = optional(t.default_duration_ns)
    m.width = Int(t.width)
    m.height = Int(t.height)
    m.displayWidth = optionalInt(t.display_width)
    m.displayHeight = optionalInt(t.display_height)
    m.interlaced = Int(t.interlaced)
    m.fieldOrder = Int(t.field_order)
    m.sampleRate = t.sample_rate
    m.outputSampleRate = t.output_sample_rate.isNaN ? nil : t.output_sample_rate
    m.channels = Int(t.channels)
    m.bitDepth = optionalInt(t.bit_depth)
    m.strippedHeader = data(t.stripped_header)
    m.unsupportedEncoding = t.unsupported_encoding != 0
    m.codecDelayNs = t.codec_delay_ns
    m.colour.matrix = optionalInt(t.colour_matrix)
    m.colour.transfer = optionalInt(t.colour_transfer)
    m.colour.primaries = optionalInt(t.colour_primaries)
    m.colour.fullRange = t.full_range != 0
    m.colour.maxCll = optionalInt(t.max_cll)
    m.colour.maxFall = optionalInt(t.max_fall)
    if let mastering = t.mastering { m.colour.mastering = Array(UnsafeBufferPointer(start: mastering, count: t.mastering_len)) }
    if let type = string(t.dolby_vision_type), let record = data(t.dolby_vision_record) { m.dolbyVision = (type, record) }
    return m
  }
}

/// A core reader that knows its keyframes without reading the file (FLV's metadata index, AVI's
/// idx1, ASF's simple index, Matroska's cues).
class CoreIndexedMediaReader: CoreMediaReader, MediaKeyframeIndex {
  fileprivate func applyTrackFilter(_ filter: Set<Int>?) {
    if let filter {
      let ids = filter.map(Int64.init)
      ids.withUnsafeBufferPointer { buf in
        var sentinel: Int64 = 0
        withUnsafePointer(to: &sentinel) { fallback in
          dovo_reader_set_track_filter(handle, buf.baseAddress ?? fallback, buf.count)
        }
      }
    } else {
      dovo_reader_set_track_filter(handle, nil, 0)
    }
    checkFaults()
  }

  func keyframeTimesNs(track: Int) -> [Int64] {
    var times = DovoTimes()
    guard dovo_reader_keyframe_times(handle, Int64(track), &times) == 1 else {
      checkFaults()
      return []
    }
    defer { dovo_times_free(times) }
    guard let ptr = times.ptr else { return [] }
    return Array(UnsafeBufferPointer(start: ptr, count: times.len))
  }
}

/// MP4 / QuickTime core reader with keyframe index, track filter, and table-derived format changes.
final class CoreMp4MediaReader: CoreIndexedMediaReader, MediaTrackFiltering, MediaFormatChangeIndex {
  var trackFilter: Set<Int>? {
    didSet { applyTrackFilter(trackFilter) }
  }

  func formatChanges(videoTrack: Int, audioTracks: [Int]) -> [NativeHlsPeriodStart] {
    let audioIds = audioTracks.map(Int64.init)
    let changes: OpaquePointer? = audioIds.withUnsafeBufferPointer { buf in
      dovo_reader_format_changes(handle, Int64(videoTrack), buf.baseAddress, buf.count)
    }
    guard let changes else {
      checkFaults()
      return []
    }
    defer { dovo_format_changes_free(changes) }
    let count = dovo_format_changes_count(changes)
    var out: [NativeHlsPeriodStart] = []
    out.reserveCapacity(count)
    for i in 0..<count {
      let ns = dovo_format_changes_ns(changes, i)
      var cVideo = DovoTrack()
      let video = dovo_format_changes_video(changes, i, &cVideo) == 1 ? CoreMediaReader.track(cVideo) : nil
      let aCount = dovo_format_changes_audio_count(changes, i)
      var audio: [Int: MediaTrack] = [:]
      audio.reserveCapacity(aCount)
      for a in 0..<aCount {
        var trackNum: Int64 = 0
        var cAudio = DovoTrack()
        if dovo_format_changes_audio(changes, i, a, &trackNum, &cAudio) == 1 {
          audio[Int(trackNum)] = CoreMediaReader.track(cAudio)
        }
      }
      out.append(NativeHlsPeriodStart(ns: ns, video: video, audio: audio))
    }
    return out
  }
}

/// Matroska / WebM core reader with cue cluster lookups and track-filtered reads.
final class CoreMatroskaReader: CoreIndexedMediaReader, MediaTrackFiltering {
  var trackFilter: Set<Int>? {
    didSet { applyTrackFilter(trackFilter) }
  }

  func cueTimesNs(track: Int) -> [Int64] { keyframeTimesNs(track: track) }

  func cueClusters(track: Int, fromNs: Int64, toNs: Int64) -> [(timeNs: Int64, offset: Int64)] {
    var times = DovoTimes(), offsets = DovoTimes()
    guard dovo_reader_cue_clusters(handle, Int64(track), fromNs, toNs, &times, &offsets) == 1 else {
      checkFaults()
      return []
    }
    defer {
      dovo_times_free(times)
      dovo_times_free(offsets)
    }
    guard let tPtr = times.ptr, let oPtr = offsets.ptr else { return [] }
    let count = min(times.len, offsets.len)
    return (0..<count).map { (tPtr[$0], oPtr[$0]) }
  }

  func cueClusterOffsets(track: Int) -> [Int64] {
    var offsets = DovoTimes()
    guard dovo_reader_cue_cluster_offsets(handle, Int64(track), &offsets) == 1 else {
      checkFaults()
      return []
    }
    defer { dovo_times_free(offsets) }
    guard let ptr = offsets.ptr else { return [] }
    return Array(UnsafeBufferPointer(start: ptr, count: offsets.len))
  }

  func packets(inClusterAt offset: Int64) -> [MediaPacket] {
    var list = DovoPacketList()
    guard dovo_reader_packets_in_cluster(handle, offset, &list) == 1 else {
      checkFaults()
      return []
    }
    defer { dovo_packets_free(list) }
    guard let ptr = list.ptr else { return [] }
    return (0..<list.len).map { CoreMediaReader.packet(ptr[$0]) }
  }
}

private final class ScanProgressBox {
  let progress: (Int64, Bool) -> Bool
  init(_ progress: @escaping (Int64, Bool) -> Bool) { self.progress = progress }
}

private func scanKeyframesImpl(_ reader: CoreMediaReader, videoTrack: Int,
                              progress: @escaping (Int64, Bool) -> Bool) -> (keys: [Int64], changes: [Int64], endNs: Int64)? {
  let box = ScanProgressBox(progress)
  var keys = DovoTimes(), changes = DovoTimes()
  var endNs: Int64 = 0
  let ok = withExtendedLifetime(box) {
    let ctx = Unmanaged.passUnretained(box).toOpaque()
    return dovo_reader_scan_keyframes(
      reader.handle, Int64(videoTrack),
      { ctx, ptsNs, change in
        guard let ctx else { return 0 }
        let b = Unmanaged<ScanProgressBox>.fromOpaque(ctx).takeUnretainedValue()
        return b.progress(ptsNs, change != 0) ? 1 : 0
      },
      ctx, &keys, &changes, &endNs
    )
  }
  guard ok == 1 else {
    reader.checkFaults()
    return nil
  }
  defer {
    dovo_times_free(keys)
    dovo_times_free(changes)
  }
  let ks = keys.ptr.map { Array(UnsafeBufferPointer(start: $0, count: keys.len)) } ?? []
  let cs = changes.ptr.map { Array(UnsafeBufferPointer(start: $0, count: changes.len)) } ?? []
  return (ks, cs, endNs)
}

/// MPEG-TS core reader with fast keyframe scanning.
class CoreTsMediaReader: CoreMediaReader, MediaKeyframeScanning {
  func scanKeyframes(videoTrack: Int, progress: (Int64, Bool) -> Bool) -> (keys: [Int64], changes: [Int64], endNs: Int64)? {
    withoutActuallyEscaping(progress) { escaping in
      scanKeyframesImpl(self, videoTrack: videoTrack, progress: escaping)
    }
  }
}

/// Blu-ray disc playlist reader from the core.
final class CoreDiscReader: CoreTsMediaReader, MediaChapterProviding, MediaDiscInfo {
  private(set) lazy var chapters: [MediaChapter] = {
    let count = dovo_reader_chapter_count(handle)
    var out: [MediaChapter] = []
    out.reserveCapacity(count)
    for i in 0..<count {
      var startNs: Int64 = 0
      var title = DovoBytes()
      if dovo_reader_chapter(handle, i, &startNs, &title) == 1 {
        out.append(MediaChapter(startNs: startNs, title: CoreMediaReader.string(title)))
      }
    }
    return out
  }()

  private lazy var info: (String, Int64) = {
    var name = DovoBytes()
    var bytes: Int64 = 0
    if dovo_reader_disc_info(handle, &name, &bytes) == 1 {
      return (CoreMediaReader.string(name) ?? "Blu-ray", bytes)
    }
    return ("Blu-ray", 0)
  }()

  var discName: String { info.0 }
  var discBytes: Int64 { info.1 }
}

/// A Swift byte source as the core's callbacks.
private final class CoreSource {
  let source: MediaByteSource
  let reopen: (() -> MediaByteSource?)?

  init(_ source: MediaByteSource, reopen: (() -> MediaByteSource?)?) {
    self.source = source
    self.reopen = reopen
  }

  static func callbacks(_ source: MediaByteSource, reopen: (() -> MediaByteSource?)?) -> DovoSource {
    let context = Unmanaged.passRetained(CoreSource(source, reopen: reopen)).toOpaque()
    return DovoSource(
      context: context,
      size: source.size,
      read: { context, offset, out, count in
        guard let context, let out else { return 0 }
        let box = Unmanaged<CoreSource>.fromOpaque(context).takeUnretainedValue()
        guard let data = box.source.read(offset, count), data.count == count else { return 0 }
        data.copyBytes(to: out, count: count)
        return 1
      },
      reopen: { context, out in
        guard let context, let out else { return 0 }
        let box = Unmanaged<CoreSource>.fromOpaque(context).takeUnretainedValue()
        guard let fresh = box.reopen?() else { return 0 }
        out.pointee = CoreSource.callbacks(fresh, reopen: box.reopen)
        return 1
      },
      release: { context in
        guard let context else { return }
        Unmanaged<CoreSource>.fromOpaque(context).release()
      })
  }
}
