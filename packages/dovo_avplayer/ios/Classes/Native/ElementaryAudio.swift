// OWNER: NAT-07
//
// Raw audio streams (docs/v1.2/player/NATIVE_ENGINE.md, raw streams; framework in
// ElementaryStreams.swift):
//
// - ADTS AAC, AC-3 / E-AC-3, DTS (with its DTS-HD extension substream) and MPEG audio: frames found
//   by their headers (AudioFrameParser); a stream counts as one only when several headers follow
//   each other, so a stray sync word doesn't fool the probe. ADTS headers are dropped and the
//   AudioSpecificConfig built from the first; E-AC-3 dependent frames join their independent one.
// - MP3: ID3v2 tags skipped, ID3v1 / APEv2 at the end left out; a Xing / Info or VBRI frame gives
//   the frame count (the length) and its table of contents seeks; the encoder tag's delay and
//   padding become the track's priming and the last packet's padding. A constant bit rate file
//   without one seeks by arithmetic.
// - MLP and TrueHD: access units by their length field; seeking lands on a major sync.
// - FLAC: the metadata blocks become the codec configuration (as Matroska stores it); frames are
//   found by their sync code and header CRC, timed by the frame or sample number they carry, and
//   seeking uses the SEEKTABLE when the file has one.
//
// Nothing is logged (rule 30).

import Foundation

enum ElementaryAudio {
  /// The reader for a raw audio stream in [source], or nil.
  static func open(_ source: MediaByteSource, head: [UInt8], extension ext: String,
                   reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    var start = id3End(source)
    if let flac = FlacStream.open(source, start: start, reopen: reopen) { return flac }
    var end = tagStart(source, after: start)
    // A DTS-HD file: only its stream data chunk is audio (a spare silent frame and tables follow).
    if let file = DtsHdFile.parse(source, at: start) {
      start = file.streamStart
      end = file.streamEnd
      if let format = file.substreamOnly, let probe = source.read(start, 16), probe.starts(with: [0x64, 0x58, 0x20, 0x25]) {
        return HeaderAudioStream.open(source, kind: format, start: start, end: end, reopen: reopen)
      }
    }
    guard let probe = source.read(start, Int(min(end - start, 256 * 1024))) else { return nil }
    let bytes = [UInt8](probe)
    if let truehd = TrueHdStream.open(source, bytes: bytes, start: start, end: end, reopen: reopen) { return truehd }
    // A stream whose first frames line up, at the start (or close to it: some files lead with junk).
    var kinds: [AudioFrameKind] = [.ac3, .dts, .adts, .mpeg]
    if ["mp3", "mp2", "mpa"].contains(ext) { kinds = [.mpeg, .ac3, .dts, .adts] }
    if ["aac", "adts"].contains(ext) { kinds = [.adts, .mpeg, .ac3, .dts] }
    // The kind whose frames line up first (a run of another kind's sync words later in the data
    // is chance); the order above breaks ties.
    var best: (kind: AudioFrameKind, at: Int)?
    for kind in kinds {
      guard let first = firstFrame(kind, bytes, wanted: 3), first < (best?.at ?? Int.max) else { continue }
      best = (kind, first)
    }
    guard let best else { return nil }
    return HeaderAudioStream.open(source, kind: best.kind, start: start + Int64(best.at), end: end, reopen: reopen)
  }

  /// Where a run of [wanted] consecutive [kind] frames starts in [b] (within the first 64 KB).
  static func firstFrame(_ kind: AudioFrameKind, _ b: [UInt8], wanted: Int) -> Int? {
    b.withUnsafeBytes { raw -> Int? in
      var i = 0
      while i < min(raw.count, 65536) {
        if case .frame = AudioFrameParser.header(kind, raw, i), run(kind, raw, at: i, count: wanted),
           // Free-format MPEG audio has no bit rate to check a frame against: a longer run.
           kind != .mpeg || raw[i + 2] >> 4 != 0 || run(kind, raw, at: i, count: 4 * wanted) {
          return i
        }
        i += 1
      }
      return nil
    }
  }

