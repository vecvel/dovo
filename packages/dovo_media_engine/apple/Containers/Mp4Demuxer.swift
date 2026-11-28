// OWNER: NAT-07
//
// Dovo's own MP4 / QuickTime reader (ISO/IEC 14496-12 and -14, the QuickTime file format;
// docs/v1.2/player/NATIVE_ENGINE.md, step 5a). AVPlayer plays every MP4 it can; this reader is for
// the ones it refuses (DTS, TrueHD, FLAC, Opus or PCM sound it won't decode, MPEG-2 or VP9 video,
// odd QuickTime entries), so the native engine plays them instead of libmpv.
//
// - Header: `moov` (a QuickTime compressed `cmov` inflated first) with one `trak` per track:
//   `tkhd`, the edit list (`elst`: a start offset and leading empty edits; edits that cut, skip or
//   repeat media rewrite the samples, see applyEdits), `mdhd` (timescale, language), `hdlr` (kind)
//   and the sample table
//   (`stsd` entries; `stts`, `ctts`, `stsc`, `stsz` / `stz2`, `stco` / `co64`, `stss`, and the
//   `roll` sample group for audio pre-roll). Each track's samples become flat arrays of offsets,
//   sizes, decode times and composition offsets.
// - Sample entries map to the engine's Matroska codec ids: avc1 / avc3 / hvc1 / hev1 / dvh1 / dvhe
//   (avcC, hvcC, dvcC / dvvC), vp09 (vpcC colour), av01 (av1C), mp4v and mp4a by their esds object
//   type, ac-3 / ec-3, dtsc / dtsh / dtsl / dtse (dtsx / dtsy are DTS-UHD), mlpa (TrueHD), fLaC
//   (dfLa), Opus (dOps → OpusHead), alac, ipcm / fpcm (pcmC) and QuickTime lpcm / sowt / twos /
//   in24 / in32 / raw, mjpa / mjpb / jpeg, the XDCAM and HDV MPEG-2 entries; `colr`, `pasp`,
//   `mdcv` and `clli` give the picture's shape and colour. HDR SEI and Dolby Vision RPUs in the
//   first keyframe fill what the boxes leave out. The first sample tells DTS, AC-3, MPEG audio and
//   TrueHD rates and channels the way the other readers read them.
// - Timed text: tx3g (with its styles; QuickTime text too), wvtt (with cue settings) and stpp (TTML)
//   become SRT-style UTF-8 text with ASS tags (SubtitleMp4Text, SubtitleTtml).
// - Fragmented MP4: `moof` / `traf` (`tfhd`, `tfdt`, `trun`) after an `mvex` (`trex` defaults),
//   read a fragment at a time; seeking uses `sidx`, else `mfra` / `tfra`, else one walk over the
//   fragment headers.
// - Reading goes in file order across tracks (each track's next sample, smallest offset first);
//   linear PCM samples are joined into packets. A sample whose description differs from the one
//   before (several `stsd` entries) brings a new format.
// - Seeking: the video track's last sync sample at or before the target; the other tracks from
//   half a second before it (audio pre-roll included).
//
// Nothing is logged (rule 30).

import Compression
import Foundation

final class Mp4Demuxer: MediaReader {
  let container = MediaContainer.mp4
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  private enum TextFormat { case tx3g, wvtt, ttml }

  private final class Track {
    var media = MediaTrack()
    var id = 0
    var timescale: Int64 = 1
    /// The first edit's media time (timescale units) and the leading empty edits (ns).
    var mediaTime: Int64 = 0
    var emptyNs: Int64 = 0
    var text: TextFormat?
    /// A `tx3g` entry's default style.
    var tx3gDefaults: SubtitleMp4Text.Tx3gDefaults?
    /// Linear PCM: samples are frames and get joined.
    var pcm = false
    /// QuickTime compressed sound counted in PCM frames (sample size 1): the sound description's
    /// frames and bytes per packet, to cut each chunk into the codec's packets.
    var framedSound: (frames: Int, bytes: Int)?
    /// The sample descriptions (stsd entries) and, with more than one, each sample's.
    var descriptions: [MediaTrack] = []
    var descIndex: [UInt8] = []
    var lastDesc = 0
    var roll = 0
    // trex defaults (fragmented).
    var defaultDuration: UInt32 = 0
    var defaultSize: UInt32 = 0
    var defaultFlags: UInt32 = 0
    /// Fragmented: where the next fragment's decode times go on.
    var decodeEnd: Int64 = 0
    // Samples.
    var offsets: [Int64] = []
    var sizes: [UInt32] = []
    var dts: [Int64] = []
    var cts: [Int32] = []
    var syncs: [Int] = []
    var allSync = true
    var lastDuration: Int64 = 0
    var next = 0
    /// Every edit (duration in the movie timescale, media time in this track's; -1: empty).
    var edits: [(duration: Int64, mediaTime: Int64)] = []
    /// After an edit list rewrote the samples: those decoded only to decode others (empty: none),
    /// and how much of a sample an edit cuts at its end keeps (ns from the sample's start: a last
    /// packet often decodes to fewer frames than its table duration says).
    var decodeOnly: [Bool] = []
    var keptNs: [Int: Int64] = [:]
    /// A fragmented file whose movie box lists samples too (a recording cut before its fragments
    /// took over): that table, played before the first fragment.
    var movieTable: (offsets: [Int64], sizes: [UInt32], dts: [Int64], cts: [Int32], syncs: [Int], allSync: Bool,
                     lastDuration: Int64, descIndex: [UInt8])?

    var count: Int { offsets.count }

    /// Back to the movie box's own samples; false when it has none.
    func restoreMovieTable() -> Bool {
      guard let m = movieTable else { return false }
      (offsets, sizes, dts, cts, syncs, allSync, lastDuration, descIndex) =
        (m.offsets, m.sizes, m.dts, m.cts, m.syncs, m.allSync, m.lastDuration, m.descIndex)
      next = 0
      decodeEnd = (m.dts.last ?? 0) + m.lastDuration
      return true
    }

    func ns(_ t: Int64) -> Int64 {
      guard timescale > 0 else { return 0 }
      return Bytes.add(Bytes.mul(t / timescale, 1_000_000_000), t % timescale * 1_000_000_000 / timescale)
    }

    func units(_ ns: Int64) -> Int64 {
      Bytes.add(Bytes.mul(ns / 1_000_000_000, timescale), ns % 1_000_000_000 * timescale / 1_000_000_000)
    }

    func ptsNs(_ i: Int) -> Int64 {
      Bytes.add(ns(Bytes.add(dts[i], (cts.isEmpty ? 0 : Int64(cts[i])) - mediaTime)), emptyNs)
    }

    func dtsNs(_ i: Int) -> Int64 { Bytes.add(ns(Bytes.add(dts[i], -mediaTime)), emptyNs) }

    /// Media time [t] (timescale units) on the presentation timeline, in ns.
    func timelineNs(_ t: Int64) -> Int64 { Bytes.add(ns(Bytes.add(t, -mediaTime)), emptyNs) }

    func duration(_ i: Int) -> Int64 { i + 1 < dts.count ? dts[i + 1] - dts[i] : lastDuration }

    func isSync(_ i: Int) -> Bool {
      if allSync { return true }
      var lo = 0, hi = syncs.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if syncs[mid] < i { lo = mid + 1 } else { hi = mid }
      }
      return lo < syncs.count && syncs[lo] == i
    }

