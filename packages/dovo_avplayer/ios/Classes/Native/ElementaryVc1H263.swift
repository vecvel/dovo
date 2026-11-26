// OWNER: NAT-07
//
// Raw VC-1 and H.263 streams (docs/v1.2/player/NATIVE_ENGINE.md, raw streams; framework in
// ElementaryStreams.swift):
//
// - VC-1 Advanced profile elementary streams (.vc1; SMPTE 421M Annex E, the start-code form SMPTE
//   RP 227 carries): one packet per frame, cut at the frame start code with the sequence header,
//   entry point and user data before it; field and slice start codes stay in their frame. The
//   sequence header gives the size and the frame rate; an entry point marks where decoding can
//   start. The track is a VFW-mode WVC1 track whose extra data is the first sequence header and
//   entry point, as ASF and Matroska store it.
// - VC-1 Simple / Main profile in the RCV container (.rcv; SMPTE 421M Annex L): a header with the
//   frame count, the STRUCT_C sequence header, the picture size and (version 2) STRUCT_B with the
//   frame rate; each frame has a 4-byte size (its top bit: a key frame) and, in version 2, a time
//   in milliseconds. The track is a VFW-mode WMV3 track with STRUCT_C as its extra data.
// - H.263 streams (.h263, .263): cut at each picture start code; times from the temporal
//   reference at the picture clock (29.97 Hz, or a custom clock of H.263+), the size from the
//   source format (or the custom picture format), I pictures as key frames.
//
// Times are decode-order frame times: the decoders put their pictures in display order and hand
// out the times in increasing order. Nothing is logged (rule 30).

import Foundation

/// A BITMAPINFOHEADER for a raw stream's VFW-mode track.
private func vfwHeader(fourCC: String, width: Int, height: Int, extraData: Data) -> Data {
  var b = [UInt8](repeating: 0, count: VfwBitmapHeader.size)
  func put32(_ v: Int, _ at: Int) { for k in 0..<4 { b[at + k] = UInt8(truncatingIfNeeded: v >> (8 * k)) } }
  put32(VfwBitmapHeader.size + extraData.count, 0)
  put32(width, 4)
  put32(height, 8)
  b[12] = 1
  b[14] = 24
  let code = Array(fourCC.utf8)
  for k in 0..<4 { b[16 + k] = code[k] }
  return Data(b) + extraData
}

// MARK: - VC-1 Advanced profile

struct Vc1SequenceHeader {
  let width: Int
  let height: Int
  /// Frames per second when the header states it.
  let rate: Double?
  let displayWidth: Int?
  let displayHeight: Int?

  /// The Advanced profile sequence header whose body (after the start code) starts [b].
  static func parse(_ b: ArraySlice<UInt8>) -> Vc1SequenceHeader? {
    var r = BitReader(AnnexB.rbsp(b.prefix(32)))
    guard r.read(2) == 3 else { return nil } // profile: Advanced
    _ = r.read(3) // level
    _ = r.read(2) // colour difference format
    _ = r.read(3) // frame rate quantiser for post-processing
    _ = r.read(5) // bit rate quantiser for post-processing
    _ = r.read(1) // post-processing flag
    guard let w = r.read(12), let h = r.read(12) else { return nil }
    _ = r.read(1) // pulldown
    _ = r.read(1) // interlace
    _ = r.read(1) // frame counter
    _ = r.read(1) // frame interpolation
    _ = r.read(1) // reserved
    _ = r.read(1) // progressive segmented frame
    var rate: Double?
    var displayWidth: Int?, displayHeight: Int?
    if r.read(1) == 1 {
      guard let dw = r.read(14), let dh = r.read(14) else { return nil }
      displayWidth = dw + 1
      displayHeight = dh + 1
      if r.read(1) == 1, let aspect = r.read(4), aspect == 15 { _ = r.read(16) }
      if r.read(1) == 1 {
        if r.read(1) == 0 {
          if let nr = r.read(8), let dr = r.read(4), (1...7).contains(nr), (1...2).contains(dr) {
            rate = [24, 25, 30, 50, 60, 48, 72][nr - 1] * 1000.0 / (dr == 1 ? 1000 : 1001)
          }
        } else if let exp = r.read(16) {
          rate = Double(exp + 1) / 32
        }
      }
    }
    return Vc1SequenceHeader(width: (w + 1) * 2, height: (h + 1) * 2, rate: rate, displayWidth: displayWidth,
                             displayHeight: displayHeight)
  }
}