  private static func run(_ kind: AudioFrameKind, _ raw: UnsafeRawBufferPointer, at start: Int, count: Int) -> Bool {
    var i = start
    var first: AudioFrameHeader?
    for k in 0..<count {
      switch AudioFrameParser.header(kind, raw, i) {
      case .frame(let h):
        if let f = first, f.sampleRate != h.sampleRate || (kind == .mpeg && f.codecId != h.codecId) { return false }
        first = first ?? h
        i += h.length
      case .needMore:
        // The stream ends inside the window: a short file of few frames still counts.
        return k > 0 && i >= raw.count
      case .invalid:
        return false
      }
    }
    return true
  }

  /// Past the ID3v2 tags at the start of [source].
  static func id3End(_ source: MediaByteSource) -> Int64 {
    var at: Int64 = 0
    for _ in 0..<4 {
      guard let h = source.read(at, 10), h.count == 10, h.starts(with: Array("ID3".utf8)) else { break }
      let b = [UInt8](h)
      let size = Int64(b[6] & 0x7F) << 21 | Int64(b[7] & 0x7F) << 14 | Int64(b[8] & 0x7F) << 7 | Int64(b[9] & 0x7F)
      at += 10 + size + (b[5] & 0x10 != 0 ? 10 : 0)
    }
    return min(at, source.size)
  }

  /// Where the ID3v1 / APEv2 tags at the end start (the source's end when there are none).
  static func tagStart(_ source: MediaByteSource, after start: Int64) -> Int64 {
    var end = source.size
    if end - start > 128, let t = source.read(end - 128, 3), t == Data("TAG".utf8) { end -= 128 }
    if end - start > 32, let f = source.read(end - 32, 32), f.starts(with: Array("APETAGEX".utf8)) {
      let b = [UInt8](f)
      let size = Int64(Bytes.u32le(b, 12))
      let header: Int64 = Bytes.u32le(b, 20) & 0x8000_0000 != 0 ? 32 : 0
      if size + header <= end - start { end -= size + header }
    }
    return end
  }
}

// MARK: - DTS-HD files

/// The chunks of a DTS-HD file (an 8-byte name and a 64-bit big-endian size each, from
/// "DTSHDHDR"): where the stream data lies, and from the audio presentation header the format of
/// a stream that starts without a core frame.
struct DtsHdFile {
  let streamStart: Int64
  let streamEnd: Int64
  /// The frame kind for a stream of extension substreams only (nil without a presentation header).
  let substreamOnly: AudioFrameKind?

  static func parse(_ source: MediaByteSource, at offset: Int64) -> DtsHdFile? {
    guard let magic = source.read(offset, 8), magic == Data("DTSHDHDR".utf8) else { return nil }
    var at = offset
    var stream: (Int64, Int64)?
    var format: AudioFrameKind?
    for _ in 0..<64 {
      guard let head = source.read(at, 16), head.count == 16 else { break }
      let b = [UInt8](head)
      let name = String(decoding: b[0..<8], as: UTF8.self)
      let size = b[8..<16].reduce(Int64(0)) { $0 << 8 | Int64($1) }
      guard size >= 0, size <= source.size - at - 16 else { break }
      let payload = at + 16
      switch name {
      case "STRMDATA":
        stream = (payload, payload + size)
      case "AUPR-HDR":
        // Presentation index, flags, then the highest sample rate (24 bits), the frame count,
        // samples per frame at that rate, the original sample count (40 bits) and the speaker mask.
        if size >= 19, let p = source.read(payload, 19), p.count == 19 {
          let a = [UInt8](p)
          let rate = Int(a[3]) << 16 | Int(a[4]) << 8 | Int(a[5])
          let samples = Int(a[10]) << 8 | Int(a[11])
          let mask = Int(a[17]) << 8 | Int(a[18])
          let channels = DtsHdFile.channelCount(mask)
          if rate > 0, samples > 0, channels > 0 {
            format = .dtsSubstream(sampleRate: Double(rate), channels: channels, samples: samples)
          }
        }
      default:
        break
      }
      at = payload + size
      if at >= source.size { break }
    }
    guard let (s, e) = stream, e > s else { return nil }
    return DtsHdFile(streamStart: s, streamEnd: e, substreamOnly: format)
  }