    /// The last sync sample at or before [i] (0 when none).
    func syncAtOrBefore(_ i: Int) -> Int {
      if allSync { return i }
      var lo = 0, hi = syncs.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if syncs[mid] <= i { lo = mid + 1 } else { hi = mid }
      }
      return lo > 0 ? syncs[lo - 1] : 0
    }

    /// The last sample whose decode time is at or before [t] (timescale units), or -1.
    func lastSample(atOrBefore t: Int64) -> Int {
      var lo = 0, hi = dts.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if dts[mid] <= t { lo = mid + 1 } else { hi = mid }
      }
      return lo - 1
    }

    func clearSamples() {
      offsets.removeAll(keepingCapacity: true)
      sizes.removeAll(keepingCapacity: true)
      dts.removeAll(keepingCapacity: true)
      cts.removeAll(keepingCapacity: true)
      syncs.removeAll(keepingCapacity: true)
      descIndex.removeAll(keepingCapacity: true)
      allSync = true
      next = 0
    }
  }

  private let source: MediaByteSource
  private var all: [Track] = []
  private var reading: [Track] = []
  /// Only these tracks are read (MediaTrackFiltering).
  var trackFilter: Set<Int>?
  private var isQuickTime = false
  private var pending: [MediaPacket] = []
  private var pendingHead = 0

  // Fragmented files.
  private var fragmented = false
  private var nextBox: Int64 = 0
  private var firstFragment: Int64 = 0
  private var fragmentIndex: [(offset: Int64, ns: Int64)] = []
  /// After a fragmented seek: video samples before this offset, and other samples before this
  /// time, are skipped; video starts at a sync sample.
  private var seekVideoOffset: Int64?
  private var seekOthersNs: Int64?
  private var awaitVideoSync = false

  private static let videoCodecs: [String: NalCodec] = ["avc1": .h264, "avc3": .h264, "dvav": .h264, "dva1": .h264,
                                                        "hvc1": .hevc, "hev1": .hevc, "dvh1": .hevc, "dvhe": .hevc]

  init?(source: MediaByteSource) {
    self.source = source
    guard let moov = readTopLevel() else { return nil }
    parseMovie(moov)
    reading = all.filter { $0.media.kind != .other && !$0.descriptions.isEmpty }
    guard !reading.isEmpty else { return nil }
    if fragmented {
      for t in reading where t.count > 0 {
        t.movieTable = (t.offsets, t.sizes, t.dts, t.cts, t.syncs, t.allSync, t.lastDuration, t.descIndex)
        t.decodeEnd = (t.dts.last ?? 0) + t.lastDuration
      }
      buildFragmentIndex()
      nextBox = firstFragment
      // The movie box's samples come first when it has some; else the first fragment's.
      if !reading.contains(where: { $0.movieTable != nil }) { _ = loadFragment() }
    }
    for t in reading { finishTrack(t) }
    var audioSeen = false, videoSeen = false
    for t in reading.sorted(by: { $0.id < $1.id }) {
      switch t.media.kind {
      case .video:
        t.media.isDefault = !videoSeen && t.media.isEnabled
        videoSeen = videoSeen || t.media.isDefault
      case .audio:
        t.media.isDefault = !audioSeen && t.media.isEnabled
        audioSeen = audioSeen || t.media.isDefault
      case .subtitle, .other:
        t.media.isDefault = false
      }
    }
    if !videoSeen, let first = reading.first(where: { $0.media.kind == .video }) { first.media.isDefault = true }
    if !audioSeen, let first = reading.first(where: { $0.media.kind == .audio }) { first.media.isDefault = true }
    tracks = reading.sorted { $0.id < $1.id }.map(\.media)
    if fragmented {
      seek(toNs: 0, videoTrack: nil)
    } else {
      for t in reading {
        t.next = 0
        durationNs = max(durationNs, t.count > 0 ? t.ptsNs(t.count - 1) + t.ns(t.lastDuration) : 0)
      }
    }
  }

  // MARK: - Boxes

  private struct Box {
    let type: String
    let body: Range<Int>
  }

  private static func fourCC(_ b: [UInt8], _ i: Int) -> String {
    String(bytes: b[i..<(i + 4)].map { $0 == 0 ? 0x20 : $0 }, encoding: .isoLatin1) ?? ""
  }

  /// The boxes in [range] of [b].
  private static func boxes(_ b: [UInt8], _ range: Range<Int>) -> [Box] {
    var out: [Box] = []
    var i = range.lowerBound
    while i + 8 <= range.upperBound {
      var size = Bytes.u32be(b, i)
      var header = 8
      if size == 1 {
        // A 64-bit size: a box inside an in-memory parent never needs the high word.
        guard i + 16 <= range.upperBound, Bytes.u32be(b, i + 8) == 0 else { break }
        size = Bytes.u32be(b, i + 12)
        header = 16
      } else if size == 0 {
        size = range.upperBound - i
      }
      guard size >= header, i + size <= range.upperBound else { break }
      out.append(Box(type: fourCC(b, i + 4), body: (i + header)..<(i + size)))
      i += size
    }
    return out
  }

  private static func child(_ b: [UInt8], _ range: Range<Int>, _ type: String) -> Box? {
    boxes(b, range).first { $0.type == type }
  }

  /// The box at [path] below [range] ("mdia/minf/stbl").
  private static func find(_ b: [UInt8], _ range: Range<Int>, _ path: String) -> Box? {
    var current = range
    var found: Box?
    for part in path.split(separator: "/") {
      guard let box = child(b, current, String(part)) else { return nil }
      found = box
      current = box.body
    }
    return found
  }

  /// A 64-bit field as a signed value within ±2^48 (−1, the "none" marker, stays −1), so sums and
  /// time conversions of file values can't overflow.
  private static func u64(_ b: [UInt8], _ i: Int) -> Int64 {
    let raw = Int64(bitPattern: UInt64(Bytes.u32be(b, i)) << 32 | UInt64(Bytes.u32be(b, i + 4)))
    return max(-(1 << 48), min(1 << 48, raw))
  }

  /// How many [size]-byte table entries of a box whose entries start at [start] fit before [end]
  /// (a damaged count can't make a loop run past the box).
  private static func entries(_ count: Int, from start: Int, to end: Int, size: Int) -> Int {
    max(0, min(count, (end - start) / size))
  }

  /// The top-level header of the box at [offset]: type, total size, header size.
  private func boxHeader(_ offset: Int64) -> (type: String, size: Int64, header: Int)? {
    guard let raw = source.read(offset, Int(min(16, source.size - offset))), raw.count >= 8 else { return nil }
    let h = [UInt8](raw)
    var size = Int64(Bytes.u32be(h, 0))
    var header = 8
    if size == 1 {
      guard h.count >= 16 else { return nil }
      size = Self.u64(h, 8)
      header = 16
    } else if size == 0 {
      size = source.size - offset
    }
    guard size >= Int64(header) else { return nil }
    return (Self.fourCC(h, 4), size, header)
  }

  /// Walks the top-level boxes: the brand, `moov`, where the first `moof` is and a `sidx`.
  private func readTopLevel() -> [UInt8]? {
    var at: Int64 = 0
    var moov: [UInt8]?
    var sawFtyp = false
    var boxes = 0
    while at + 8 <= source.size, boxes < 100_000, let h = boxHeader(at) {
      boxes += 1
      switch h.type {
      case "ftyp":
        sawFtyp = true
        if let brand = source.read(at + Int64(h.header), 4) { isQuickTime = brand == Data("qt  ".utf8) }
      case "moov":
        guard h.size < 512 << 20, let data = source.read(at, Int(h.size)) else { return nil }
        moov = Self.uncompressedMovie([UInt8](data)) ?? [UInt8](data)
      case "moof":
        if firstFragment == 0 { firstFragment = at }
      case "sidx":
        if fragmentIndex.isEmpty, h.size < 16 << 20, let data = source.read(at, Int(h.size)) {
          readSidx([UInt8](data), boxEnd: at + h.size, depth: 0)
        }
      default:
        break
      }
      // A fragmented file's fragments are walked later; a plain file ends at its moov / mdat.
      if moov != nil, firstFragment != 0 || at + h.size >= source.size { break }
      if moov != nil, h.type != "moov", h.type != "free", h.type != "skip", h.type != "sidx", h.type != "moof",
         h.type != "uuid", h.type != "udta", h.type != "meta" { break }
      at += h.size
    }
    if !sawFtyp { isQuickTime = true }
    guard let moov else { return nil }
    if firstFragment == 0 { firstFragment = at }
    return moov
  }

  /// Whether a VC-1 Advanced profile sample starts with a sequence or entry point header.
  private static func vc1RandomAccess(_ data: Data) -> Bool {
    data.withUnsafeBytes { b -> Bool in
      var i = 0
      while i + 3 < min(b.count, 128) {
        if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
          if b[i + 3] == 0x0E || b[i + 3] == 0x0F { return true }
          if b[i + 3] == 0x0D { return false }
        }
        i += 1
      }
      return false
    }
  }

  /// Whether a plausible box header (a size that fits, a printable type) starts at [at].
  private static func boxFits(_ b: [UInt8], at: Int, end: Int) -> Bool {
    guard at + 8 <= end else { return at == end }
    let size = Bytes.u32be(b, at)
    return size >= 8 && at + size <= end && b[(at + 4)..<(at + 8)].allSatisfy { $0 >= 0x20 && $0 < 0x7F }
  }

  /// A QuickTime compressed movie header (`moov` holding `cmov`: `dcom` names the method, `cmvd`
  /// the uncompressed size and the zlib data): the `moov` box it inflates to, or nil.
  private static func uncompressedMovie(_ b: [UInt8]) -> [UInt8]? {
    guard let moov = boxes(b, 0..<b.count).first(where: { $0.type == "moov" }),
          let cmov = child(b, moov.body, "cmov"), let dcom = child(b, cmov.body, "dcom"), dcom.body.count >= 4,
          fourCC(b, dcom.body.lowerBound) == "zlib", let cmvd = child(b, cmov.body, "cmvd"), cmvd.body.count > 6 else { return nil }
    let size = Bytes.u32be(b, cmvd.body.lowerBound)
    guard size >= 8, size < 64 << 20, cmvd.body.count > 10,
          let plain = Self.inflate(Data(b[(cmvd.body.lowerBound + 4)..<cmvd.body.upperBound]), limit: size) else { return nil }
    let out = [UInt8](plain)
    // The zlib stream's Adler-32 (its last four bytes) must match: damaged data inflates to garbage.
    guard out.count >= 8, fourCC(out, 4) == "moov", Self.adler32(out) == UInt32(Bytes.u32be(b, cmvd.body.upperBound - 4))
    else { return nil }
    return out
  }

  /// [data] (a zlib stream) inflated, or nil when it isn't one or grows past [limit].
  private static func inflate(_ data: Data, limit: Int = 32 << 20) -> Data? {
    guard data.count > 2, data[data.startIndex] & 0x0F == 8 else { return nil }
    let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    defer { stream.deallocate() }
    guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
    defer { compression_stream_destroy(stream) }
    let chunk = 64 * 1024
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
    defer { buffer.deallocate() }
    var out = Data()
    let ok: Bool = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
      stream.pointee.src_ptr = base + 2
      stream.pointee.src_size = raw.count - 2
      while true {
        stream.pointee.dst_ptr = buffer
        stream.pointee.dst_size = chunk
        let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
        let made = chunk - stream.pointee.dst_size
        if made > 0 { out.append(buffer, count: made) }
        if status == COMPRESSION_STATUS_END { return true }
        guard status == COMPRESSION_STATUS_OK, made > 0, out.count <= limit else { return false }
      }
    }
    return ok ? out : nil
  }

  /// The Adler-32 checksum of [b] (RFC 1950).
  private static func adler32(_ b: [UInt8]) -> UInt32 {
    var a: UInt32 = 1, s: UInt32 = 0
    var i = 0
    while i < b.count {
      let end = min(b.count, i + 5552)
      while i < end {
        a &+= UInt32(b[i])
        s &+= a
        i += 1
      }
      a %= 65521
      s %= 65521
    }
    return s << 16 | a
  }

  // MARK: - Movie

  private func parseMovie(_ b: [UInt8]) {
    let moov = Self.boxes(b, 0..<b.count).first { $0.type == "moov" }?.body ?? 0..<0
    var movieScale: Int64 = 1000
    var movieDuration: Int64 = 0
    if let mvhd = Self.child(b, moov, "mvhd") {
      let v = b[mvhd.body.lowerBound]
      let at = mvhd.body.lowerBound + (v == 1 ? 20 : 12)
      if at + 12 <= mvhd.body.upperBound {
        movieScale = Int64(max(Bytes.u32be(b, at), 1))
        movieDuration = v == 1 ? Self.u64(b, at + 4) : Int64(Bytes.u32be(b, at + 4))
      }
    }
    if movieDuration > 0, movieDuration != 0xFFFF_FFFF { durationNs = Bytes.mul(movieDuration, 1_000_000_000) / movieScale }
    for box in Self.boxes(b, moov) where box.type == "trak" {
      if let t = parseTrack(b, box.body, movieScale: movieScale) { all.append(t) }
    }
    if let mvex = Self.child(b, moov, "mvex") {
      fragmented = true
      for box in Self.boxes(b, mvex.body) {
        let i = box.body.lowerBound
        if box.type == "trex", box.body.count >= 24, let t = all.first(where: { $0.id == Bytes.u32be(b, i + 4) }) {
          t.defaultDuration = UInt32(Bytes.u32be(b, i + 12))
          t.defaultSize = UInt32(Bytes.u32be(b, i + 16))
          t.defaultFlags = UInt32(Bytes.u32be(b, i + 20))
        } else if box.type == "mehd", box.body.count >= 8 {
          let d = b[i] == 1 ? Self.u64(b, i + 4) : Int64(Bytes.u32be(b, i + 4))
          durationNs = max(durationNs, Bytes.mul(d, 1_000_000_000) / movieScale)
        }
      }
    }
  }

  private func parseTrack(_ b: [UInt8], _ trak: Range<Int>, movieScale: Int64) -> Track? {
    let t = Track()
    guard let tkhd = Self.child(b, trak, "tkhd"), tkhd.body.count >= 84 else { return nil }
    let tv = b[tkhd.body.lowerBound]
    let tb = tkhd.body.lowerBound
    t.id = Bytes.u32be(b, tb + (tv == 1 ? 20 : 12))
    t.media.number = t.id
    t.media.isEnabled = b[tb + 3] & 1 != 0
    let sizeAt = tb + (tv == 1 ? 88 : 76)
    let tkhdWidth = sizeAt + 8 <= tkhd.body.upperBound ? Bytes.u32be(b, sizeAt) >> 16 : 0
    let tkhdHeight = sizeAt + 8 <= tkhd.body.upperBound ? Bytes.u32be(b, sizeAt + 4) >> 16 : 0
    guard let mdia = Self.child(b, trak, "mdia"), let mdhd = Self.child(b, mdia.body, "mdhd") else { return nil }
    let mv = b[mdhd.body.lowerBound]
    let mb = mdhd.body.lowerBound + (mv == 1 ? 20 : 12)
    guard mb + (mv == 1 ? 14 : 10) <= mdhd.body.upperBound else { return nil }
    t.timescale = Int64(max(Bytes.u32be(b, mb), 1))
    let language = Bytes.u16be(b, mb + (mv == 1 ? 12 : 8))
    if language >= 0x400, language != 0x55C4 { // packed ISO-639-2/T; "und" is 0x55C4
      let code = String(bytes: [UInt8(0x60 + (language >> 10 & 31)), UInt8(0x60 + (language >> 5 & 31)), UInt8(0x60 + (language & 31))],
                        encoding: .ascii)
      if let code, code.allSatisfy({ $0.isLetter }) { t.media.language = code }
    }
    if let hdlr = Self.child(b, mdia.body, "hdlr"), hdlr.body.count >= 12 {
      switch Self.fourCC(b, hdlr.body.lowerBound + 8) {
      case "vide": t.media.kind = .video
      case "soun": t.media.kind = .audio
      case "subt", "text", "sbtl", "clcp": t.media.kind = .subtitle
      default: t.media.kind = .other
      }
    }
    parseEdits(b, trak, t, movieScale: movieScale)
    guard let stbl = Self.find(b, mdia.body, "minf/stbl") else { return nil }
    if let stsd = Self.child(b, stbl.body, "stsd"), stsd.body.count >= 8 {
      for entry in Self.boxes(b, (stsd.body.lowerBound + 8)..<stsd.body.upperBound) {
        var m = sampleEntry(b, entry, t)
        m.number = t.id
        m.language = t.media.language
        m.isEnabled = t.media.isEnabled
        if m.kind == .video, m.width == 0 { (m.width, m.height) = (tkhdWidth, tkhdHeight) }
        t.descriptions.append(m)
      }
    }
    guard let first = t.descriptions.first else { return t }
    t.media = first
    parseSampleTable(b, stbl.body, t)
    applyEdits(t, movieScale: movieScale)
    return t
  }

  private func parseEdits(_ b: [UInt8], _ trak: Range<Int>, _ t: Track, movieScale: Int64) {
    guard let elst = Self.find(b, trak, "edts/elst"), elst.body.count >= 8 else { return }
    let v = b[elst.body.lowerBound]
    let count = Bytes.u32be(b, elst.body.lowerBound + 4)
    let entry = v == 1 ? 20 : 12
    var i = elst.body.lowerBound + 8
    for _ in 0..<count {
      guard i + entry <= elst.body.upperBound else { return }
      let duration = v == 1 ? Self.u64(b, i) : Int64(Bytes.u32be(b, i))
      let mediaTime = v == 1 ? Self.u64(b, i + 8) : Int64(Int32(bitPattern: UInt32(Bytes.u32be(b, i + 4))))
      i += entry
      // A dwell (rate 0) holds one picture: it plays as an ordinary edit of its length.
      t.edits.append((duration, mediaTime == -1 ? -1 : max(0, mediaTime)))
    }
    for e in t.edits {
      if e.mediaTime == -1 {
        t.emptyNs = Bytes.add(t.emptyNs, Bytes.mul(e.duration, 1_000_000_000) / max(movieScale, 1))
        continue
      }
      t.mediaTime = e.mediaTime
      return
    }
  }

  /// Applies an edit list beyond a start offset (ISO/IEC 14496-12 §8.6.6): media cut at an edit's
  /// end, edits that skip or repeat media. The samples are rewritten into presentation order of
  /// the edits: each edit's pictures in its window keep their order and get the edit's times; the
  /// pictures that only lead up to them (from the keyframe before, references after the window)
  /// are decode-only; audio cut at an edit's end keeps only the edit's part. Edits that continue
  /// the media where the one before ended join it, so an edit list that only restates the media
  /// plays it straight through, decoded once.
  private func applyEdits(_ t: Track, movieScale: Int64) {
    guard t.edits.count > 1 || t.edits.first.map({ $0.mediaTime >= 0 && $0.duration > 0 }) == true, !t.pcm, t.text == nil,
          t.count > 0, t.media.kind == .video || t.media.kind == .audio else { return }
    let scale = max(movieScale, 1)
    // Where the media's presentation ends (composition offsets included).
    var mediaEnd: Int64 = 0
    for i in max(0, t.count - 64)..<t.count {
      mediaEnd = max(mediaEnd, t.dts[i] + (t.cts.isEmpty ? 0 : Int64(t.cts[i])) + t.duration(i))
    }
    // (presentation start, media start, media end) in this track's timescale.
    var windows: [(start: Int64, from: Int64, to: Int64)] = []
    var at: Int64 = 0
    for (k, e) in t.edits.enumerated() {
      // The last edit's zero duration (some writers): to the end of the media.
      let length = e.duration == 0 && k == t.edits.count - 1 ? Int64.max / 4 : Bytes.mul(e.duration, t.timescale) / scale
      defer { at = Bytes.add(at, length) }
      guard e.mediaTime >= 0, length > 0 else { continue }
      let to = min(Bytes.add(e.mediaTime, length), mediaEnd)
      guard to > e.mediaTime else { continue }
      // A window that continues the one before in media and on the timeline joins it (durations
      // converted from the movie timescale round by up to a tick).
      let slack = max(1, t.timescale / scale)
      if let last = windows.last, abs(e.mediaTime - last.to) <= slack, abs(at - (last.start + last.to - last.from)) <= slack {
        windows[windows.count - 1].to = to
        continue
      }
      windows.append((at, e.mediaTime, to))
    }
    // Nothing beyond a plain start offset: the media plays to its end as before (audio that starts
    // more than a second in drops what lies before its priming second).
    guard let first = windows.first,
          windows.count > 1 || first.to < mediaEnd || (t.media.kind == .audio && first.from > t.timescale) else { return }
    let video = t.media.kind == .video
    var order: [Int] = [], dts: [Int64] = [], cts: [Int32] = [], hidden: [Bool] = []
    var padding: [Int: Int64] = [:]
    for (w, window) in windows.enumerated() {
      let shift = window.start - window.from
      var range: ClosedRange<Int>
      var shown: (Int) -> Bool
      if video {
        // The pictures whose display interval meets the window.
        var lo = Int.max, hi = -1
        for i in 0..<t.count {
          let c = t.dts[i] + (t.cts.isEmpty ? 0 : Int64(t.cts[i]))
          if c < window.to, c + t.duration(i) > window.from {
            lo = min(lo, i)
            hi = max(hi, i)
          }
        }
        guard hi >= 0 else { continue }
        range = t.syncAtOrBefore(lo)...hi
        shown = { i in
          let c = t.dts[i] + (t.cts.isEmpty ? 0 : Int64(t.cts[i]))
          return c < window.to && c + t.duration(i) > window.from
        }
      } else {
        guard let firstIn = (0..<t.count).first(where: { t.dts[$0] + t.duration($0) > window.from }),
              firstIn < t.count, t.dts[firstIn] < window.to else { continue }
        let lastIn = (firstIn..<t.count).last(where: { t.dts[$0] < window.to }) ?? firstIn
        // The second before the window primes the decoder (at least the roll distance).
        let primeStart = window.from - t.timescale
        let primeFrom = min(max(0, firstIn - max(1, t.roll)), (0..<firstIn).last(where: { t.dts[$0] <= primeStart }) ?? 0)
        range = primeFrom...lastIn
        shown = { i in w == 0 ? true : i >= firstIn }
        let end = t.dts[lastIn] + t.duration(lastIn)
        if end > window.to { padding[order.count + (lastIn - primeFrom)] = t.ns(window.to - t.dts[lastIn]) }
      }
      for i in range {
        order.append(i)
        let mappedDts = Bytes.add(t.dts[i], shift)
        let d = max(mappedDts, (dts.last ?? Int64.min / 2) + 1)
        dts.append(d)
        let presentation = Bytes.add(t.dts[i] + (t.cts.isEmpty ? 0 : Int64(t.cts[i])), shift)
        cts.append(Int32(clamping: presentation - d))
        hidden.append(!shown(i))
      }
    }
    guard !order.isEmpty else { return }
    t.offsets = order.map { t.offsets[$0] }
    t.sizes = order.map { t.sizes[$0] }
    if !t.descIndex.isEmpty { t.descIndex = order.map { $0 < t.descIndex.count ? t.descIndex[$0] : 0 } }
    let lastSource = order[order.count - 1]
    t.lastDuration = t.duration(lastSource)
    if !t.allSync { t.syncs = order.indices.filter { t.isSync(order[$0]) } }
    t.dts = dts
    t.cts = cts
    t.decodeOnly = hidden.contains(true) ? hidden : []
    t.keptNs = padding
    t.mediaTime = 0
    t.emptyNs = 0
  }

  // MARK: - Sample table

  private func parseSampleTable(_ b: [UInt8], _ stbl: Range<Int>, _ t: Track) {
    var sizes: [UInt32] = []
    var chunkOffsets: [Int64] = []
    var stsc: [(first: Int, perChunk: Int, desc: Int)] = []
    var stts: [(count: Int, delta: Int64)] = []
    var ctts: [(count: Int, offset: Int32)] = []
    var syncNumbers: [Int]?
    var pcmFrames: (size: Int, count: Int)?
    for box in Self.boxes(b, stbl) {
      let i = box.body.lowerBound, end = box.body.upperBound
      guard box.body.count >= 8 else { continue }
      let count = Bytes.u32be(b, i + 4)
      switch box.type {
      case "stsz":
        guard box.body.count >= 12 else { continue }
        let fixed = Bytes.u32be(b, i + 4), n = Bytes.u32be(b, i + 8)
        if fixed != 0, t.pcm || (fixed == 1 && t.framedSound != nil) {
          // One entry per PCM frame would cost 20 bytes of table per frame: runs are built below.
          pcmFrames = (fixed, n)
        } else if fixed != 0 {
          // No more samples of that size than the file holds (a damaged count claims millions).
          sizes = [UInt32](repeating: UInt32(fixed), count: min(n, Self.maxSamples, Int(source.size / Int64(fixed)) + 1))
        } else {
          sizes.reserveCapacity(min(n, (end - i) / 4))
          for k in 0..<Self.entries(n, from: i + 12, to: end, size: 4) { sizes.append(UInt32(Bytes.u32be(b, i + 12 + 4 * k))) }
        }
      case "stz2":
        guard box.body.count >= 12 else { continue }
        let field = Int(b[i + 7]), n = min(Bytes.u32be(b, i + 8), 2 * (end - i))
        sizes.reserveCapacity(n)
        for k in 0..<n {
          switch field {
          case 4:
            let byte = i + 12 + k / 2
            guard byte < end else { break }
            sizes.append(UInt32(k % 2 == 0 ? b[byte] >> 4 : b[byte] & 0x0F))
          case 8:
            guard i + 12 + k < end else { break }
            sizes.append(UInt32(b[i + 12 + k]))
          default:
            guard i + 12 + 2 * k + 2 <= end else { break }
            sizes.append(UInt32(Bytes.u16be(b, i + 12 + 2 * k)))
          }
        }
      case "stco":
        chunkOffsets.reserveCapacity(min(count, (end - i) / 4))
        for k in 0..<Self.entries(count, from: i + 8, to: end, size: 4) { chunkOffsets.append(Int64(Bytes.u32be(b, i + 8 + 4 * k))) }
      case "co64":
        chunkOffsets.reserveCapacity(min(count, (end - i) / 8))
        for k in 0..<Self.entries(count, from: i + 8, to: end, size: 8) { chunkOffsets.append(Self.u64(b, i + 8 + 8 * k)) }
      case "stsc":
        for k in 0..<Self.entries(count, from: i + 8, to: end, size: 12) {
          let e = i + 8 + 12 * k
          stsc.append((Bytes.u32be(b, e), Bytes.u32be(b, e + 4), Bytes.u32be(b, e + 8)))
        }
      case "stts":
        for k in 0..<Self.entries(count, from: i + 8, to: end, size: 8) {
          stts.append((Bytes.u32be(b, i + 8 + 8 * k), Int64(Bytes.u32be(b, i + 12 + 8 * k))))
        }
      case "ctts":
        for k in 0..<Self.entries(count, from: i + 8, to: end, size: 8) {
          let raw = UInt32(Bytes.u32be(b, i + 12 + 8 * k))
          // Version 1 is signed; version 0 offsets past 2^31 are negative ones written unsigned.
          ctts.append((Bytes.u32be(b, i + 8 + 8 * k), Int32(bitPattern: raw)))
        }
      case "stss":
        var list: [Int] = []
        list.reserveCapacity(min(count, (end - i) / 4))
        for k in 0..<Self.entries(count, from: i + 8, to: end, size: 4) { list.append(Bytes.u32be(b, i + 8 + 4 * k) - 1) }
        syncNumbers = list
      case "sgpd":
        t.roll = Self.rollDistance(b, box.body) ?? t.roll
      default:
        break
      }
    }
    if let pcm = pcmFrames {
      if !t.pcm, let packet = t.framedSound {
        groupPackets(t, frames: pcm.count, packet: packet, chunkOffsets, stsc, delta: stts.first?.delta ?? 1)
      } else {
        groupPcm(t, frames: pcm.count, stszSize: pcm.size, chunkOffsets, stsc, delta: stts.first?.delta ?? 1)
      }
      return
    }
    let n = sizes.count
    guard n > 0, !chunkOffsets.isEmpty, !stsc.isEmpty else { return }
    t.sizes = sizes
    // Decode times.
    t.dts.reserveCapacity(n)
    var time: Int64 = 0
    for run in stts {
      for _ in 0..<max(0, min(run.count, n - t.dts.count)) {
        t.dts.append(time)
        time += run.delta
      }
    }
    let lastDelta = stts.last?.delta ?? 0
    while t.dts.count < n {
      t.dts.append(time)
      time += lastDelta
    }
    t.lastDuration = lastDelta
    // Composition offsets.
    if !ctts.isEmpty {
      t.cts.reserveCapacity(n)
      for run in ctts {
        for _ in 0..<max(0, min(run.count, n - t.cts.count)) { t.cts.append(run.offset) }
      }
      while t.cts.count < n { t.cts.append(0) }
    }
    // Offsets: chunks hold runs of samples (stsc).
    t.offsets.reserveCapacity(n)
    let multiple = t.descriptions.count > 1
    var sample = 0
    for (r, run) in stsc.enumerated() {
      let lastChunk = r + 1 < stsc.count ? stsc[r + 1].first - 1 : chunkOffsets.count
      // A run may name chunks past the offset table (damage): only those that exist are read.
      let last = min(lastChunk, chunkOffsets.count)
      guard run.first >= 1, run.first <= last else { continue }
      guard sample < n else { break }
      for chunk in run.first...last where sample < n {
        var offset = chunkOffsets[chunk - 1]
        for _ in 0..<max(0, min(run.perChunk, n - sample)) {
          t.offsets.append(offset)
          if multiple { t.descIndex.append(UInt8(clamping: max(run.desc - 1, 0))) }
          offset = Bytes.add(offset, Int64(sizes[sample]))
          sample += 1
        }
      }
    }
    let count = t.offsets.count
    t.sizes.removeLast(t.sizes.count - count)
    t.dts.removeLast(t.dts.count - count)
    if !t.cts.isEmpty { t.cts.removeLast(t.cts.count - count) }
    if let syncNumbers {
      t.allSync = false
      t.syncs = syncNumbers.filter { $0 >= 0 && $0 < count }.sorted()
    }
  }

  /// The most samples one track's table may hold (a damaged count can't ask for more memory).
  private static let maxSamples = 16 << 20

  /// The table of a linear PCM track whose samples all have one size: one entry per run of up to
  /// 1024 frames inside a chunk instead of one per frame (hours of PCM stay a small table).
  /// QuickTime writes a sample size of 1 for whole frames: the frame's real size is used then.
  private func groupPcm(_ t: Track, frames: Int, stszSize: Int, _ chunkOffsets: [Int64],
                        _ stsc: [(first: Int, perChunk: Int, desc: Int)], delta: Int64) {
    guard frames > 0, !chunkOffsets.isEmpty, !stsc.isEmpty else { return }
    let described = max(1, t.media.channels) * max(1, (t.media.bitDepth ?? 16) / 8)
    let frameSize = Int64(stszSize == 1 ? described : min(stszSize, 1 << 16))
    var frame = 0
    var lastRun = 1
    for (r, run) in stsc.enumerated() {
      let lastChunk = r + 1 < stsc.count ? stsc[r + 1].first - 1 : chunkOffsets.count
      guard run.first >= 1, run.first <= lastChunk, run.perChunk > 0 else { continue }
      for chunk in run.first...min(lastChunk, chunkOffsets.count) {
        var offset = chunkOffsets[chunk - 1]
        var left = min(run.perChunk, frames - frame)
        while left > 0, t.offsets.count < Self.maxSamples {
          let take = min(left, 1024)
          t.offsets.append(offset)
          t.sizes.append(UInt32(Int64(take) * frameSize))
          t.dts.append(Int64(frame) &* delta)
          offset &+= Int64(take) * frameSize
          frame += take
          left -= take
          lastRun = take
        }
        if frame >= frames || t.offsets.count >= Self.maxSamples { break }
      }
      if frame >= frames || t.offsets.count >= Self.maxSamples { break }
    }
    t.lastDuration = Int64(lastRun) &* delta
  }

  /// Compressed sound whose table counts PCM frames (QuickTime sample size 1): each chunk's frames
  /// cut into packets of the description's frames and bytes (MP3, IMA ADPCM in old movies).
  private func groupPackets(_ t: Track, frames: Int, packet: (frames: Int, bytes: Int), _ chunkOffsets: [Int64],
                            _ stsc: [(first: Int, perChunk: Int, desc: Int)], delta: Int64) {
    guard frames > 0, !chunkOffsets.isEmpty, !stsc.isEmpty else { return }
    // No more packets than the file has bytes for (a damaged table claims billions of frames).
    let most = min(Self.maxSamples, Int(min(source.size / Int64(max(packet.bytes, 1)) + 1, Int64(Self.maxSamples))))
    var frame = 0
    for (r, run) in stsc.enumerated() {
      let lastChunk = r + 1 < stsc.count ? stsc[r + 1].first - 1 : chunkOffsets.count
      guard run.first >= 1, run.first <= lastChunk, run.perChunk > 0 else { continue }
      for chunk in run.first...min(lastChunk, chunkOffsets.count) {
        var offset = chunkOffsets[chunk - 1]
        var left = min(run.perChunk, frames - frame)
        while left > 0, t.offsets.count < most {
          t.offsets.append(offset)
          t.sizes.append(UInt32(packet.bytes))
          t.dts.append(Int64(frame) &* delta)
          offset &+= Int64(packet.bytes)
          frame += min(left, packet.frames)
          left -= min(left, packet.frames)
        }
        if frame >= frames || t.offsets.count >= most { break }
      }
      if frame >= frames || t.offsets.count >= most { break }
    }
    t.lastDuration = Int64(packet.frames) &* delta
  }

  /// The roll distance of an audio `roll` sample group (samples before a seek point to decode).
  private static func rollDistance(_ b: [UInt8], _ body: Range<Int>) -> Int? {
    let i = body.lowerBound
    guard body.count >= 12, fourCC(b, i + 4) == "roll" else { return nil }
    let version = b[i]
    var at = i + 8
    var length = 2
    if version >= 1 {
      length = Bytes.u32be(b, at)
      at += 4
    }
    if version >= 2 { at += 4 }
    guard at + 4 <= body.upperBound, Bytes.u32be(b, at) > 0 else { return nil }
    at += 4
    if version >= 1, length == 0 { at += 4 }
    guard at + 2 <= body.upperBound else { return nil }
    let distance = Int(Int16(bitPattern: UInt16(Bytes.u16be(b, at))))
    return distance < 0 ? -distance : nil
  }

  // MARK: - Sample entries

  private func sampleEntry(_ b: [UInt8], _ entry: Box, _ t: Track) -> MediaTrack {
    var m = MediaTrack()
    m.kind = t.media.kind
    let i = entry.body.lowerBound, end = entry.body.upperBound
    let type = entry.type
    if type == "encv" || type == "enca" { m.unsupportedEncoding = true }
    switch m.kind {
    case .video:
      guard i + 78 <= end else { return m }
      m.width = Bytes.u16be(b, i + 24)
      m.height = Bytes.u16be(b, i + 26)
      videoEntry(type, b, (i + 78)..<end, &m)
    case .audio:
      guard i + 28 <= end else { return m }
      audioEntry(type, b, i..<end, &m, t)
    case .subtitle:
      m.codecId = "S_TEXT/UTF8"
      switch type {
      case "tx3g", "text":
        t.text = .tx3g
        if type == "tx3g", t.tx3gDefaults == nil { t.tx3gDefaults = SubtitleMp4Text.tx3gDefaults(b, body: entry.body) }
      case "wvtt": t.text = .wvtt
      case "stpp": t.text = .ttml
      default: m.codecId = "S_MP4/" + type.trimmingCharacters(in: .whitespaces)
      }
    case .other:
      break
    }
    return m
  }

  private func videoEntry(_ type: String, _ b: [UInt8], _ children: Range<Int>, _ m: inout MediaTrack) {
    let boxes = Self.boxes(b, children)
    func body(_ name: String) -> Data? { boxes.first { $0.type == name }.map { Data(b[$0.body]) } }
    if let codec = Self.videoCodecs[type] {
      m.codecId = codec.codecId
      m.codecPrivate = body(codec == .h264 ? "avcC" : "hvcC")
    } else {
      switch type {
      case "vp09": m.codecId = "V_VP9"
      case "vp08": m.codecId = "V_VP8"
      case "av01":
        m.codecId = "V_AV1"
        m.codecPrivate = body("av1C")
      case "mp4v":
        let (oti, info) = Self.esds(b, boxes)
        switch oti {
        case 0x60...0x65: m.codecId = "V_MPEG2"
        case 0x6A: m.codecId = "V_MPEG1"
        case 0x6C: m.codecId = "V_MJPEG"
        case 0x21: m.codecId = NalCodec.h264.codecId
        default: m.codecId = "V_MPEG4/ISO/ASP"
        }
        m.codecPrivate = info
      case "mjpa", "mjpb", "jpeg", "AVDJ": m.codecId = "V_MJPEG"
      case "mp2v", "m2v1", "mx3p", "mx4p", "mx5p", "mx3n", "mx4n", "mx5n", "xdhd", "xdh2", "xdv1", "xdv2", "xdv3", "xdv4",
           "xdv5", "xdv6", "xdv7", "xdv8", "xdv9", "xdva", "xdvb", "xdvc", "xdvd", "xdve", "xdvf", "xd5a", "xd5b", "xd5c",
           "xd5d", "xd5e", "xd5f", "xd59", "xd54", "xd55", "hdv1", "hdv2", "hdv3", "hdv4", "hdv5", "hdv6", "hdv7", "hdv8",
           "hdv9":
        m.codecId = "V_MPEG2"
      case "mp1v": m.codecId = "V_MPEG1"
      case "apch", "apcn", "apcs", "apco", "ap4h", "ap4x": m.codecId = "V_PRORES"
      case "s263", "h263", "H263": m.codecId = "V_H263" // 3GPP H.263 (d263 holds only the profile / level)
      case "vc-1":
        // VC-1 Advanced profile; dvc1 carries the sequence and entry-point headers.
        m.codecId = "V_VC1"
        m.codecPrivate = body("dvc1")
      default: m.codecId = "V_QUICKTIME/" + type
      }
    }
    for box in boxes {
      let i = box.body.lowerBound
      switch box.type {
      case "colr" where box.body.count >= 10:
        let kind = Self.fourCC(b, i)
        guard kind == "nclx" || kind == "nclc" else { continue }
        m.colour.primaries = Bytes.u16be(b, i + 4)
        m.colour.transfer = Bytes.u16be(b, i + 6)
        m.colour.matrix = Bytes.u16be(b, i + 8)
        if kind == "nclx", box.body.count >= 11 { m.colour.fullRange = b[i + 10] & 0x80 != 0 }
      case "pasp" where box.body.count >= 8:
        let h = Bytes.u32be(b, i), v = Bytes.u32be(b, i + 4)
        if h > 0, v > 0, h != v, m.width > 0 {
          m.displayWidth = Bytes.int((Double(m.width) * Double(h) / Double(v)).rounded())
          m.displayHeight = m.height
        }
      case "mdcv" where box.body.count >= 24:
        m.colour.mastering = VideoStreamSignals.mastering(Array(b[box.body]))
      case "clli" where box.body.count >= 4:
        m.colour.maxCll = Bytes.u16be(b, i)
        m.colour.maxFall = Bytes.u16be(b, i + 2)
      case "dvcC", "dvvC", "dvwC":
        guard box.body.count >= 4, m.codecId == NalCodec.hevc.codecId else { continue }
        let bits = Bytes.u16be(b, i + 2)
        // A dual-layer stream (profile 7, enhancement layer) plays its base layer.
        if bits & 2 == 0 { m.dolbyVision = (box.type == "dvwC" ? "dvvC" : box.type, Data(b[box.body])) }
      case "vpcC" where box.body.count >= 12:
        m.colour.fullRange = b[i + 6] & 1 != 0
        m.colour.primaries = Int(b[i + 7])
        m.colour.transfer = Int(b[i + 8])
        m.colour.matrix = Int(b[i + 9])
      default:
        break
      }
    }
  }

  private func audioEntry(_ type: String, _ b: [UInt8], _ body: Range<Int>, _ m: inout MediaTrack, _ t: Track) {
    let i = body.lowerBound
    let version = Bytes.u16be(b, i + 8)
    m.channels = Bytes.u16be(b, i + 16)
    let sampleBits = Bytes.u16be(b, i + 18)
    m.sampleRate = Double(Bytes.u32be(b, i + 24) >> 16)
    var childStart = i + 28
    var lpcmFlags = 0
    if version == 1, isQuickTime || !Self.boxFits(b, at: i + 28, end: body.upperBound) {
      // The version 1 fields (also in MP4-branded files that kept QuickTime's sound description).
      childStart = i + 44
      let framesPerPacket = Bytes.u32be(b, i + 28), bytesPerFrame = Bytes.u32be(b, i + 36)
      if framesPerPacket > 0, framesPerPacket <= 1 << 16, bytesPerFrame > 0, bytesPerFrame <= 1 << 20 {
        t.framedSound = (framesPerPacket, bytesPerFrame)
      }
    } else if version == 2, i + 64 <= body.upperBound {
      var bits: UInt64 = 0
      for k in 0..<8 { bits = bits << 8 | UInt64(b[i + 32 + k]) }
      m.sampleRate = Double(bitPattern: bits)
      m.channels = Bytes.u32be(b, i + 40)
      m.bitDepth = Bytes.u32be(b, i + 48)
      lpcmFlags = Bytes.u32be(b, i + 52)
      childStart = i + 64
    }
    if m.bitDepth == nil, sampleBits > 0 { m.bitDepth = sampleBits }
    let boxes = childStart < body.upperBound ? Self.boxes(b, childStart..<body.upperBound) : []
    /// A child box, also inside QuickTime's `wave`.
    func box(_ name: String) -> Box? {
      if let found = boxes.first(where: { $0.type == name }) { return found }
      if let wave = boxes.first(where: { $0.type == "wave" }) { return Self.child(b, wave.body, name) }
      return nil
    }
    switch type {
    case "mp4a":
      let (oti, info) = Self.esds(b, boxes + (box("wave").map { Self.boxes(b, $0.body) } ?? []))
      switch oti {
      case 0x69, 0x6B:
        m.codecId = "A_MPEG/L3"
      case 0xA5: m.codecId = "A_AC3"
      case 0xA6: m.codecId = "A_EAC3"
      case 0xA9: m.codecId = "A_DTS"
      case 0xAD:
        m.codecId = "A_OPUS"
        m.codecPrivate = info
      case 0xDD:
        m.codecId = "A_VORBIS"
        m.codecPrivate = info
      default:
        m.codecId = "A_AAC"
        m.codecPrivate = info
      }
    case ".mp3", "ms U", "mp3 ":
      m.codecId = "A_MPEG/L3"
    case "ac-3":
      m.codecId = "A_AC3"
      if let dac3 = box("dac3"), dac3.body.count >= 3 {
        let v = Int(b[dac3.body.lowerBound]) << 16 | Int(b[dac3.body.lowerBound + 1]) << 8 | Int(b[dac3.body.lowerBound + 2])
        let acmod = v >> 11 & 7, lfe = v >> 10 & 1
        m.channels = [2, 1, 2, 3, 3, 4, 4, 5][acmod] + lfe
      }
    case "ec-3":
      m.codecId = "A_EAC3"
    case "dtsc", "dtsh", "dtsl", "dtse":
      m.codecId = "A_DTS"
    case "dtsx", "dtsy":
      m.codecId = "A_DTS/UHD"
      if let udts = box("udts") { m.codecPrivate = Data(b[udts.body]) }
    case "mlpa":
      m.codecId = "A_TRUEHD"
    case "fLaC":
      m.codecId = "A_FLAC"
      if let dfla = box("dfLa"), dfla.body.count > 4 {
        m.codecPrivate = Data("fLaC".utf8) + Data(b[(dfla.body.lowerBound + 4)..<dfla.body.upperBound])
      }
    case "Opus":
      m.codecId = "A_OPUS"
      m.sampleRate = 48000
      if let dops = box("dOps"), dops.body.count >= 11 {
        let d = Array(b[dops.body])
        // dOps is big-endian; OpusHead is little-endian.
        var head = Data("OpusHead".utf8)
        head.append(1)
        head.append(d[1])
        head.append(contentsOf: [d[3], d[2], d[7], d[6], d[5], d[4], d[9], d[8], d[10]])
        if d.count > 11 { head.append(contentsOf: d[11...]) }
        m.codecPrivate = head
        m.channels = Int(d[1])
        // The edit list usually skips the pre-skip already; then the player mustn't drop it again.
        if t.mediaTime == 0 { m.codecDelayNs = Int64(Int(d[2]) << 8 | Int(d[3])) * 1_000_000_000 / 48000 }
      }
    case "alac":
      m.codecId = "A_ALAC"
      if let alac = box("alac") {
        m.codecPrivate = Data(b[(alac.body.lowerBound - 8)..<alac.body.upperBound])
      } else if let wave = boxes.first(where: { $0.type == "wave" }), wave.body.count >= 24,
                [16, 20, 24, 32].contains(Int(b[wave.body.lowerBound + 5])), Bytes.u32be(b, wave.body.lowerBound) > 0 {
        // Some writers put the bare ALAC configuration in `wave`: the box the decoder takes is
        // rebuilt around it.
        m.codecPrivate = Data([0, 0, 0, 36] + Array("alac".utf8) + [0, 0, 0, 0] + b[wave.body.lowerBound..<(wave.body.lowerBound + 24)])
      }
    case "ipcm", "fpcm":
      t.pcm = true
      var little = false
      if let pcmC = box("pcmC"), pcmC.body.count >= 6 {
        little = b[pcmC.body.lowerBound + 4] & 1 != 0
        m.bitDepth = Int(b[pcmC.body.lowerBound + 5])
      }
      m.codecId = type == "fpcm" ? (little ? "A_PCM/FLOAT/IEEE" : "A_PCM/FLOAT/IEEE/BE") : (little ? "A_PCM/INT/LIT" : "A_PCM/INT/BIG")
    case "lpcm":
      t.pcm = true
      let float = lpcmFlags & 1 != 0, big = lpcmFlags & 2 != 0
      m.codecId = float ? (big ? "A_PCM/FLOAT/IEEE/BE" : "A_PCM/FLOAT/IEEE") : (big ? "A_PCM/INT/BIG" : "A_PCM/INT/LIT")
    case "sowt", "twos", "in24", "in32", "raw ", "fl32", "fl64", "NONE":
      t.pcm = true
      // `enda` (inside wave) turns in24 / in32 / fl32 little-endian.
      let little = type == "sowt" || type == "raw " || (box("enda").map { $0.body.count >= 2 && b[$0.body.lowerBound + 1] & 1 != 0 } ?? false)
      switch type {
      case "in24": m.bitDepth = 24
      case "in32", "fl32": m.bitDepth = 32
      case "fl64": m.bitDepth = 64
      case "raw ": m.bitDepth = 8
      default: m.bitDepth = m.bitDepth ?? 16
      }
      let float = type.hasPrefix("fl")
      m.codecId = float ? (little ? "A_PCM/FLOAT/IEEE" : "A_PCM/FLOAT/IEEE/BE") : (little ? "A_PCM/INT/LIT" : "A_PCM/INT/BIG")
    case "alaw", "ulaw":
      t.pcm = true
      m.bitDepth = 8
      m.codecId = type == "alaw" ? "A_PCM/ALAW" : "A_PCM/MULAW"
    case "samr", "sawb":
      // 3GPP AMR (damr: vendor, mode set, frames per sample); each sample holds storage-format
      // frames, a TOC byte each.
      m.codecId = type == "samr" ? "A_AMR/NB" : "A_AMR/WB"
      m.sampleRate = type == "samr" ? 8000 : 16000
      m.channels = 1
    case "msVo":
      // Vorbis in a QuickTime sound description: `glbl` holds the three headers, Xiph-laced.
      m.codecId = "A_VORBIS"
      if let glbl = box("glbl") { m.codecPrivate = Data(b[glbl.body]) }
    case "wma ", "owma":
      // Smooth Streaming / PIFF Windows Media Audio: `wfex` holds the WAVEFORMATEX.
      if let wfex = box("wfex"), let (wave, _) = RiffFormats.audio(Data(b[wfex.body])) {
        m.codecId = wave.codecId
        m.codecPrivate = wave.codecPrivate
        m.sampleRate = wave.sampleRate
        m.channels = wave.channels
        m.bitDepth = wave.bitDepth
      } else {
        m.codecId = "A_QUICKTIME/" + type
      }
    case "sevc", "sqcp", "ssmv", "secb":
      // 3GPP2 speech: EVRC, QCELP 13k, SMV, EVRC-B.
      m.codecId = ["sevc": "A_EVRC", "sqcp": "A_QCELP", "ssmv": "A_SMV", "secb": "A_EVRC/B"][type] ?? "A_QUICKTIME/" + type
      m.sampleRate = 8000
      m.channels = 1
    default:
      m.codecId = "A_QUICKTIME/" + type
    }
  }

  /// The object type indication and decoder specific info of an `esds` among [boxes].
  private static func esds(_ b: [UInt8], _ boxes: [Box]) -> (Int, Data?) {
    guard let esds = boxes.first(where: { $0.type == "esds" }), esds.body.count > 4 else { return (0, nil) }
    var i = esds.body.lowerBound + 4
    let end = esds.body.upperBound
    func descriptor() -> (tag: UInt8, size: Int)? {
      guard i < end else { return nil }
      let tag = b[i]
      i += 1
      var size = 0
      for _ in 0..<4 {
        guard i < end else { return nil }
        let byte = b[i]
        i += 1
        size = size << 7 | Int(byte & 0x7F)
        if byte & 0x80 == 0 { break }
      }
      return (tag, size)
    }
    guard let es = descriptor(), es.tag == 3, i + 3 <= end else { return (0, nil) }
    let flags = b[i + 2]
    i += 3
    if flags & 0x80 != 0 { i += 2 }
    if flags & 0x40 != 0, i < end { i += 1 + Int(b[i]) }
    if flags & 0x20 != 0 { i += 2 }
    guard let config = descriptor(), config.tag == 4, i + 13 <= end else { return (0, nil) }
    let oti = Int(b[i])
    let configEnd = min(i + config.size, end)
    i += 13
    guard i < configEnd, let info = descriptor(), info.tag == 5, i + info.size <= end else { return (oti, nil) }
    return (oti, Data(b[i..<(i + info.size)]))
  }

  // MARK: - First samples

  /// What the first samples tell: the rate and channels of DTS, AC-3, MPEG audio and TrueHD as the
  /// other readers find them, parameter sets an avc3 / hev1 record lacks, and HDR SEI / Dolby
  /// Vision of the first keyframe.
  private func finishTrack(_ t: Track) {
    guard t.count > 0 else { return }
    func sample(_ k: Int, limit: Int = 1 << 20) -> Data? {
      guard k < t.count else { return nil }
      return source.read(t.offsets[k], min(Int(t.sizes[k]), limit))
    }
    var m = t.media
    switch m.codecId {
    case "A_DTS", "A_AC3", "A_EAC3", "A_MPEG/L3":
      let kind: AudioFrameKind = m.codecId == "A_DTS" ? .dts : (m.codecId == "A_MPEG/L3" ? .mpeg : .ac3)
      if let data = sample(0) {
        data.withUnsafeBytes { raw in
          guard case .frame(let h) = AudioFrameParser.header(kind, raw, 0) else { return }
          m.sampleRate = h.sampleRate
          m.channels = h.channels
          if kind == .mpeg { m.codecId = h.codecId }
        }
      }
    case "A_TRUEHD":
      for k in 0..<min(t.count, 64) {
        guard let data = sample(k, limit: 64), let major = TrueHdMajorSync.parse(data, at: 4) else { continue }
        m.sampleRate = Double(major.sampleRate)
        m.channels = min(major.bestSpeakers.count, 8)
        break
      }
    case NalCodec.h264.codecId, NalCodec.hevc.codecId:
      let codec: NalCodec = m.codecId == NalCodec.h264.codecId ? .h264 : .hevc
      let keyframe = t.allSync ? 0 : (t.syncs.first ?? 0)
      guard let data = sample(keyframe, limit: 4 << 20) else { break }
      let lengthSize = m.codecPrivate.map { VideoFrames.lengthSize($0, codec: codec) } ?? 4
      if m.codecPrivate.map({ ConfigRecords.parameterSets($0, codec: codec).isEmpty }) ?? true {
        // avc3 / hev1 without parameter sets in the record: the keyframe carries them.
        var sets = VideoParameterSets(codec: codec)
        data.withUnsafeBytes { _ = sets.collect($0, AnnexB.lengthPrefixedUnits($0, lengthSize: lengthSize)) }
        if var record = sets.record() {
          let at = codec == .h264 ? 4 : 21
          record[at] = record[at] & 0xFC | UInt8(lengthSize - 1)
          m.codecPrivate = record
          sets.info?.apply(to: &m)
        }
      }
      if let record = m.codecPrivate, m.colour.primaries == nil, let info = VideoSequenceInfo.firstSps(inRecord: record, codec: codec) {
        var shaped = m
        info.apply(to: &shaped)
        m.colour = shaped.colour
        if m.displayWidth == nil { (m.displayWidth, m.displayHeight) = (shaped.displayWidth, shaped.displayHeight) }
      }
      var signals = VideoStreamSignals()
      signals.scan(frame: data, lengthSize: lengthSize, codec: codec, keyframe: true)
      signals.apply(to: &m)
    default:
      break
    }
    if m.kind == .video, m.defaultDurationNs == nil, t.count > 1 {
      // The most common sample duration.
      var counts: [Int64: Int] = [:]
      for k in 0..<min(t.count - 1, 500) { counts[t.dts[k + 1] - t.dts[k], default: 0] += 1 }
      if let (delta, _) = counts.max(by: { $0.value < $1.value }), delta > 0 { m.defaultDurationNs = t.ns(delta) }
    }
    t.media = m
    if !t.descriptions.isEmpty { t.descriptions[0] = m }
  }

  // MARK: - Reading

  func nextPacket() -> MediaPacket? {
    while true {
      if pendingHead < pending.count {
        let p = pending[pendingHead]
        pendingHead += 1
        return p
      }
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      var best: Track?
      var bestOffset = Int64.max
      for t in reading where t.next < t.count && t.offsets[t.next] < bestOffset && trackFilter?.contains(t.id) != false {
        best = t
        bestOffset = t.offsets[t.next]
      }
      guard let t = best else {
        guard fragmented, loadFragment() else { return nil }
        continue
      }
      read(t)
    }
  }

  /// The next sample (or run of PCM frames) of [t] into [pending].
  private func read(_ t: Track) {
    let i = t.next
    var count = 1
    var size = Int64(t.sizes[i])
    if t.pcm {
      while i + count < t.count, count < 4096, size < 32768, t.offsets[i + count] == t.offsets[i] + size {
        size += Int64(t.sizes[i + count])
        count += 1
      }
    }
    t.next += count
    if fragmented, skipAfterSeek(t, i) { return }
    guard size > 0, size < 256 << 20, let data = source.read(t.offsets[i], Int(size)) else { return }
    var duration: Int64 = 0
    for k in i..<(i + count) { duration += t.duration(k) }
    let pts = t.ptsNs(i)
    let durationNs = t.ns(duration)
    var format: MediaTrack?
    if !t.descIndex.isEmpty, i < t.descIndex.count {
      let d = Int(t.descIndex[i])
      if d != t.lastDesc, d < t.descriptions.count {
        t.lastDesc = d
        format = t.descriptions[d]
      }
    }
    if let text = t.text {
      for (start, end, line) in Self.text(data, text, startNs: pts, endNs: pts + durationNs, tx3g: t.tx3gDefaults) where !line.isEmpty {
        pending.append(MediaPacket(track: t.id, ptsNs: start, durationNs: end - start, keyframe: true, data: Data(line.utf8)))
      }
      return
    }
    var key = t.isSync(i)
    // VC-1 in Smooth Streaming files marks every sample a sync sample: a random access point is a
    // sample that carries an entry point (or sequence) header.
    if key, t.allSync, t.media.codecId == "V_VC1" { key = Self.vc1RandomAccess(data) }
    var packet = MediaPacket(track: t.id, ptsNs: pts, durationNs: durationNs, keyframe: key, data: data,
                             dtsNs: t.dtsNs(i), format: format)
    if i < t.decodeOnly.count { packet.decodeOnly = t.decodeOnly[i] }
    if let kept = t.keptNs[i] { packet.statedDuration = (kept, 0) }
    pending.append(packet)
  }

  /// After a fragmented seek: whether sample [i] of [t] comes before where playback resumes.
  private func skipAfterSeek(_ t: Track, _ i: Int) -> Bool {
    if t.media.kind == .video, t.media.isDefault {
      if let floor = seekVideoOffset, t.offsets[i] < floor { return true }
      if awaitVideoSync {
        guard t.isSync(i) else { return true }
        awaitVideoSync = false
      }
      return false
    }
    if let floor = seekOthersNs { return t.dtsNs(i) < floor }
    return false
  }

  // MARK: - Timed text

  /// The lines a text sample shows: (start, end, text as SRT-style text with ASS tags; see
  /// SubtitleMp4Text and SubtitleTtml).
  private static func text(_ data: Data, _ format: TextFormat, startNs: Int64, endNs: Int64,
                           tx3g: SubtitleMp4Text.Tx3gDefaults?) -> [(Int64, Int64, String)] {
    let b = [UInt8](data)
    switch format {
    case .tx3g:
      let text = SubtitleMp4Text.tx3g(b, defaults: tx3g)
      return text.isEmpty ? [] : [(startNs, endNs, text)]
    case .wvtt:
      // One packet per cue: cues of one sample may sit in different places.
      return SubtitleMp4Text.wvtt(b).map { (startNs, endNs, $0) }
    case .ttml:
      return Ttml.paragraphs(String(decoding: b, as: UTF8.self), sampleStartNs: startNs, sampleEndNs: endNs)
    }
  }

  // MARK: - Fragments

  /// Reads the next `moof` from [nextBox] into the tracks' sample arrays; false at the end.
  private func loadFragment() -> Bool {
    var at = nextBox
    var hops = 0
    while at + 8 <= source.size, hops < 10_000, let h = boxHeader(at) {
      hops += 1
      if h.type == "moof" {
        guard h.size < 64 << 20, let data = source.read(at, Int(h.size)) else { return false }
        for t in reading { t.clearSamples() }
        _ = parseFragment([UInt8](data), start: at, fill: true)
        nextBox = at + h.size
        return true
      }
      at += h.size
    }
    nextBox = source.size
    return false
  }

  /// One `moof` starting at file offset [start]: with [fill] its samples go into the tracks'
  /// arrays; either way each track's decode time span (start, end) is returned.
  private func parseFragment(_ b: [UInt8], start: Int64, fill: Bool) -> [Int: (Int64, Int64)] {
    var spans: [Int: (Int64, Int64)] = [:]
    let moof = Self.boxes(b, 0..<b.count).first { $0.type == "moof" }?.body ?? 0..<0
    var previousDataEnd = start
    for (index, traf) in Self.boxes(b, moof).filter({ $0.type == "traf" }).enumerated() {
      guard let tfhd = Self.child(b, traf.body, "tfhd"), tfhd.body.count >= 8 else { continue }
      let h = tfhd.body.lowerBound
      let flags = Bytes.u32be(b, h) & 0xFF_FFFF
      // The optional fields the flags announce must be inside the box.
      let fields = (flags & 0x01 != 0 ? 8 : 0) + [0x02, 0x08, 0x10, 0x20].reduce(0) { $0 + (flags & $1 != 0 ? 4 : 0) }
      guard 8 + fields <= tfhd.body.count else { continue }
      guard let t = all.first(where: { $0.id == Bytes.u32be(b, h + 4) }) else { continue }
      let keep = fill && reading.contains { $0 === t }
      var at = h + 8
      var base: Int64 = flags & 0x20000 != 0 || index == 0 ? start : previousDataEnd
      if flags & 0x01 != 0 {
        base = Self.u64(b, at)
        at += 8
      }
      if flags & 0x02 != 0 { at += 4 }
      var defaultDuration = t.defaultDuration, defaultSize = t.defaultSize, defaultFlags = t.defaultFlags
      if flags & 0x08 != 0 {
        defaultDuration = UInt32(Bytes.u32be(b, at))
        at += 4
      }
      if flags & 0x10 != 0 {
        defaultSize = UInt32(Bytes.u32be(b, at))
        at += 4
      }
      if flags & 0x20 != 0 { defaultFlags = UInt32(Bytes.u32be(b, at)) }
      var decode = t.decodeEnd
      if let tfdt = Self.child(b, traf.body, "tfdt"), tfdt.body.count >= 8 {
        let v = b[tfdt.body.lowerBound]
        decode = v == 1 ? Self.u64(b, tfdt.body.lowerBound + 4) : Int64(Bytes.u32be(b, tfdt.body.lowerBound + 4))
      }
      let firstDecode = decode
      var dataOffset = base
      for trun in Self.boxes(b, traf.body) where trun.type == "trun" {
        let r = trun.body.lowerBound
        guard trun.body.count >= 8 else { continue }
        let rf = Bytes.u32be(b, r) & 0xFF_FFFF
        var p = r + 8
        guard p + (rf & 0x001 != 0 ? 4 : 0) + (rf & 0x004 != 0 ? 4 : 0) <= trun.body.upperBound else { continue }
        if rf & 0x001 != 0 {
          dataOffset = base + Int64(Int32(bitPattern: UInt32(Bytes.u32be(b, p))))
          p += 4
        }
        var firstFlags: UInt32?
        if rf & 0x004 != 0 {
          firstFlags = UInt32(Bytes.u32be(b, p))
          p += 4
        }
        let entry = (rf & 0x100 != 0 ? 4 : 0) + (rf & 0x200 != 0 ? 4 : 0) + (rf & 0x400 != 0 ? 4 : 0) + (rf & 0x800 != 0 ? 4 : 0)
        // Samples with no per-sample fields take no bytes: a damaged count is capped instead.
        let stated = Bytes.u32be(b, r + 4)
        let count = entry == 0 ? min(stated, 1 << 20) : Self.entries(stated, from: p, to: trun.body.upperBound, size: entry)
        for k in 0..<count {
          var duration = defaultDuration, size = defaultSize, sampleFlags = k == 0 ? (firstFlags ?? defaultFlags) : defaultFlags
          var composition: Int32 = 0
          if rf & 0x100 != 0 {
            duration = UInt32(Bytes.u32be(b, p))
            p += 4
          }
          if rf & 0x200 != 0 {
            size = UInt32(Bytes.u32be(b, p))
            p += 4
          }
          if rf & 0x400 != 0 {
            sampleFlags = UInt32(Bytes.u32be(b, p))
            if k == 0, let firstFlags { sampleFlags = firstFlags }
            p += 4
          }
          if rf & 0x800 != 0 {
            // Version 1 is signed; version 0 offsets past 2^31 are negative ones written unsigned.
            composition = Int32(bitPattern: UInt32(Bytes.u32be(b, p)))
            p += 4
          }
          if keep {
            if sampleFlags & 0x10000 != 0 {
              t.allSync = false
            } else {
              t.syncs.append(t.offsets.count)
            }
            t.offsets.append(dataOffset)
            t.sizes.append(size)
            t.dts.append(decode)
            t.cts.append(composition)
            t.lastDuration = Int64(duration)
          }
          dataOffset = Bytes.add(dataOffset, Int64(size))
          decode = Bytes.add(decode, Int64(duration))
        }
      }
      previousDataEnd = dataOffset
      if keep { t.decodeEnd = decode }
      spans[t.id] = (firstDecode, decode)
    }
    if fill {
      for t in reading where t.allSync { t.syncs.removeAll() }
    }
    return spans
  }

  /// Where fragments start and their times: `sidx` (read with the top level), else `mfra` / `tfra`
  /// at the end, else one walk over the fragments' `moof` boxes.
  private func buildFragmentIndex() {
    let main = reading.first { $0.media.kind == .video } ?? reading.first
    if fragmentIndex.isEmpty, let main { readMfra(main) }
    if fragmentIndex.isEmpty, let main {
      var at = firstFragment
      var hops = 0
      while at + 8 <= source.size, hops < 200_000, let h = boxHeader(at) {
        hops += 1
        if h.type == "moof", h.size < 64 << 20, let data = source.read(at, Int(h.size)) {
          if let span = parseFragment([UInt8](data), start: at, fill: false)[main.id] {
            fragmentIndex.append((at, main.timelineNs(span.0)))
            durationNs = max(durationNs, main.timelineNs(span.1))
          }
        }
        at += h.size
      }
    }
    fragmentIndex.sort { $0.ns < $1.ns }
    // No length in the header or index: where the last fragment ends.
    if durationNs == 0, let main, let last = fragmentIndex.last, let h = boxHeader(last.offset), h.type == "moof",
       h.size < 64 << 20, let data = source.read(last.offset, Int(h.size)),
       let span = parseFragment([UInt8](data), start: last.offset, fill: false)[main.id] {
      durationNs = main.timelineNs(span.1)
    }
  }

  private func readSidx(_ b: [UInt8], boxEnd: Int64, depth: Int) {
    guard b.count >= 32, depth < 4 else { return }
    let v = b[8]
    let timescale = Int64(max(Bytes.u32be(b, 16), 1))
    var i = 20
    let earliest = v == 0 ? Int64(Bytes.u32be(b, i)) : Self.u64(b, i)
    i += v == 0 ? 4 : 8
    let firstOffset = v == 0 ? Int64(Bytes.u32be(b, i)) : Self.u64(b, i)
    i += v == 0 ? 4 : 8
    guard i + 4 <= b.count else { return }
    let count = Bytes.u16be(b, i + 2)
    i += 4
    var offset = Bytes.add(boxEnd, firstOffset)
    var time = earliest
    for _ in 0..<count {
      guard i + 12 <= b.count else { return }
      let ref = Bytes.u32be(b, i)
      let size = Int64(ref & 0x7FFF_FFFF)
      let duration = Int64(Bytes.u32be(b, i + 4))
      if ref & 0x8000_0000 != 0 {
        // Another sidx: its subsegments.
        if size < 16 << 20, let data = source.read(offset, Int(size)) { readSidx([UInt8](data), boxEnd: offset + size, depth: depth + 1) }
      } else {
        fragmentIndex.append((offset, Bytes.mul(time, 1_000_000_000) / timescale))
      }
      offset += size
      time += duration
      i += 12
    }
    durationNs = max(durationNs, Bytes.mul(time, 1_000_000_000) / timescale)
  }

  private func readMfra(_ main: Track) {
    guard source.size > 16, let tail = source.read(source.size - 16, 16) else { return }
    let mfro = [UInt8](tail)
    guard Self.fourCC(mfro, 4) == "mfro" else { return }
    let size = Int64(Bytes.u32be(mfro, 12))
    guard size > 16, size < 64 << 20, size <= source.size, let data = source.read(source.size - size, Int(size)) else { return }
    let b = [UInt8](data)
    guard let mfra = Self.boxes(b, 0..<b.count).first(where: { $0.type == "mfra" }) else { return }
    for tfra in Self.boxes(b, mfra.body) where tfra.type == "tfra" {
      let i = tfra.body.lowerBound
      guard tfra.body.count >= 16, Bytes.u32be(b, i + 4) == main.id else { continue }
      let v = b[i]
      let lengths = Bytes.u32be(b, i + 8)
      let extra = ((lengths >> 4) & 3) + 1 + ((lengths >> 2) & 3) + 1 + (lengths & 3) + 1
      let count = Bytes.u32be(b, i + 12)
      var at = i + 16
      let entry = (v == 1 ? 16 : 8) + extra
      for _ in 0..<count {
        guard at + entry <= tfra.body.upperBound else { break }
        let time = v == 1 ? Self.u64(b, at) : Int64(Bytes.u32be(b, at))
        let offset = v == 1 ? Self.u64(b, at + 8) : Int64(Bytes.u32be(b, at + 4))
        fragmentIndex.append((offset, main.timelineNs(time)))
        at += entry
      }
    }
  }

  // MARK: - Seeking

  func seek(toNs ns: Int64, videoTrack: Int?) {
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    let anchor = reading.first { $0.id == videoTrack } ?? reading.first { $0.media.kind == .video && $0.media.isDefault }
      ?? reading.first { $0.media.kind == .audio }
    if fragmented {
      seekFragmented(ns, anchor: anchor)
      return
    }
    guard ns > 0, let anchor, anchor.count > 0 else {
      for t in reading { t.next = 0 }
      return
    }
    let target = anchor.units(max(0, ns - anchor.emptyNs)) + anchor.mediaTime
    var index = max(0, anchor.lastSample(atOrBefore: target))
    index = anchor.syncAtOrBefore(index)
    if anchor.media.kind == .audio { index = max(0, index - anchor.roll) }
    anchor.next = index
    let fromNs = anchor.dtsNs(index) - (anchor.media.kind == .video ? 500_000_000 : 0)
    for t in reading where t !== anchor {
      let at = t.units(max(0, fromNs - t.emptyNs)) + t.mediaTime
      t.next = max(0, t.lastSample(atOrBefore: at) - t.roll)
    }
  }

  private func seekFragmented(_ ns: Int64, anchor: Track?) {
    seekVideoOffset = nil
    seekOthersNs = nil
    awaitVideoSync = anchor?.media.kind == .video
    let beforeFragments = fragmentIndex.first.map { ns < $0.ns } ?? true
    guard ns > 0, !fragmentIndex.isEmpty, !(beforeFragments && reading.contains { $0.movieTable != nil }) else {
      nextBox = firstFragment
      for t in reading {
        t.clearSamples()
        if !t.restoreMovieTable() { t.decodeEnd = 0 }
      }
      return
    }
    let k = fragmentIndex.lastIndex { $0.ns <= ns } ?? 0
    // From the fragment before (another track's fragment may sit just before this one), the
    // anchor's samples before fragment k and the others' from half a second before it skipped.
    nextBox = fragmentIndex[max(0, k - 1)].offset
    seekVideoOffset = fragmentIndex[k].offset
    seekOthersNs = fragmentIndex[k].ns - 500_000_000
    for t in reading { t.clearSamples() }
  }
}

