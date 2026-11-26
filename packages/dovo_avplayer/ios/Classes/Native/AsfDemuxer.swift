// OWNER: NAT-07
//
// Dovo's own ASF reader for `.wmv`, `.wma` and `.asf` (docs/v1.2/player/NATIVE_ENGINE.md, step 5a),
// from the Advanced Systems Format specification:
//
// - Header object: File Properties (packet size, play duration, preroll), Stream Properties
//   (WAVEFORMATEX audio, BITMAPINFOHEADER video; RiffFormats reads both), and inside the Header
//   Extension the Extended Stream Properties (frame length, language, streams declared only there)
//   and the Language List.
// - Data object: fixed-size packets with their error correction data and payload parsing
//   information; single and multiple payloads, compressed payloads (several small objects in one),
//   and media objects split over payloads, put back together per stream.
// - Times: each media object's presentation time in milliseconds, less the preroll. H.264 / HEVC
//   whose object times turn out to be decode times (they rise while the picture order counts fall)
//   get presentation times from the order counts (PresentationReorder): a frame shows at the time
//   of the frame decoded at its display index.
// - Video: HDR SEI messages and Dolby Vision RPUs of the first frames fill the track's colour; a
//   new sequence parameter set mid-stream (another resolution) brings a new format with its packet.
// - Seeking: the Simple Index object when the file has one, else a bisection on the packets' send
//   times and a short forward scan for the last keyframe at or before the target.
//
// WMA (7/8, Pro, Lossless, Voice) goes to Dovo's own decoders as an A_MS/ACM track; WMV / VC-1 is
// parsed but not decoded yet, so the probe leaves those files to libmpv; H.264 in ASF plays.
// Nothing is logged (rule 30).

import Foundation

final class AsfDemuxer: MediaReader {
  let container = MediaContainer.asf
  private(set) var tracks: [MediaTrack] = []
  private(set) var durationNs: Int64 = 0

  /// GUID bytes as they appear in the file (the first three fields little-endian).
  static func guid(_ text: String) -> [UInt8] {
    let hex = text.replacingOccurrences(of: "-", with: "")
    var bytes: [UInt8] = []
    var i = hex.startIndex
    while i < hex.endIndex {
      let next = hex.index(i, offsetBy: 2)
      bytes.append(UInt8(hex[i..<next], radix: 16) ?? 0)
      i = next
    }
    guard bytes.count == 16 else { return bytes }
    return [bytes[3], bytes[2], bytes[1], bytes[0], bytes[5], bytes[4], bytes[7], bytes[6]] + bytes[8...]
  }

  static let headerGuid = guid("75B22630-668E-11CF-A6D9-00AA0062CE6C")
  private static let dataGuid = guid("75B22636-668E-11CF-A6D9-00AA0062CE6C")
  private static let filePropertiesGuid = guid("8CABDCA1-A947-11CF-8EE4-00C00C205365")
  private static let streamPropertiesGuid = guid("B7DC0791-A9B7-11CF-8EE6-00C00C205365")
  private static let headerExtensionGuid = guid("5FBF03B5-A92E-11CF-8EE3-00C00C205365")
  private static let extendedStreamGuid = guid("14E6A5CB-C672-4332-8399-A96952065B5A")
  private static let languageListGuid = guid("7C4346A9-EFE0-4BFC-B229-393EDE415C85")
  private static let simpleIndexGuid = guid("33000890-E5B1-11CF-89F4-00A0C90349CB")
  private static let audioMediaGuid = guid("F8699E40-5B4D-11CF-A8FD-00805F5C442B")
  private static let videoMediaGuid = guid("BC19EFC0-5B4D-11CF-A8FD-00805F5C442B")
  /// Content encryption (Windows Media DRM, version 1 and the extended one): payloads are
  /// encrypted, so decoding them gives noise.
  private static let encryptionGuids = [guid("2211B3FB-BD23-11D2-B4B7-00A0C955FC6E"),
                                        guid("298AE614-2622-4C17-B935-DAE07EE9289C")]
  private var encrypted = false
  /// DVR-MS streams: a DirectShow media type (DirectShowFormats).
  private static let binaryMediaGuid = guid("3AFB65E2-47EF-40F2-AC2C-70A90D71D343")