  /// Channels of a DTS-HD speaker mask: one per bit, two for the bits that stand for a pair.
  static func channelCount(_ mask: Int) -> Int {
    let pairs = 0x2 | 0x4 | 0x20 | 0x40 | 0x200 | 0x400 | 0x800 | 0x2000 | 0x8000
    return (mask & 0xFFFF).nonzeroBitCount + (mask & pairs).nonzeroBitCount
  }
}

// MARK: - Header-framed streams

/// ADTS, AC-3 / E-AC-3, DTS and MPEG audio frames, walked header to header.
final class HeaderAudioFramer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let kind: AudioFrameKind
  private let start: Int64
  private let end: Int64
  private var offset: Int64
  private var samples: Int64 = 0
  private var rate: Double = 0
  /// After a seek by arithmetic: the offset is a guess, find the next real frame.
  private var resync = false

  init(source: MediaByteSource, kind: AudioFrameKind, start: Int64, end: Int64) {
    bytes = ForwardBytes(source, chunk: 256 * 1024)
    self.kind = kind
    self.start = start
    self.end = end
    offset = start
  }

  func restart(at point: ElementarySeekPoint) {
    if point.offset < 0 {
      offset = start
      samples = 0
      resync = false
    } else {
      offset = max(start, point.offset)
      samples = point.index
      resync = point.aux != 0
    }
  }

  /// The header at [at] and the bytes up to the next one ([h].length plus E-AC-3 dependents).
  private func frame(at at: Int64) -> (AudioFrameHeader, Int)? {
    var window = Array(bytes.bytes(at, 32 * 1024))
    // At the end of the stream a parser that looks past the frame sees zeros, not "need more".
    if at + Int64(window.count) >= end { window += [UInt8](repeating: 0, count: 32) }
    return window.withUnsafeBytes { raw -> (AudioFrameHeader, Int)? in
      guard case .frame(let h) = AudioFrameParser.header(kind, raw, 0), at + Int64(h.length) <= end else { return nil }
      var length = h.length
      if kind == .ac3, h.independent {
        while case .frame(let d) = AudioFrameParser.header(kind, raw, length), !d.independent,
              at + Int64(length + d.length) <= end {
          length += d.length
        }
      }
      return (h, length)
    }
  }

  func next() -> ElementaryFrame? {
    var skipped: Int64 = 0
    while offset < end {
      if let (h, length) = frame(at: offset),
         !resync || offset + Int64(length) >= end || frame(at: offset + Int64(length)) != nil {
        resync = false
        if !h.independent {
          // A dependent E-AC-3 frame without its independent one (a seek landed between them).
          offset += Int64(length)
          continue
        }
        rate = h.sampleRate
        let ns = rate > 0 ? clampedInt64(Double(samples) * 1e9 / rate) : 0
        let point = ElementarySeekPoint(offset: offset, ns: ns, index: samples)
        var f = ElementaryFrame(offset: offset, size: length, ns: ns, durationNs: h.durationNs, key: true, point: point)
        f.strip = h.strip
        offset += Int64(length)
        samples += Int64(h.samples)
        return f
      }
      // Lost sync: look for the next frame that another one follows.
      resync = true
      offset += 1
      skipped += 1
      if skipped > 4 << 20 { return nil }
    }
    return nil
  }
}