/// Where a plain file's sample descriptions change (a new video or audio configuration from that
/// sample on), as configuration periods starting at video sync samples, for the AirPlay packager.
extension Mp4Demuxer: MediaFormatChangeIndex {
  func formatChanges(videoTrack: Int, audioTracks: [Int]) -> [NativeHlsPeriodStart] {
    guard !fragmented, let v = all.first(where: { $0.id == videoTrack }), v.count > 0 else { return [] }
    /// The first sync sample of the video at or after [ns], as a time.
    func keyframe(atOrAfter ns: Int64) -> Int64? {
      var best: Int64?
      for i in 0..<v.count where v.isSync(i) {
        let t = v.ptsNs(i)
        if t >= ns, best.map({ t < $0 }) ?? true { best = t }
      }
      return best
    }
    var starts: [Int64: NativeHlsPeriodStart] = [:]
    func changes(_ t: Track, _ body: (Int64, MediaTrack) -> Void) {
      guard !t.descIndex.isEmpty else { return }
      var last = Int(t.descIndex[0])
      for i in 1..<min(t.descIndex.count, t.count) {
        let d = Int(t.descIndex[i])
        if d != last, d < t.descriptions.count { body(t.ptsNs(i), t.descriptions[d]) }
        last = d
      }
    }
    changes(v) { ns, track in
      guard let at = keyframe(atOrAfter: ns) else { return }
      starts[at, default: NativeHlsPeriodStart(ns: at, video: nil, audio: [:])].video = track
    }
    for number in audioTracks {
      guard let a = all.first(where: { $0.id == number }) else { continue }
      changes(a) { ns, track in
        guard let at = keyframe(atOrAfter: ns) else { return }
        starts[at, default: NativeHlsPeriodStart(ns: at, video: nil, audio: [:])].audio[number] = track
      }
    }
    return starts.values.filter { $0.ns > 0 }.sorted { $0.ns < $1.ns }
  }
}