  private final class Stream {
    let number: Int
    var track = MediaTrack()
    var video: RiffVideo?
    var splitter: AudioFrameSplitter?
    // The media object being put together.
    var object: [UInt8] = []
    var objectNumber = -1
    var objectSize = 0
    var objectTimeMs: Int64 = 0
    var objectKey = false
    var collecting = false
    // H.264 / HEVC whose object times are decode times: presentation order from the order counts.
    var counter: PictureOrderCounter?
    var reorder: PresentationReorder?
    var held: [(data: Data, keyframe: Bool, format: MediaTrack?)] = []
    /// Object times (ns) by decode index, the last [timeSlots] of them.
    var times = [Int64](repeating: 0, count: Stream.timeSlots)
    var decoded: Int64 = 0
    var awaitKeyframe = false
    /// A configuration change waiting for the next packet.
    var format: MediaTrack?
    // The open-time probe of the first objects.
    var probe: (counter: PictureOrderCounter, pocs: [Int], timesMs: [Int64], signals: VideoStreamSignals)?

    static let timeSlots = 128

    init(number: Int) { self.number = number }

    func reset() {
      object.removeAll(keepingCapacity: true)
      collecting = false
      splitter?.reset()
      counter?.forget()
      reorder?.reset()
      held.removeAll(keepingCapacity: true)
      decoded = 0
      awaitKeyframe = reorder != nil
    }

    /// The presentation time of display index [d]: the time of the frame decoded at that index, or
    /// counted on from the last one for frames shown later than the last decoded.
    func time(display d: Int64) -> Int64 {
      let last = decoded - 1
      if d <= last, last - d < Int64(Stream.timeSlots), d >= 0 { return times[Int(d % Int64(Stream.timeSlots))] }
      let frame = track.defaultDurationNs ?? 41_708_333
      let lastTime = last >= 0 ? times[Int(last % Int64(Stream.timeSlots))] : 0
      return lastTime + (d - last) * frame
    }
  }

  private let cursor: SourceCursor
  private var streams: [Int: Stream] = [:]
  private var languages: [String] = []
  private var frameNs: [Int: Int64] = [:]
  private var languageIndexes: [Int: Int] = [:]
  private var packetSize = 0
  private var prerollMs: Int64 = 0
  private var dataStart: Int64 = 0
  private var packetCount: Int64 = 0
  private var nextPacketIndex: Int64 = 0
  private var simpleIndex: (intervalNs: Int64, packets: [UInt32])?
  private var pending: [MediaPacket] = []
  private var pendingHead = 0
  private var flushed = false

  init?(source: MediaByteSource) {
    cursor = SourceCursor(source)
    guard let header = cursor.read(30), Array(header.prefix(16)) == Self.headerGuid else { return nil }
    let headerEnd = Bytes.i64le(header, 16)
    guard headerEnd > 30, headerEnd < cursor.size else { return nil }
    readObjects(from: 30, to: headerEnd)
    readTopLevel(from: headerEnd)
    guard packetSize > 0, dataStart > 0 else { return nil }
    for s in streams.values {
      if encrypted { s.track.unsupportedEncoding = true }
      if let index = languageIndexes[s.number], index < languages.count, !languages[index].isEmpty {
        s.track.language = languages[index]
      }
      if s.track.kind == .video, let frame = frameNs[s.number], s.track.defaultDurationNs == nil {
        s.track.defaultDurationNs = frame
      }
    }
    findParameterSets()
    let ordered = streams.values.sorted { $0.number < $1.number }
    var audioSeen = false, videoSeen = false
    for s in ordered {
      s.track.number = s.number
      if s.track.kind == .audio {
        s.track.isDefault = !audioSeen
        audioSeen = true
      } else if s.track.kind == .video {
        s.track.isDefault = !videoSeen
        videoSeen = true
      }
    }
    tracks = ordered.map(\.track).filter { $0.kind != .other }
    guard !tracks.isEmpty else { return nil }
    restart()
  }

  // MARK: - Header