enum HeaderAudioStream {
  static func open(_ source: MediaByteSource, kind: AudioFrameKind, start: Int64, end: Int64,
                   reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    guard let head = source.read(start, Int(min(end - start, 64 * 1024))) else { return nil }
    let first: AudioFrameHeader? = head.withUnsafeBytes {
      if case .frame(let h) = AudioFrameParser.header(kind, $0, 0) { return h }
      return nil
    }
    guard let h = first else { return nil }
    var track = MediaTrack()
    track.number = 1
    track.kind = .audio
    track.codecId = h.codecId
    track.sampleRate = h.sampleRate
    track.channels = h.channels
    if kind == .adts { track.codecPrivate = h.config }
    if kind == .ac3, h.independent {
      // E-AC-3 dependent frames after the first add channels (7.1 from 5.1 + 2); with them the
      // stream is E-AC-3 even when its independent frames are plain AC-3 (a compatible core).
      head.withUnsafeBytes { raw in
        var at = h.length
        while case .frame(let d) = AudioFrameParser.header(kind, raw, at), !d.independent {
          track.channels += max(d.channels - 2, 0)
          track.codecId = "A_EAC3"
          at += d.length
        }
      }
    }
    var dataStart = start
    var frames: Int64?
    var toc: [UInt8]?
    var paddingSamples = 0
    if kind == .mpeg, let vbr = Mp3InfoFrame.parse([UInt8](head), header: h) {
      dataStart = start + Int64(h.length)
      frames = vbr.frames
      toc = vbr.toc
      if let delay = vbr.delay {
        track.codecDelayNs = clampedInt64(Double(delay + 529) * 1e9 / h.sampleRate)
        paddingSamples = max(0, (vbr.padding ?? 0) - 529)
      }
    }
    let (readSource, passSource) = ElementaryStreams.sources(source, reopen: reopen)
    let framer = HeaderAudioFramer(source: readSource, kind: kind, start: dataStart, end: end)
    let frameNs = h.durationNs
    var duration: Int64 = 0
    var index: ElementarySeekIndex?
    var direct: ((Int64) -> ElementarySeekPoint)?
    let samplesPerFrame = Int64(h.samples)
    if let frames, frames > 0 {
      duration = frames * frameNs
      if let toc {
        let bytesTotal = end - dataStart
        direct = { ns in
          let fraction = min(max(Double(ns) / Double(max(duration, 1)), 0), 0.999)
          let slot = min(Int(fraction * 100), 99)
          let lo = Double(toc[slot]), hi = slot < 99 ? Double(toc[slot + 1]) : 256
          let position = (lo + (hi - lo) * (fraction * 100 - Double(slot))) / 256
          let frame = clampedInt64(fraction * Double(frames))
          return ElementarySeekPoint(offset: dataStart + clampedInt64(position * Double(bytesTotal)), ns: frame * frameNs,
                                     index: frame * samplesPerFrame, aux: 1)
        }
      }
    }
    if direct == nil, constantFrames(source, kind: kind, start: dataStart, end: end, first: h) {
      // Constant frame length (CBR MP3 within a byte of padding, AC-3, DTS): arithmetic.
      let frameBytes = Double(h.length)
      let count = clampedInt64(Double(end - dataStart) / frameBytes)
      duration = duration > 0 ? duration : count * frameNs
      direct = { ns in
        let frame = min(ns / max(frameNs, 1), max(count - 1, 0))
        return ElementarySeekPoint(offset: dataStart + clampedInt64(Double(frame) * frameBytes), ns: frame * frameNs,
                                   index: frame * samplesPerFrame, aux: 1)
      }
    }
    if direct == nil {
      let built = ElementarySeekIndex()
      if end - start <= ElementaryStreams.smallFile {
        duration = built.buildNow(with: HeaderAudioFramer(source: passSource, kind: kind, start: dataStart, end: end))
      } else {
        built.build(with: HeaderAudioFramer(source: passSource, kind: kind, start: dataStart, end: end))
        duration = clampedInt64(Double(end - dataStart) / Double(max(h.length, 1)) * Double(frameNs))
      }
      index = built
    }
    let packetizer = PaddedAudioPacketizer(source: readSource, track: track, paddingSamples: paddingSamples,
                                           totalSamples: frames.map { $0 * samplesPerFrame })
    return ElementaryStreamReader(container: .elementary, track: track, durationNs: duration, framer: framer, index: index,
                                  directSeek: direct, packetizer: packetizer)
  }

  /// Whether the first frames all have the first one's length (give or take MPEG padding).
  private static func constantFrames(_ source: MediaByteSource, kind: AudioFrameKind, start: Int64, end: Int64,
                                     first: AudioFrameHeader) -> Bool {
    guard kind != .adts, let data = source.read(start, Int(min(end - start, 256 * 1024))) else { return false }
    return data.withUnsafeBytes { raw -> Bool in
      var at = 0, count = 0
      while case .frame(let h) = AudioFrameParser.header(kind, raw, at) {
        if abs(h.length - first.length) > (kind == .mpeg ? 1 : 0) || !h.independent && kind != .ac3 { return false }
        if kind == .ac3, !h.independent { return false }
        at += h.length
        count += 1
      }
      return count >= 8
    }
  }
}

