// OWNER: NAT-07
//
// Compressed audio carried as IEC 61937 bursts inside 16-bit stereo PCM (a WAV file recorded from
// an S/PDIF or HDMI output, or written for one): each burst starts with the preamble words
// Pa = F872, Pb = 4E1F, then Pc (bits 0-4: the data type) and Pd (the payload length, in bits for
// most types, in bytes for E-AC-3), and the payload as 16-bit words in the PCM's byte order. A
// burst repeats every frame of the codec (6144 bytes for AC-3: 1536 stereo frames), so its offset
// in the data is its time.
//
// Data types read: AC-3 (1), E-AC-3 (21), MPEG-1/2 audio (4, 5, 8, 9), MPEG-2 AAC as ADTS (7) and
// DTS types I-III (11-13). Each burst becomes one packet, byte-swapped to the codec's own order.
// Seeking is arithmetic on the data offset followed by a search for the next preamble.
// Nothing is logged (rule 30).

import Foundation

enum Iec61937Stream {
  /// The frame kind of a burst data type, or nil when no decoder here takes it.
  static func kind(_ dataType: Int) -> AudioFrameKind? {
    switch dataType {
    case 1, 21: return .ac3
    case 4, 5, 8, 9: return .mpeg
    case 7: return .adts
    case 11, 12, 13: return .dts
    default: return nil
    }
  }

  /// The first burst within the first 64 KB of the data: its offset and data type.
  static func firstBurst(_ source: MediaByteSource, start: Int64, size: Int64) -> (offset: Int64, dataType: Int)? {
    guard let head = source.read(start, Int(min(size, 65536))) else { return nil }
    let b = [UInt8](head)
    var i = 0
    while i + 8 <= b.count {
      if b[i] == 0x72, b[i + 1] == 0xF8, b[i + 2] == 0x1F, b[i + 3] == 0x4E {
        return (start + Int64(i), Int(b[i + 4] & 0x1F))
      }
      i += 2
    }
    return nil
  }

  /// A reader for the bursts in [start, start + size) of a 16-bit stereo PCM file at [rate], or
  /// nil when the data holds none of a type decoded here.
  static func open(_ source: MediaByteSource, start: Int64, size: Int64, rate: Double) -> MediaReader? {
    guard rate > 0, let first = firstBurst(source, start: start, size: size), let kind = kind(first.dataType) else { return nil }
    let framer = Iec61937Framer(source: source, start: start, end: start + size, rate: rate)
    guard let frame = framer.next(), let payload = Iec61937Packetizer.swapped(source, frame) else { return nil }
    let parsed: AudioFrameHeader? = payload.withUnsafeBytes {
      if case .frame(let h) = AudioFrameParser.header(kind, $0, 0) { return h }
      return nil
    }
    guard let h = parsed else { return nil }
    var t = MediaTrack()
    t.number = 1
    t.kind = .audio
    t.codecId = h.codecId
    t.sampleRate = h.sampleRate
    t.channels = h.channels
    if kind == .adts { t.codecPrivate = h.config }
    if kind == .ac3, h.independent {
      payload.withUnsafeBytes { raw in
        var at = h.length
        while case .frame(let d) = AudioFrameParser.header(kind, raw, at), !d.independent {
          t.channels += max(d.channels - 2, 0)
          t.codecId = "A_EAC3"
          at += d.length
        }
      }
    }
    framer.restart(at: ElementarySeekPoint(offset: -1, ns: 0))
    return ElementaryStreamReader(container: .audioFile, track: t, durationNs: clampedInt64(Double(size / 4) * 1e9 / rate),
                                  framer: framer, index: nil, directSeek: { framer.point(atNs: $0) },
                                  packetizer: Iec61937Packetizer(source: source, track: t))
  }
}

/// Walks the bursts: each frame is one burst, its 8 preamble bytes stripped.
final class Iec61937Framer: ElementaryFramer {
  private let bytes: ForwardBytes
  private let start: Int64
  private let end: Int64
  private let rate: Double
  private var offset: Int64

  init(source: MediaByteSource, start: Int64, end: Int64, rate: Double) {
    bytes = ForwardBytes(source)
    self.start = start
    self.end = end
    self.rate = rate
    offset = start
  }

  private func ns(_ at: Int64) -> Int64 { clampedInt64(Double((at - start) / 4) * 1e9 / rate) }

  func point(atNs ns: Int64) -> ElementarySeekPoint {
    let frames = clampedInt64(Double(max(ns, 0)) * rate / 1e9)
    let at = min(start + Bytes.mul(frames, 4), max(start, end - 8))
    return ElementarySeekPoint(offset: at, ns: self.ns(at))
  }

  func restart(at point: ElementarySeekPoint) { offset = point.offset < 0 ? start : point.offset }

  func next() -> ElementaryFrame? {
    // The preamble sits on a 16-bit boundary of the data.
    if (offset - start) & 1 != 0 { offset += 1 }
    while offset + 8 <= end {
      let window = bytes.bytes(offset, 64 * 1024)
      guard window.count >= 8 else { return nil }
      var found: Int?
      window.withUnsafeBufferPointer { b in
        var i = 0
        while i + 8 <= b.count {
          if b[i] == 0x72, b[i + 1] == 0xF8, b[i + 2] == 0x1F, b[i + 3] == 0x4E {
            found = i
            return
          }
          i += 2
        }
      }
      guard let found else {
        offset += Int64(window.count - 6)
        continue
      }
      let at = offset + Int64(found)
      let w = Array(bytes.bytes(at + 4, 4))
      guard w.count == 4 else { return nil }
      let dataType = Int(w[0] & 0x1F)
      let length = Int(w[2]) | Int(w[3]) << 8
      // Pd counts bits, but bytes for E-AC-3; type 0 (null) and pauses carry no audio.
      let payload = dataType == 21 ? length : (length + 7) / 8
      let size = 8 + (payload + 1) & ~1
      offset = at + 8
      guard Iec61937Stream.kind(dataType) != nil, payload > 0, at + Int64(size) <= end else { continue }
      offset = at + Int64(size)
      let ns = self.ns(at)
      var f = ElementaryFrame(offset: at, size: 8 + payload, ns: ns, durationNs: 0, key: true,
                              point: ElementarySeekPoint(offset: at, ns: ns))
      f.strip = 8
      return f
    }
    return nil
  }
}

/// A burst's payload in the codec's byte order (the PCM words swapped).
final class Iec61937Packetizer: ElementaryPacketizer {
  static func swapped(_ source: MediaByteSource, _ frame: ElementaryFrame) -> Data? {
    let size = frame.size - frame.strip
    guard size > 0, size < 1 << 20, let data = source.read(frame.offset + Int64(frame.strip), (size + 1) & ~1) else { return nil }
    var b = [UInt8](data)
    var i = 0
    while i + 1 < b.count {
      b.swapAt(i, i + 1)
      i += 2
    }
    return Data(b.prefix(size))
  }

  override func packets(_ frame: ElementaryFrame, track number: Int) -> [MediaPacket] {
    guard let data = Self.swapped(source, frame) else { return [] }
    return [MediaPacket(track: number, ptsNs: frame.ns, durationNs: nil, keyframe: true, data: data)]
  }
}