  /// The objects in [start, end): File and Stream Properties, the Header Extension.
  private func readObjects(from start: Int64, to end: Int64) {
    var at = start
    while at + 24 <= end, let head = cursor.source.read(at, 24) {
      let id = Array(head.prefix(16))
      let size = Bytes.i64le(head, 16)
      guard size >= 24, size <= end - at, let body = cursor.source.read(at + 24, Int(size - 24)) else { break }
      switch id {
      case Self.filePropertiesGuid where body.count >= 80:
        let playDuration = Bytes.i64le(body, 40) // 100 ns
        prerollMs = min(Bytes.i64le(body, 56), 1 << 32)
        let minSize = Int(Bytes.u32le(body, 68)), maxSize = Int(Bytes.u32le(body, 72))
        packetSize = minSize == maxSize ? minSize : 0
        packetCount = Bytes.i64le(body, 32)
        durationNs = max(0, playDuration * 100 - prerollMs * 1_000_000)
      case Self.streamPropertiesGuid:
        readStreamProperties(body)
      case Self.headerExtensionGuid where body.count >= 22:
        readObjects(from: at + 24 + 22, to: at + size)
      case Self.extendedStreamGuid:
        readExtendedStream(body, objectStart: at)
      case Self.languageListGuid:
        readLanguages(body)
      case _ where Self.encryptionGuids.contains(id):
        encrypted = true
      default:
        break
      }
      at += size
    }
  }

  private func readStreamProperties(_ b: Data) {
    guard b.count >= 54 else { return }
    let type = Array(b.prefix(16))
    let specificLength = Int(Bytes.u32le(b, 40))
    let flags = Int(Bytes.u16le(b, 48))
    let number = flags & 0x7F
    guard number > 0, streams[number] == nil, 54 + specificLength <= b.count else { return }
    let specific = b.subdata(in: (b.startIndex + 54)..<(b.startIndex + 54 + specificLength))
    let s = Stream(number: number)
    if type == Self.audioMediaGuid, let (track, framing) = RiffFormats.audio(specific) {
      s.track = track
      s.splitter = framing.map { AudioFrameSplitter(kind: $0) }
    } else if type == Self.videoMediaGuid, specific.count >= 11 {
      let formatSize = Int(Bytes.u16le(specific, 9))
      guard 11 + formatSize <= specific.count,
            let video = RiffFormats.video(specific.subdata(in: (specific.startIndex + 11)..<(specific.startIndex + 11 + formatSize)))
      else { return }
      s.video = video
      s.track = video.track
    } else if type == Self.binaryMediaGuid, let stream = DirectShowFormats.stream(binaryMedia: specific) {
      switch stream {
      case .video(let video):
        s.video = video
        s.track = video.track
      case .audio(let track, let framing):
        s.track = track
        s.splitter = framing.map { AudioFrameSplitter(kind: $0) }
      case .subtitle:
        return
      }
    } else {
      return
    }
    if flags & 0x8000 != 0 { s.track.unsupportedEncoding = true }
    streams[number] = s
  }

  private func readExtendedStream(_ b: Data, objectStart: Int64) {
    guard b.count >= 64 else { return }
    let number = Int(Bytes.u16le(b, 48))
    let languageIndex = Int(Bytes.u16le(b, 50))
    let timePerFrame = Bytes.i64le(b, 52)
    let names = Int(Bytes.u16le(b, 60)), systems = Int(Bytes.u16le(b, 62))
    var i = 64
    for _ in 0..<names {
      guard i + 4 <= b.count else { return }
      i += 4 + Int(Bytes.u16le(b, i + 2))
    }
    for _ in 0..<systems {
      guard i + 22 <= b.count else { return }
      i += 22 + Int(Bytes.u32le(b, i + 18))
    }
    // A Stream Properties object may follow for a stream the header doesn't list.
    if i + 24 <= b.count, Array(b[(b.startIndex + i)..<(b.startIndex + i + 16)]) == Self.streamPropertiesGuid {
      let size = Int(Bytes.i64le(b, i + 16))
      if size > 24, i + size <= b.count {
        readStreamProperties(b.subdata(in: (b.startIndex + i + 24)..<(b.startIndex + i + size)))
      }
    }
    if timePerFrame > 0 { frameNs[number] = timePerFrame * 100 }
    languageIndexes[number] = languageIndex
  }