/// MP3 packets, with the encoder's padding cut from the last one.
final class PaddedAudioPacketizer: ElementaryPacketizer {
  private let paddingSamples: Int
  private let totalSamples: Int64?

  init(source: MediaByteSource, track: MediaTrack, paddingSamples: Int, totalSamples: Int64?) {
    self.paddingSamples = paddingSamples
    self.totalSamples = totalSamples
    super.init(source: source, track: track)
  }

  override func packets(_ frame: ElementaryFrame, track number: Int) -> [MediaPacket] {
    var out = super.packets(frame, track: number)
    if paddingSamples > 0, let total = totalSamples, track.sampleRate > 0, var p = out.first {
      let samplesHere = clampedInt64((Double(frame.durationNs) * track.sampleRate / 1e9).rounded())
      if frame.point.index + samplesHere >= total {
        p.discardPaddingNs = clampedInt64(Double(paddingSamples) * 1e9 / track.sampleRate)
        out[0] = p
      }
    }
    return out
  }
}

/// The Xing / Info or VBRI frame at the start of an MP3.
struct Mp3InfoFrame {
  var frames: Int64?
  var toc: [UInt8]?
  /// The encoder tag's delay and padding, in samples.
  var delay: Int?
  var padding: Int?

  static func parse(_ b: [UInt8], header h: AudioFrameHeader) -> Mp3InfoFrame? {
    guard b.count >= min(h.length, 200), b.count > 4 else { return nil }
    let v1 = h.samples == 1152
    let mono = b[3] >> 6 == 3
    let sideInfo = v1 ? (mono ? 17 : 32) : (mono ? 9 : 17)
    var info = Mp3InfoFrame()
    var at = 4 + sideInfo
    if at + 8 <= b.count, ["Xing", "Info"].contains(String(bytes: b[at..<(at + 4)], encoding: .ascii) ?? "") {
      let flags = Bytes.u32be(b, at + 4)
      at += 8
      if flags & 1 != 0, at + 4 <= b.count {
        info.frames = Int64(Bytes.u32be(b, at))
        at += 4
      }
      if flags & 2 != 0 { at += 4 }
      if flags & 4 != 0, at + 100 <= b.count {
        info.toc = Array(b[at..<(at + 100)])
        at += 100
      }
      if flags & 8 != 0 { at += 4 }
      // The encoder extension: a 9-byte version string (letters first), then the delay and
      // padding 21 bytes in.
      if at + 24 <= b.count, b[at..<(at + 4)].allSatisfy({ (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }) {
        let d = at + 21
        info.delay = Int(b[d]) << 4 | Int(b[d + 1]) >> 4
        info.padding = Int(b[d + 1] & 0x0F) << 8 | Int(b[d + 2])
      }
      return info
    }
    // VBRI sits 32 bytes after the header.
    at = 4 + 32
    if at + 26 <= b.count, String(bytes: b[at..<(at + 4)], encoding: .ascii) == "VBRI" {
      info.frames = Int64(Bytes.u32be(b, at + 14))
      let entries = Bytes.u16be(b, at + 18), scale = Bytes.u16be(b, at + 20), size = Bytes.u16be(b, at + 22)
      var table: [Int64] = [0]
      var p = at + 26
      for _ in 0..<entries where (1...4).contains(size) && p + size <= b.count {
        var v: Int64 = 0
        for k in 0..<size { v = v << 8 | Int64(b[p + k]) }
        table.append(table.last! + v * Int64(scale))
        p += size
      }
      if table.count > 2, let total = table.last, total > 0 {
        // As a 100-slot table of contents.
        info.toc = (0..<100).map { slot in
          let x = Double(slot) / 100 * Double(table.count - 1)
          let k = min(Int(x), table.count - 2)
          let v = Double(table[k]) + (Double(table[k + 1] - table[k])) * (x - Double(k))
          return UInt8(clamping: Int(v / Double(total) * 256))
        }
      }
      return info
    }
    return nil
  }
}

// MARK: - MLP / TrueHD

final class TrueHdFramer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let start: Int64
  private let end: Int64
  private var offset: Int64
  private var samples: Int64 = 0
  private let rate: Double
  private let unitSamples: Int
  private var substreams = 0
  private var seeking = false