/// Cuts a VC-1 Advanced profile stream into frames.
final class Vc1Framer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let frameNs: Int64
  private var offset: Int64 = 0
  private var index: Int64 = 0

  init(source: MediaByteSource, frameNs: Int64) {
    bytes = ForwardBytes(source)
    self.frameNs = frameNs
  }

  func restart(at point: ElementarySeekPoint) {
    offset = max(point.offset, 0)
    index = point.offset < 0 ? 0 : point.index
  }

  func next() -> ElementaryFrame? {
    guard offset < bytes.size, let start = bytes.nextStartCode(from: offset) else { return nil }
    var p = start
    var sawFrame = false
    var key = false
    var end = bytes.size
    while true {
      guard let code = bytes.u8(p + 3) else { break }
      switch code {
      case 0x0D:
        if sawFrame {
          end = p
          break
        }
        sawFrame = true
      case 0x0E, 0x0F, 0x1D, 0x1E, 0x1F:
        // Entry point, sequence header and their user data begin the next frame's unit.
        if sawFrame {
          end = p
          break
        }
        if code == 0x0E { key = true }
      default:
        break // field, slice, their user data, end of sequence: inside the frame
      }
      if end != bytes.size { break }
      guard let n = bytes.nextStartCode(from: p + 3) else { break }
      p = n
    }
    guard sawFrame || end > start else { return nil }
    offset = end
    let ns = Bytes.mul(index, frameNs)
    let point = ElementarySeekPoint(offset: start, ns: ns, index: index)
    index += 1
    return ElementaryFrame(offset: start, size: Int(end - start), ns: ns, durationNs: frameNs, key: key && sawFrame, point: point)
  }
}

enum Vc1Stream {
  /// Whether [h] starts like an Advanced profile stream: a sequence header start code first.
  static func looksLike(_ h: [UInt8]) -> Bool {
    var i = 0
    while i < h.count, h[i] == 0, i < 64 { i += 1 }
    return i >= 2 && i + 1 < h.count && h[i] == 1 && h[i + 1] == 0x0F
  }

  static func open(_ source: MediaByteSource, reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    guard let head = source.read(0, Int(min(source.size, 1 << 20))) else { return nil }
    let b = [UInt8](head)
    // The configuration: the first sequence header with the entry point after it.
    var codes: [Int] = []
    var i = 0
    while i + 3 < b.count, codes.count < 64 {
      if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
        codes.append(i)
        i += 3
      } else {
        i += 1
      }
    }
    guard let seqAt = codes.first(where: { b[$0 + 3] == 0x0F }),
          let seq = Vc1SequenceHeader.parse(b[(seqAt + 4)...]) else { return nil }
    let configEnd = codes.first(where: { $0 > seqAt && b[$0 + 3] == 0x0D }) ?? b.count
    var track = MediaTrack()
    track.number = 1
    track.kind = .video
    track.codecId = VfwBitmapHeader.codecId
    track.fourCC = "WVC1"
    track.width = seq.width
    track.height = seq.height
    if let dw = seq.displayWidth, let dh = seq.displayHeight, dw != seq.width || dh != seq.height, dh > 0 {
      // The display size is the picture's shape at its coded height.
      track.displayWidth = Int((Double(dw) * Double(seq.height) / Double(dh)).rounded())
      track.displayHeight = seq.height
    }
    track.codecPrivate = vfwHeader(fourCC: "WVC1", width: seq.width, height: seq.height, extraData: Data(b[seqAt..<configEnd]))
    let frameNs = ElementaryStreams.frameNs(rate: seq.rate, width: seq.width, height: seq.height)
    track.defaultDurationNs = frameNs
    return ElementaryStreams.reader(source, track: track, reopen: reopen) { Vc1Framer(source: $0, frameNs: frameNs) }
  }
}