  private func readLanguages(_ b: Data) {
    guard b.count >= 2 else { return }
    var i = 2
    for _ in 0..<Int(Bytes.u16le(b, 0)) {
      guard i < b.count else { return }
      let length = Int(b[b.startIndex + i])
      guard i + 1 + length <= b.count else { return }
      let utf16 = stride(from: 0, to: length - 1, by: 2).map { UInt16(b[b.startIndex + i + 1 + $0]) | UInt16(b[b.startIndex + i + 2 + $0]) << 8 }
      let tag = String(decoding: utf16.prefix { $0 != 0 }, as: UTF16.self)
      languages.append(String(tag.split(separator: "-").first ?? "").lowercased())
      i += 1 + length
    }
  }

  /// The Data object and the index objects after it.
  private func readTopLevel(from start: Int64) {
    var at = start
    while at + 24 <= cursor.size, let head = cursor.source.read(at, 24) {
      let id = Array(head.prefix(16))
      var size = Bytes.i64le(head, 16)
      if id == Self.dataGuid {
        dataStart = at + 50
        if size < 50 || size > cursor.size - at { size = cursor.size - at } // still being written
        // A cut file's last packet counts too: its whole payloads are read.
        if packetSize > 0 { packetCount = (size - 50 + Int64(packetSize) - 1) / Int64(packetSize) }
      } else if id == Self.simpleIndexGuid, size >= 56, let body = cursor.source.read(at + 24, Int(min(size - 24, 64 << 20))) {
        let interval = Bytes.i64le(body, 16) * 100
        let count = min(Int(Bytes.u32le(body, 28)), max(0, body.count - 32) / 6)
        var packets: [UInt32] = []
        packets.reserveCapacity(count)
        for e in 0..<count where 32 + e * 6 + 6 <= body.count { packets.append(Bytes.u32le(body, 32 + e * 6)) }
        if interval > 0, !packets.isEmpty, simpleIndex == nil { simpleIndex = (interval, packets) }
      }
      guard size >= 24 else { break }
      at += size
    }
  }

  /// The first objects of each H.264 / HEVC stream: parameter sets the header lacks, HDR SEI
  /// messages and Dolby Vision units, and whether the object times are decode times (they rise
  /// while the order counts fall: B-frames), which turns on reordering by order count.
  private func findParameterSets() {
    let probed = streams.values.filter { $0.video?.framing.codec != nil }
    guard !probed.isEmpty || streams.values.contains(where: { $0.video?.needsSniff == true }) else { return }
    for s in probed {
      guard let codec = s.video?.framing.codec else { continue }
      s.probe = (PictureOrderCounter(codec: codec, record: s.track.codecPrivate), [], [], VideoStreamSignals())
    }
    func waiting(_ s: Stream) -> Bool {
      if s.video?.needsSniff == true { return true }
      guard case .annexB? = s.video?.framing else { return false }
      return !(s.video?.params?.isComplete ?? true)
    }
    func probing(_ s: Stream) -> Bool { s.probe.map { $0.pocs.count < 48 || !$0.signals.sawKeyframe } ?? false }
    collectParameters = true
    restart()
    var reads = 0
    while streams.values.contains(where: { waiting($0) || probing($0) }), reads < 2000, readPacket() { reads += 1 }
    collectParameters = false
    for s in streams.values {
      guard var video = s.video else { continue }
      video.finish()
      video.track.language = s.track.language
      video.track.unsupportedEncoding = s.track.unsupportedEncoding
      if let probe = s.probe, let codec = video.framing.codec {
        probe.signals.apply(to: &video.track)
        let sorted = probe.timesMs.sorted()
        if video.track.defaultDurationNs == nil,
           let step = zip(sorted.dropFirst(), sorted).map({ $0 - $1 }).filter({ $0 > 0 }).min() {
          video.track.defaultDurationNs = step * 1_000_000
        }
        // An order count below the one before (not at a restart, marked Int.min) while the times
        // keep rising: the times are decode times.
        let pocs = probe.pocs
        let falls = zip(pocs.dropFirst(), pocs).contains { $0 != Int.min && $1 != Int.min && $0 < $1 }
        let rising = zip(probe.timesMs.dropFirst(), probe.timesMs).allSatisfy { $0 >= $1 }
        if falls, rising {
          s.counter = PictureOrderCounter(codec: codec, record: video.track.codecPrivate)
          s.reorder = PresentationReorder(codec: codec)
        }
      }
      s.probe = nil
      s.video = video
      s.track = video.track
    }
  }