  init(source: MediaByteSource, start: Int64, end: Int64, rate: Double, unitSamples: Int) {
    bytes = ForwardBytes(source)
    self.start = start
    self.end = end
    offset = start
    self.rate = rate
    self.unitSamples = unitSamples
  }

  func restart(at point: ElementarySeekPoint) {
    offset = point.offset < 0 ? start : point.offset
    samples = point.offset < 0 ? 0 : point.index
    seeking = point.offset >= 0
  }

  func next() -> ElementaryFrame? {
    while offset + 4 <= end {
      let head = bytes.bytes(offset, 64)
      guard head.count >= 4 else { return nil }
      let h = Array(head)
      let length = (Int(h[0] & 0x0F) << 8 | Int(h[1])) * 2
      guard length >= 4, offset + Int64(length) <= end else { return nil }
      let major = h.count >= 8 && h[4] == 0xF8 && h[5] == 0x72 && h[6] == 0x6F && (h[7] == 0xBA || h[7] == 0xBB)
      if seeking, !major {
        offset += Int64(length)
        continue
      }
      seeking = false
      let ns = clampedInt64(Double(samples) * 1e9 / rate)
      let point = ElementarySeekPoint(offset: offset, ns: ns, index: samples)
      let f = ElementaryFrame(offset: offset, size: length, ns: ns, durationNs: clampedInt64(Double(unitSamples) * 1e9 / rate),
                              key: major, point: point)
      offset += Int64(length)
      samples += Int64(unitSamples)
      return f
    }
    return nil
  }
}

enum TrueHdStream {
  static func open(_ source: MediaByteSource, bytes b: [UInt8], start: Int64, end: Int64,
                   reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    guard b.count >= 32, b[4] == 0xF8, b[5] == 0x72, b[6] == 0x6F, b[7] == 0xBA || b[7] == 0xBB else { return nil }
    let truehd = b[7] == 0xBA
    let rateCode = truehd ? Int(b[8] >> 4) : Int(b[9] >> 4)
    let rate: Int
    switch rateCode {
    case 0...2: rate = 48000 << rateCode
    case 8...10: rate = 44100 << (rateCode - 8)
    default: return nil
    }
    var track = MediaTrack()
    track.number = 1
    track.kind = .audio
    track.codecId = truehd ? "A_TRUEHD" : "A_MLP"
    track.sampleRate = Double(rate)
    if let major = TrueHdMajorSync.parse(Data(b), at: 4) {
      track.channels = min(major.bestSpeakers.count, 8)
    } else {
      track.channels = 2
    }
    let unit = 40 << (rateCode & 7)
    let (readSource, passSource) = ElementaryStreams.sources(source, reopen: reopen)
    let framer = TrueHdFramer(source: readSource, start: start, end: end, rate: Double(rate), unitSamples: unit)
    let index = ElementarySeekIndex()
    var duration: Int64
    let pass = TrueHdFramer(source: passSource, start: start, end: end, rate: Double(rate), unitSamples: unit)
    if end - start <= ElementaryStreams.smallFile {
      duration = index.buildNow(with: pass)
    } else {
      index.build(with: pass)
      // An estimate from the first units' size until the pass ends.
      let average = max(Double(Int(b[0] & 0x0F) << 8 | Int(b[1])) * 2, 64)
      duration = clampedInt64(Double(end - start) / average * Double(unit) * 1e9 / Double(rate))
    }
    return ElementaryStreamReader(container: .elementary, track: track, durationNs: duration, framer: framer, index: index,
                                  packetizer: ElementaryPacketizer(source: readSource, track: track))
  }
}

// MARK: - FLAC