/// A subtitle index pass reads only the tracks it wants (the others' samples are never read).
extension Mp4Demuxer: MediaTrackFiltering {}

/// The sync samples of a plain (unfragmented) file's sample table, for the AirPlay packager's VOD
/// playlists; a fragmented file's fragments are only known once read (the packager scans it).
extension Mp4Demuxer: MediaKeyframeIndex {
  func keyframeTimesNs(track: Int) -> [Int64] {
    guard !fragmented, let t = all.first(where: { $0.id == track }), t.media.kind == .video, t.count > 0 else { return [] }
    let indices = t.allSync ? Array(0..<t.count) : t.syncs.filter { $0 < t.count }
    var out = indices.map { t.ptsNs($0) }.filter { $0 >= 0 }
    out.sort()
    var unique: [Int64] = []
    unique.reserveCapacity(out.count)
    for ns in out where unique.last != ns { unique.append(ns) }
    return unique
  }
}

/// Paragraphs of a TTML document (ISO/IEC 14496-30 `stpp` samples), styled and placed, timed by
/// their begin / end when they carry them, else by the sample (SubtitleTtml).
enum Ttml {
  static func paragraphs(_ xml: String, sampleStartNs: Int64, sampleEndNs: Int64) -> [(Int64, Int64, String)] {
    SubtitleTtml.sample(xml, sampleStartNs: sampleStartNs, sampleEndNs: sampleEndNs)
  }
}