  private var collectParameters = false

  // MARK: - Packets

  private func restart() {
    nextPacketIndex = 0
    pending.removeAll(keepingCapacity: true)
    pendingHead = 0
    flushed = false
    for s in streams.values { s.reset() }
  }

  /// The send time (ms) of packet [index], from its payload parsing information.
  private func sendTime(_ index: Int64) -> Int64? {
    guard let raw = cursor.source.read(dataStart + index * Int64(packetSize), min(packetSize, 32)) else { return nil }
    return raw.withUnsafeBytes { Self.parseInfo($0)?.sendMs }
  }

  private struct PacketInfo {
    var at: Int
    let lengthFlags: UInt8
    let propertyFlags: UInt8
    let end: Int
    let sendMs: Int64
  }

  /// A variable-size field of [type] (0: none, 1: byte, 2: word, 3: dword) at [i].
  private static func field(_ b: UnsafeRawBufferPointer, _ i: inout Int, _ type: Int) -> Int? {
    let width = [0, 1, 2, 4][type & 3]
    guard i + width <= b.count else { return nil }
    var v = 0
    for k in 0..<width { v |= Int(b[i + k]) << (8 * k) }
    i += width
    return v
  }

  private static func parseInfo(_ b: UnsafeRawBufferPointer, packetSize: Int = Int.max) -> PacketInfo? {
    guard b.count >= 2 else { return nil }
    var i = 0
    if b[0] & 0x80 != 0 { i = 1 + Int(b[0] & 0x0F) }
    guard i + 2 <= b.count else { return nil }
    let lengthFlags = b[i], propertyFlags = b[i + 1]
    i += 2
    guard let length = field(b, &i, Int(lengthFlags >> 5)), field(b, &i, Int(lengthFlags >> 1)) != nil,
          let padding = field(b, &i, Int(lengthFlags >> 3)), i + 6 <= b.count else { return nil }
    let send = Int64(Bytes.u32le([UInt8](b[i..<(i + 4)]), 0))
    i += 6
    let total = length > 0 ? min(length, packetSize) : min(packetSize, b.count)
    return PacketInfo(at: i, lengthFlags: lengthFlags, propertyFlags: propertyFlags, end: max(i, total - padding), sendMs: send)
  }

  /// Reads the next data packet into its streams; false at the end.
  private func readPacket() -> Bool {
    let at = dataStart + nextPacketIndex * Int64(packetSize)
    guard nextPacketIndex < packetCount, at < cursor.size,
          let raw = cursor.source.read(at, Int(min(Int64(packetSize), cursor.size - at))), !raw.isEmpty else { return false }
    nextPacketIndex += 1
    raw.withUnsafeBytes { parsePayloads($0) }
    return true
  }