final class FlacFramer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let start: Int64
  private let rate: Double
  /// The block size of a fixed-blocksize stream (frames count in blocks of it).
  private let fixedBlock: Int
  private let channels: Int
  private let bits: Int
  private var offset: Int64

  init(source: MediaByteSource, start: Int64, rate: Double, fixedBlock: Int, channels: Int, bits: Int) {
    bytes = ForwardBytes(source)
    self.start = start
    self.rate = rate
    self.fixedBlock = fixedBlock
    self.channels = channels
    self.bits = bits
    offset = start
  }

  func restart(at point: ElementarySeekPoint) {
    offset = point.offset < 0 ? start : point.offset
  }

  /// The frame header at [at]: its first sample and block size, when it is a valid one.
  func header(at at: Int64) -> (sample: Int64, block: Int)? {
    let h = Array(bytes.bytes(at, 16))
    guard h.count >= 6, h[0] == 0xFF, h[1] & 0xFE == 0xF8 else { return nil }
    let variable = h[1] & 1 == 1
    let blockCode = Int(h[2] >> 4), rateCode = Int(h[2] & 0x0F)
    let channelCode = Int(h[3] >> 4), bitsCode = Int((h[3] >> 1) & 7)
    guard blockCode != 0, rateCode != 15, channelCode < 11, bitsCode != 3, h[3] & 1 == 0 else { return nil }
    // The coded frame / sample number (UTF-8 style, up to 7 bytes).
    var i = 4
    let lead = h[i]
    var extra = 0
    var value: Int64
    if lead & 0x80 == 0 {
      value = Int64(lead)
    } else {
      var mask: UInt8 = 0x40
      extra = 1
      while lead & mask != 0, extra < 7 {
        mask >>= 1
        extra += 1
      }
      guard extra < 7 || variable, lead & 0xC0 == 0xC0 || extra == 7 else { return nil }
      value = Int64(lead & (mask &- 1))
      for k in 1...extra {
        guard i + k < h.count, h[i + k] & 0xC0 == 0x80 else { return nil }
        value = value << 6 | Int64(h[i + k] & 0x3F)
      }
    }
    i += 1 + extra
    var block: Int
    switch blockCode {
    case 1: block = 192
    case 2...5: block = 576 << (blockCode - 2)
    case 6:
      guard i < h.count else { return nil }
      block = Int(h[i]) + 1
      i += 1
    case 7:
      guard i + 1 < h.count else { return nil }
      block = (Int(h[i]) << 8 | Int(h[i + 1])) + 1
      i += 2
    default: block = 256 << (blockCode - 8)
    }
    if rateCode == 12 { i += 1 } else if rateCode == 13 || rateCode == 14 { i += 2 }
    guard i < h.count, Self.crc8(h[0..<i]) == h[i] else { return nil }
    // A frame must match the stream's layout.
    let frameChannels = channelCode < 8 ? channelCode + 1 : 2
    guard frameChannels == channels else { return nil }
    let sample = variable ? value : value * Int64(fixedBlock)
    return (sample, block)
  }

  static func crc8(_ b: ArraySlice<UInt8>) -> UInt8 {
    var crc: UInt8 = 0
    for byte in b {
      crc ^= byte
      for _ in 0..<8 { crc = crc & 0x80 != 0 ? (crc << 1) ^ 0x07 : crc << 1 }
    }
    return crc
  }

  /// The next frame header at or after [from].
  private func nextHeader(from: Int64) -> (offset: Int64, sample: Int64, block: Int)? {
    var at = from
    while at + 6 <= bytes.size {
      let window = bytes.bytes(at, 1 << 20)
      guard window.count >= 6 else { return nil }
      var found: Int64?
      window.withUnsafeBufferPointer { b in
        var i = 0
        while i + 1 < b.count {
          if b[i] == 0xFF, b[i + 1] & 0xFE == 0xF8, header(at: at + Int64(i)) != nil {
            found = at + Int64(i)
            return
          }
          i += 1
        }
      }
      if let found, let h = header(at: found) { return (found, h.sample, h.block) }
      if at + Int64(window.count) >= bytes.size { return nil }
      at += Int64(window.count - 1)
    }
    return nil
  }

  func next() -> ElementaryFrame? {
    guard let h = nextHeader(from: offset) else { return nil }
    // The frame runs to the next header whose sample number follows this one's.
    var after = h.offset + 2
    var end = bytes.size
    while let n = nextHeader(from: after) {
      if n.sample == h.sample + Int64(h.block) || n.sample > h.sample + Int64(h.block) {
        end = n.offset
        break
      }
      after = n.offset + 2
    }
    offset = end
    let ns = clampedInt64(Double(h.sample) * 1e9 / rate)
    let point = ElementarySeekPoint(offset: h.offset, ns: ns, index: h.sample)
    return ElementaryFrame(offset: h.offset, size: Int(end - h.offset), ns: ns,
                           durationNs: clampedInt64(Double(h.block) * 1e9 / rate), key: true, point: point)
  }
}