// MARK: - RCV (VC-1 Simple / Main)

final class RcvFramer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let start: Int64
  private let timed: Bool
  private let frameNs: Int64?
  private var offset: Int64
  private var index: Int64 = 0

  /// [frameNs]: the stream's frame period; nil when the frames' own times count.
  init(source: MediaByteSource, start: Int64, timed: Bool, frameNs: Int64?) {
    bytes = ForwardBytes(source)
    self.start = start
    self.timed = timed
    self.frameNs = frameNs
    offset = start
  }

  func restart(at point: ElementarySeekPoint) {
    offset = point.offset < 0 ? start : point.offset
    index = point.offset < 0 ? 0 : point.index
  }

  func next() -> ElementaryFrame? {
    let header: Int64 = timed ? 8 : 4
    guard offset + header <= bytes.size, let word = bytes.u32le(offset) else { return nil }
    let size = word & 0x00FF_FFFF
    guard offset + header + Int64(size) <= bytes.size else { return nil }
    var ns = Bytes.mul(index, frameNs ?? 40_000_000)
    if frameNs == nil, timed, let ms = bytes.u32le(offset + 4) { ns = Bytes.mul(Int64(ms), 1_000_000) }
    let point = ElementarySeekPoint(offset: offset, ns: ns, index: index)
    var f = ElementaryFrame(offset: offset, size: Int(header) + size, ns: ns, durationNs: frameNs ?? 0,
                            key: word & 0x8000_0000 != 0, point: point)
    f.strip = Int(header)
    offset += header + Int64(size)
    index += 1
    return f
  }
}

enum RcvStream {
  /// The layout of an RCV header at the start of [h]: the extra data (STRUCT_C and what the writer
  /// put with it), the picture size, the frame rate (0: none), where frames start and whether they
  /// carry times.
  struct Header {
    let extraData: Data
    let width: Int
    let height: Int
    let rate: Int
    let firstFrame: Int64
    let timed: Bool
  }

  static func header(_ h: [UInt8]) -> Header? {
    guard h.count >= 20, h[3] == 0xC5 || h[3] == 0x85 else { return nil }
    let extra = Bytes.u32le(h, 4)
    guard extra >= 4, extra <= 64, 16 + extra <= h.count else { return nil }
    let height = Bytes.u32le(h, 8 + extra), width = Bytes.u32le(h, 12 + extra)
    guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
    var at = 16 + extra
    var rate = 0
    let v2 = h[3] & 0x40 != 0
    if v2 {
      // STRUCT_B: its size (12), the level / CBR / HRD buffer words and the frame rate.
      guard at + 16 <= h.count, Bytes.u32le(h, at) == 12 else { return nil }
      rate = Bytes.u32le(h, at + 12)
      at += 16
    }
    return Header(extraData: Data(h[8..<(8 + extra)]), width: width, height: height, rate: rate, firstFrame: Int64(at),
                  timed: v2)
  }

  static func open(_ source: MediaByteSource, header: Header, reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    var track = MediaTrack()
    track.number = 1
    track.kind = .video
    track.codecId = VfwBitmapHeader.codecId
    track.fourCC = "WMV3"
    track.width = header.width
    track.height = header.height
    track.codecPrivate = vfwHeader(fourCC: "WMV3", width: header.width, height: header.height, extraData: header.extraData)
    // A stated rate (not 0, not "unknown"); else the frames' own times when they rise, else the
    // raw-stream default.
    var frameNs: Int64?
    if header.rate > 0, header.rate < 1000 {
      frameNs = ElementaryStreams.frameNs(rate: Double(header.rate))
    } else if !header.timed || !framesAreTimed(source, header) {
      frameNs = ElementaryStreams.frameNs(rate: nil, width: header.width, height: header.height)
    }
    track.defaultDurationNs = frameNs
    return ElementaryStreams.reader(source, track: track, reopen: reopen) {
      RcvFramer(source: $0, start: header.firstFrame, timed: header.timed, frameNs: frameNs)
    }
  }