  private func parsePayloads(_ b: UnsafeRawBufferPointer) {
    guard var info = Self.parseInfo(b, packetSize: packetSize) else { return }
    let end = min(info.end, b.count)
    let pf = Int(info.propertyFlags)
    var count = 1
    var lengthType = 0
    let multiple = info.lengthFlags & 1 != 0
    if multiple {
      guard info.at < end else { return }
      count = Int(b[info.at] & 0x3F)
      lengthType = Int(b[info.at] >> 6)
      info.at += 1
    }
    var i = info.at
    for _ in 0..<count {
      guard i < end else { return }
      let streamByte = b[i]
      i += 1
      guard let objectNumber = Self.field(b, &i, pf >> 4), let offset = Self.field(b, &i, pf >> 2),
            let replicated = Self.field(b, &i, pf) else { return }
      var objectSize = 0
      var timeMs = Int64(offset)
      var delta = 0
      if replicated == 1 {
        guard i < end else { return }
        delta = Int(b[i])
        i += 1
      } else {
        guard i + replicated <= end else { return }
        if replicated >= 8 {
          objectSize = Int(Bytes.u32le([UInt8](b[i..<(i + 4)]), 0))
          timeMs = Int64(Bytes.u32le([UInt8](b[(i + 4)..<(i + 8)]), 0))
        }
        i += replicated
      }
      var length: Int
      if multiple {
        guard let l = Self.field(b, &i, lengthType) else { return }
        length = l
      } else {
        length = end - i
      }
      // The file's cut last packet: its payloads keep what is there (the object they belong to
      // goes out short at the end, as the reference reader hands it over).
      if b.count < packetSize, i + length > end { length = end - i }
      guard length >= 0, i + length <= end else { return }
      let s = streams[Int(streamByte & 0x7F)]
      let key = streamByte & 0x80 != 0
      if let s {
        if replicated == 1 {
          // Compressed payload: several whole objects, each with its size byte.
          var j = i, k: Int64 = 0
          while j < i + length {
            let size = Int(b[j])
            j += 1
            guard j + size <= i + length else { break }
            deliver(s, UnsafeRawBufferPointer(rebasing: b[j..<(j + size)]), timeMs: timeMs + k * Int64(delta), key: key)
            j += size
            k += 1
          }
        } else {
          fragment(s, UnsafeRawBufferPointer(rebasing: b[i..<(i + length)]), number: objectNumber, offset: offset,
                   size: objectSize, timeMs: timeMs, key: key)
        }
      }
      i += length
    }
  }

  private func fragment(_ s: Stream, _ data: UnsafeRawBufferPointer, number: Int, offset: Int, size: Int,
                        timeMs: Int64, key: Bool) {
    if offset == 0 {
      s.object.removeAll(keepingCapacity: true)
      s.objectNumber = number
      s.objectSize = size > 0 ? size : data.count
      s.objectTimeMs = timeMs
      s.objectKey = key
      s.collecting = true
    } else if !s.collecting || number != s.objectNumber || offset != s.object.count {
      s.collecting = false // a piece went missing (or the start was before a seek)
      return
    }
    s.object.append(contentsOf: data)
    if s.object.count >= s.objectSize {
      s.collecting = false
      s.object.withUnsafeBytes { deliver(s, $0, timeMs: s.objectTimeMs, key: s.objectKey) }
    }
  }