enum FlacStream {
  static func open(_ source: MediaByteSource, start: Int64, reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    guard let magic = source.read(start, 4), magic == Data("fLaC".utf8) else { return nil }
    var at = start + 4
    var config = Data("fLaC".utf8)
    var info: [UInt8]?
    var seekTable: [(sample: Int64, offset: Int64)] = []
    while at + 4 <= source.size, let h = source.read(at, 4) {
      let b = [UInt8](h)
      let type = b[0] & 0x7F, last = b[0] & 0x80 != 0
      let length = Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
      guard at + 4 + Int64(length) <= source.size else { return nil }
      if type == 0 || type == 3, let body = source.read(at + 4, length) {
        if type == 0 { info = [UInt8](body) }
        if type == 3 {
          let s = [UInt8](body)
          for k in stride(from: 0, to: s.count - 17, by: 18) {
            var sample: Int64 = 0, offset: Int64 = 0
            for j in 0..<8 {
              sample = sample << 8 | Int64(s[k + j])
              offset = offset << 8 | Int64(s[k + 8 + j])
            }
            if sample != -1 { seekTable.append((sample, offset)) }
          }
        }
      }
      // STREAMINFO (and the other small blocks) go into the configuration; pictures and padding don't.
      if type != 1 && type != 6, length < 1 << 20, let block = source.read(at, 4 + length) {
        var copy = [UInt8](block)
        copy[0] &= 0x7F
        config.append(contentsOf: copy)
      }
      at += 4 + Int64(length)
      if last { break }
    }
    guard let s = info, s.count >= 18 else { return nil }
    let minBlock = Int(s[0]) << 8 | Int(s[1]), maxBlock = Int(s[2]) << 8 | Int(s[3])
    let rate = Int(s[10]) << 12 | Int(s[11]) << 4 | Int(s[12]) >> 4
    let channels = Int((s[12] >> 1) & 7) + 1
    let bits = Int((s[12] & 1) << 4 | s[13] >> 4) + 1
    let total = Int64(s[13] & 0x0F) << 32 | Int64(Bytes.u32be(s, 14))
    guard rate > 0 else { return nil }
    // The last metadata block carries the end flag in the configuration.
    if let lastHeader = lastBlockHeader(config) { config[lastHeader] |= 0x80 }
    var track = MediaTrack()
    track.number = 1
    track.kind = .audio
    track.codecId = "A_FLAC"
    track.codecPrivate = config
    track.sampleRate = Double(rate)
    track.channels = channels
    track.bitDepth = bits
    let fixed = minBlock == maxBlock ? maxBlock : maxBlock
    let (readSource, passSource) = ElementaryStreams.sources(source, reopen: reopen)
    let framer = FlacFramer(source: readSource, start: at, rate: Double(rate), fixedBlock: fixed, channels: channels, bits: bits)
    let index = ElementarySeekIndex(spacingNs: 0)
    var duration = total > 0 ? clampedInt64(Double(total) * 1e9 / Double(rate)) : 0
    if seekTable.count >= 2 {
      for p in seekTable {
        index.add(ElementarySeekPoint(offset: at + p.offset, ns: clampedInt64(Double(p.sample) * 1e9 / Double(rate)), index: p.sample))
      }
      index.finish(endNs: duration)
    } else {
      let pass = FlacFramer(source: passSource, start: at, rate: Double(rate), fixedBlock: fixed, channels: channels, bits: bits)
      if source.size - at <= ElementaryStreams.smallFile {
        duration = max(duration, index.buildNow(with: pass))
      } else {
        index.build(with: pass)
      }
    }
    return ElementaryStreamReader(container: .elementary, track: track, durationNs: duration, framer: framer, index: index,
                                  packetizer: ElementaryPacketizer(source: readSource, track: track))
  }

  /// The offset of the last metadata block header in a "fLaC" + blocks configuration.
  private static func lastBlockHeader(_ config: Data) -> Int? {
    let b = [UInt8](config)
    var at = 4
    var last: Int?
    while at + 4 <= b.count {
      last = at
      at += 4 + (Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3]))
    }
    return last.map { config.startIndex + $0 }
  }
}