  /// Whether the first frames' times rise (writers that leave them 0 don't time the frames).
  private static func framesAreTimed(_ source: MediaByteSource, _ header: Header) -> Bool {
    let framer = RcvFramer(source: source, start: header.firstFrame, timed: true, frameNs: nil)
    var last: Int64 = -1
    for _ in 0..<8 {
      guard let f = framer.next() else { break }
      if f.ns <= last { return false }
      last = f.ns
    }
    return last > 0
  }
}

// MARK: - H.263

struct H263PictureHeader {
  let temporalReference: Int
  let intra: Bool
  /// The size from the source format, when this header carries it.
  let width: Int?
  let height: Int?
  /// The picture clock (Hz) from a custom picture clock frequency, when this header carries it.
  let clock: Double?

  /// The header whose picture start code begins [b] (byte aligned).
  static func parse(_ b: ArraySlice<UInt8>) -> H263PictureHeader? {
    var r = BitReader(Array(b.prefix(24)))
    guard r.read(22) == 0x20, let tr = r.read(8), r.read(1) == 1, r.read(1) == 0 else { return nil }
    _ = r.read(3) // split screen, document camera, freeze picture release
    guard let format = r.read(3), format != 0 else { return nil }
    let sizes = [1: (128, 96), 2: (176, 144), 3: (352, 288), 4: (704, 576), 5: (1408, 1152)]
    if format != 7 {
      guard let type = r.read(1) else { return nil }
      let size = sizes[format]
      return H263PictureHeader(temporalReference: tr, intra: type == 0, width: size?.0, height: size?.1, clock: nil)
    }
    // PLUSPTYPE (H.263 version 2).
    guard let ufep = r.read(3) else { return nil }
    var sourceFormat = 0
    var customClock = false
    if ufep == 1 {
      guard let f = r.read(3), let pcf = r.read(1) else { return nil }
      sourceFormat = f
      customClock = pcf == 1
      _ = r.read(14) // the optional modes, then 1 0 0 0
    }
    guard let type = r.read(3) else { return nil }
    _ = r.read(6) // RPR, RRU, rounding, 0 0 1
    var width: Int?, height: Int?
    if ufep == 1, let size = sizes[sourceFormat] { (width, height) = size }
    if r.read(1) == 1 { _ = r.read(2) } // CPM, PSBI
    if ufep == 1, sourceFormat == 6 {
      guard let par = r.read(4), let w = r.read(9), r.read(1) == 1, let h = r.read(9) else { return nil }
      width = (w + 1) * 4
      height = h * 4
      if par == 15 { _ = r.read(16) }
    }
    var clock: Double?
    if customClock, let conversion = r.read(1), let divisor = r.read(7), divisor > 0 {
      clock = 1_800_000 / (Double(divisor) * (conversion == 1 ? 1001 : 1000))
    }
    return H263PictureHeader(temporalReference: tr, intra: type == 0, width: width, height: height, clock: clock)
  }
}

/// Cuts an H.263 stream at its picture start codes; times from the temporal references.
final class H263Framer: ElementaryFramer {
  private let bytes: ForwardBytes
  private var clock: Double
  private var offset: Int64 = 0
  private var index: Int64 = 0
  /// Ticks of the picture clock since the start, and the last temporal reference.
  private var ticks: Int64 = 0
  private var lastReference = -1

  init(source: MediaByteSource, clock: Double) {
    bytes = ForwardBytes(source)
    self.clock = clock
  }

  func restart(at point: ElementarySeekPoint) {
    offset = max(point.offset, 0)
    index = point.offset < 0 ? 0 : point.index
    ticks = point.offset < 0 ? 0 : point.aux
    lastReference = -1
  }