  /// One whole media object.
  private func deliver(_ s: Stream, _ data: UnsafeRawBufferPointer, timeMs: Int64, key: Bool) {
    if collectParameters {
      // A tag the reader doesn't know: the first frame tells the codec (an H.264 / HEVC one is then
      // probed like the others).
      if s.video?.needsSniff == true, !data.isEmpty {
        s.video = s.video?.redetected(from: Data(data))
        if s.probe == nil, let codec = s.video?.framing.codec {
          s.probe = (PictureOrderCounter(codec: codec, record: s.video?.track.codecPrivate), [], [], VideoStreamSignals())
        }
      }
      guard let framing = s.video?.framing, let (codec, units) = framing.units(data) else { return }
      if case .annexB = framing { s.video?.params?.collect(data, units) }
      if s.probe != nil, s.probe!.pocs.count < 48 || !s.probe!.signals.sawKeyframe {
        let picture = s.probe!.counter.picture(data, units)
        s.probe!.pocs.append(picture.map { $0.restarts ? Int.min : $0.poc } ?? Int.min)
        s.probe!.timesMs.append(timeMs)
        s.probe!.signals.scan(data, units, codec: codec, keyframe: VideoFrames.isKeyframe(data, units, codec: codec))
      }
      return
    }
    let ptsNs = (timeMs - prerollMs) * 1_000_000
    if let video = s.video {
      let (out, keyframe) = video.framing.frame(Data(data), opaqueKeyframe: key)
      guard !out.isEmpty else { return }
      if s.awaitKeyframe {
        guard keyframe else { return }
        s.awaitKeyframe = false
      }
      // A new sequence parameter set mid-stream (another resolution): a new format from here.
      if keyframe, case .annexB(let codec) = video.framing,
         let change = out.withUnsafeBytes({ VideoParameterSets.change($0, AnnexB.lengthPrefixedUnits($0, lengthSize: 4), codec: codec,
                                                                    current: s.track.codecPrivate) }) {
        s.track = s.track.reconfigured(record: change.record, info: change.info)
        s.video?.track = s.track
        s.format = s.track
      }
      let format = s.format
      s.format = nil
      guard s.reorder != nil else {
        pending.append(MediaPacket(track: s.number, ptsNs: ptsNs, durationNs: s.track.defaultDurationNs,
                                   keyframe: keyframe, data: out, format: format))
        return
      }
      let picture = out.withUnsafeBytes { s.counter?.picture($0, AnnexB.lengthPrefixedUnits($0, lengthSize: video.framing.lengthSize)) }
      let index = s.decoded
      s.times[Int(index % Int64(Stream.timeSlots))] = ptsNs
      s.decoded += 1
      s.held.append((out, keyframe, format))
      if let indexes = s.reorder?.push(picture, decodeIndex: index) { release(s, indexes) }
    } else if let splitter = s.splitter {
      splitter.push(data, ptsNs: ptsNs)
      drain(s, final: false)
    } else {
      pending.append(MediaPacket(track: s.number, ptsNs: ptsNs, durationNs: nil, keyframe: true, data: Data(data)))
    }
  }

  /// Hands out the oldest held frames of [s] at display [indexes].
  private func release(_ s: Stream, _ indexes: [Int64]) {
    guard !indexes.isEmpty else { return }
    for (frame, display) in zip(s.held, indexes) {
      pending.append(MediaPacket(track: s.number, ptsNs: s.time(display: display), durationNs: s.track.defaultDurationNs,
                                 keyframe: frame.keyframe, data: frame.data, format: frame.format))
    }
    s.held.removeFirst(min(indexes.count, s.held.count))
  }

  private func drain(_ s: Stream, final: Bool) {
    guard let splitter = s.splitter else { return }
    while let frame = splitter.next(final: final) {
      guard let pts = frame.ptsNs else { continue }
      pending.append(MediaPacket(track: s.number, ptsNs: pts, durationNs: frame.header.durationNs, keyframe: true,
                                 data: frame.data))
    }
  }

  // MARK: - Reading

  func nextPacket() -> MediaPacket? {
    while pendingHead >= pending.count {
      pending.removeAll(keepingCapacity: true)
      pendingHead = 0
      if !readPacket() {
        guard !flushed else { return nil }
        flushed = true
        for s in streams.values {
          // An object the file cut short.
          if s.collecting, !s.object.isEmpty {
            s.collecting = false
            s.object.withUnsafeBytes { deliver(s, $0, timeMs: s.objectTimeMs, key: s.objectKey) }
          }
          drain(s, final: true)
          if let indexes = s.reorder?.flush() { release(s, indexes) }
        }
        if pending.isEmpty { return nil }
      }
    }
    let p = pending[pendingHead]
    pendingHead += 1
    return p
  }

  // MARK: - Seeking

  func seek(toNs ns: Int64, videoTrack: Int?) {
    restart()
    guard ns > 0, packetCount > 0 else { return }
    let video = streams[videoTrack ?? -1] ?? streams.values.first { $0.track.kind == .video }
    if let index = simpleIndex, video != nil {
      // Index times are object times, which run the preroll ahead of presentation.
      let entry = min(Int((ns + prerollMs * 1_000_000) / index.intervalNs), index.packets.count - 1)
      nextPacketIndex = min(Int64(index.packets[entry]), packetCount - 1)
      return
    }
    // A bisection on the send times (they run ahead of presentation by up to the preroll).
    let targetMs = ns / 1_000_000 + prerollMs
    var lo: Int64 = 0, hi = packetCount
    while hi - lo > 1 {
      let mid = (lo + hi) / 2
      guard let t = sendTime(mid) else {
        hi = mid
        continue
      }
      if t <= targetMs { lo = mid } else { hi = mid }
    }
    guard let video else {
      nextPacketIndex = lo
      return
    }
    nextPacketIndex = lastKeyframePacket(upTo: ns, near: lo, stream: video.number) ?? lo
  }

  /// The packet holding the start of the last keyframe of [stream] at or before [target], scanning
  /// forward from a few seconds before [near].
  private func lastKeyframePacket(upTo target: Int64, near: Int64, stream: Int) -> Int64? {
    let perSecond = durationNs > 0 ? Double(packetCount) / (Double(durationNs) / 1_000_000_000) : 50
    var back = Int64(max(perSecond * 4, 64))
    for _ in 0..<4 {
      let from = max(0, near - back)
      var best: Int64?
      var index = from
      var passed = false
      while index < packetCount, !passed, index < near + Int64(perSecond * 10) + 64 {
        guard let raw = cursor.source.read(dataStart + index * Int64(packetSize), packetSize) else { break }
        raw.withUnsafeBytes { b in
          Self.keyframeStarts(b, packetSize: packetSize, stream: stream) { timeMs in
            let t = (timeMs - prerollMs) * 1_000_000
            if t <= target { best = index } else { passed = true }
          }
        }
        index += 1
      }
      if let best { return best }
      if from == 0 { return nil }
      back *= 2
    }
    return nil
  }

  /// Calls [found] with the time of each keyframe object of [stream] that starts in the packet.
  private static func keyframeStarts(_ b: UnsafeRawBufferPointer, packetSize: Int, stream: Int, _ found: (Int64) -> Void) {
    guard var info = parseInfo(b, packetSize: packetSize) else { return }
    let end = min(info.end, b.count)
    let pf = Int(info.propertyFlags)
    var count = 1, lengthType = 0
    let multiple = info.lengthFlags & 1 != 0
    if multiple {
      guard info.at < end else { return }
      count = Int(b[info.at] & 0x3F)
      lengthType = Int(b[info.at] >> 6)
      info.at += 1
    }
    var i = info.at
    for _ in 0..<count {
      guard i < end else { return }
      let streamByte = b[i]
      i += 1
      guard field(b, &i, pf >> 4) != nil, let offset = field(b, &i, pf >> 2), let replicated = field(b, &i, pf) else { return }
      var timeMs = Int64(offset)
      if replicated == 1 {
        i += 1
      } else {
        guard i + replicated <= end else { return }
        if replicated >= 8 { timeMs = Int64(Bytes.u32le([UInt8](b[(i + 4)..<(i + 8)]), 0)) }
        i += replicated
      }
      let length: Int
      if multiple {
        guard let l = field(b, &i, lengthType) else { return }
        length = l
      } else {
        length = end - i
      }
      if Int(streamByte & 0x7F) == stream, streamByte & 0x80 != 0, replicated == 1 || offset == 0 { found(timeMs) }
      i += max(length, 0)
    }
  }
}

/// The keyframes behind the Simple Index, for the AirPlay packager's VOD playlists: each entry
/// names the data packet holding the keyframe at or before its time step; that packet gives the
/// keyframe's own time. Streams whose object times are decode times (reordered H.264 / HEVC) are
/// scanned by the packager instead, as are files without the index.
extension AsfDemuxer: MediaKeyframeIndex {
  func keyframeTimesNs(track: Int) -> [Int64] {
    guard let index = simpleIndex, let s = streams[track], s.reorder == nil, s.track.kind == .video else { return [] }
    var out: [Int64] = []
    var last: UInt32?
    for packet in index.packets where packet != last {
      last = packet
      guard Int64(packet) < packetCount,
            let raw = cursor.source.read(dataStart + Int64(packet) * Int64(packetSize), packetSize) else { continue }
      raw.withUnsafeBytes { b in
        Self.keyframeStarts(b, packetSize: packetSize, stream: track) { timeMs in
          let t = (timeMs - prerollMs) * 1_000_000
          if t >= 0, t > (out.last ?? .min) { out.append(t) }
        }
      }
    }
    return out
  }
}