  /// The next picture start code (byte aligned: 00 00 1000 00xx) at or after [from].
  private func nextPicture(from: Int64) -> Int64? {
    var i = from
    while i + 3 <= bytes.size {
      let window = bytes.bytes(i, 1 << 16)
      guard window.count >= 3 else { return nil }
      var found: Int?
      window.withUnsafeBufferPointer { w in
        var k = 0
        while k + 2 < w.count {
          if w[k + 2] & 0xFC == 0x80, w[k] == 0, w[k + 1] == 0 {
            found = k
            return
          }
          k += 1
        }
      }
      if let found { return i + Int64(found) }
      if i + Int64(window.count) >= bytes.size { return nil }
      i += Int64(window.count - 2)
    }
    return nil
  }

  func next() -> ElementaryFrame? {
    guard offset < bytes.size, let start = nextPicture(from: offset) else { return nil }
    let end = nextPicture(from: start + 3) ?? bytes.size
    offset = end
    let header = H263PictureHeader.parse(bytes.bytes(start, 24))
    if let c = header?.clock { clock = c }
    if let tr = header?.temporalReference {
      if lastReference >= 0 { ticks += Int64((tr - lastReference + 256) % 256) }
      lastReference = tr
    }
    let ns = clampedInt64(Double(ticks) * 1e9 / clock)
    let point = ElementarySeekPoint(offset: start, ns: ns, index: index, aux: ticks)
    index += 1
    return ElementaryFrame(offset: start, size: Int(end - start), ns: ns, durationNs: clampedInt64(1e9 / clock),
                           key: header?.intra ?? false, point: point)
  }
}

enum H263Stream {
  /// Whether [h] starts (after leading zeros or junk of a few bytes) with a picture start code.
  static func firstPicture(_ h: [UInt8]) -> Int? {
    var i = 0
    while i + 2 < min(h.count, 64) {
      if h[i] == 0, h[i + 1] == 0, h[i + 2] & 0xFC == 0x80,
         H263PictureHeader.parse(h[i...]) != nil { return i }
      i += 1
    }
    return nil
  }

  static func open(_ source: MediaByteSource, head h: [UInt8], reopen: (() -> MediaByteSource?)?) -> MediaReader? {
    guard let at = firstPicture(h), let first = H263PictureHeader.parse(h[at...]),
          let width = first.width, let height = first.height else { return nil }
    var track = MediaTrack()
    track.number = 1
    track.kind = .video
    track.codecId = "V_H263"
    track.width = width
    track.height = height
    let clock = first.clock ?? 30000.0 / 1001
    track.defaultDurationNs = clampedInt64(1e9 / clock)
    return ElementaryStreams.reader(source, track: track, reopen: reopen) { H263Framer(source: $0, clock: clock) }
  }
}

extension ElementaryStreams {
  /// A reader over a framer of [track]'s stream: the seek index built at once for small files,
  /// else on a background pass (the length estimated from the first frames until it is done).
  static func reader(_ source: MediaByteSource, track: MediaTrack, reopen: (() -> MediaByteSource?)?,
                     framer make: (MediaByteSource) -> ElementaryFramer) -> MediaReader? {
    let (readSource, passSource) = sources(source, reopen: reopen)
    let framer = make(readSource)
    guard let first = framer.next() else { return nil }
    framer.restart(at: ElementarySeekPoint(offset: -1, ns: 0))
    let index = ElementarySeekIndex()
    var duration: Int64
    if source.size <= smallFile {
      duration = index.buildNow(with: make(passSource))
    } else {
      index.build(with: make(passSource))
      let probe = make(readSource)
      var frames = 0
      var end: Int64 = first.offset
      var lastNs: Int64 = 0
      while frames < 120, let f = probe.next() {
        frames += 1
        end = f.offset + Int64(f.size)
        lastNs = Bytes.add(f.ns, f.durationNs)
      }
      duration = end > 0 ? clampedInt64(Double(source.size) / Double(end) * Double(lastNs)) : 0
    }
    return ElementaryStreamReader(container: .elementary, track: track, durationNs: duration, framer: framer, index: index,
                                  packetizer: ElementaryPacketizer(source: readSource, track: track))
  }
}
