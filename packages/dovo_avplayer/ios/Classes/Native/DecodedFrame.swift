// OWNER: NAT-09
//
// Pictures of the classic, archival and game video decoders (docs/v1.2/player/NATIVE_ENGINE.md,
// "Classic, pro and game video"): each decoder reconstructs into the sample layout its format codes
// (planar Y'CbCr at any subsampling and depth, planar RGB, packed ARGB, 15-bit RGB) and hands a
// `DecodedFrame` out. One converter turns that into what the display layer takes: the bi-planar
// Y'CbCr buffers of `NativePicturePool` (8- or 10-bit, 4:2:0 / 4:2:2 / 4:4:4) for Y'CbCr sources and
// 32-bit BGRA for RGB sources (alpha kept). Lossless checks read the frame itself, before any
// conversion, so they see exactly the samples the bitstream defines.

import CoreVideo
import Foundation

/// A decoded picture in its codec's own layout.
struct DecodedFrame {
  enum Layout: Equatable {
    /// Y', Cb, Cr (and alpha) planes; chroma subsampled by 2^shiftX horizontally, 2^shiftY vertically.
    case yuv(shiftX: Int, shiftY: Int)
    /// One luma plane (and alpha).
    case gray
    /// G, B, R (and alpha) planes.
    case gbr
    /// One plane of 0xAARRGGBB words.
    case argb
    /// One plane of 0RRRRRGGGGGBBBBB words.
    case rgb15
  }

  var layout: Layout
  var width: Int
  var height: Int
  /// Bits per sample (8 for the packed layouts).
  var depth = 8
  var hasAlpha = false
  /// The planes of 8-bit planar layouts, each `planeWidth(i) × planeHeight(i)` with no padding.
  var planes8: [[UInt8]] = []
  /// The planes of deeper planar layouts, and the one plane of `.rgb15`.
  var planes16: [[UInt16]] = []
  /// The one plane of `.argb`.
  var packed: [UInt32] = []
  /// Interlaced pictures name the field shown first.
  var fieldOrder = NativeFieldOrder.progressive
  /// The sample aspect ratio the bitstream signals (nil: square, or the container's).
  var pixelAspect: (Int, Int)?

  init(layout: Layout, width: Int, height: Int, depth: Int = 8, hasAlpha: Bool = false) {
    self.layout = layout
    self.width = width
    self.height = height
    self.depth = depth
    self.hasAlpha = hasAlpha
  }

  /// A frame with zeroed planes of the right sizes.
  static func blank(_ layout: Layout, width: Int, height: Int, depth: Int = 8, alpha: Bool = false) -> DecodedFrame {
    var f = DecodedFrame(layout: layout, width: width, height: height, depth: depth, hasAlpha: alpha)
    switch layout {
    case .argb: f.packed = [UInt32](repeating: 0, count: width * height)
    case .rgb15: f.planes16 = [[UInt16](repeating: 0, count: width * height)]
    default:
      for i in 0..<f.planeCount {
        let n = f.planeWidth(i) * f.planeHeight(i)
        if depth > 8 { f.planes16.append([UInt16](repeating: 0, count: n)) } else { f.planes8.append([UInt8](repeating: 0, count: n)) }
      }
    }
    return f
  }

  var planeCount: Int {
    switch layout {
    case .yuv, .gbr: return hasAlpha ? 4 : 3
    case .gray: return hasAlpha ? 2 : 1
    case .argb, .rgb15: return 1
    }
  }

  func planeWidth(_ i: Int) -> Int {
    if case .yuv(let sx, _) = layout, i == 1 || i == 2 { return (width + (1 << sx) - 1) >> sx }
    return width
  }

  func planeHeight(_ i: Int) -> Int {
    if case .yuv(_, let sy) = layout, i == 1 || i == 2 { return (height + (1 << sy) - 1) >> sy }
    return height
  }

  /// The raw samples, plane after plane, little-endian (for checks against a reference decode).
  func rawBytes() -> Data {
    var out = Data()
    switch layout {
    case .argb:
      packed.withUnsafeBytes { out.append(contentsOf: $0) }
    default:
      if depth > 8 || layout == .rgb15 {
        for p in planes16 { p.withUnsafeBytes { out.append(contentsOf: $0) } }
      } else {
        for p in planes8 { out.append(contentsOf: p) }
      }
    }
    return out
  }

  /// A short name of the layout (for the harness).
  var layoutName: String {
    let a = hasAlpha ? "a" : ""
    switch layout {
    case .yuv(let sx, let sy): return "yuv\(a) \(sx),\(sy) \(depth)-bit"
    case .gray: return "gray\(a) \(depth)-bit"
    case .gbr: return "gbr\(a) \(depth)-bit"
    case .argb: return "argb"
    case .rgb15: return "rgb15"
    }
  }
}

// MARK: - Decoder adapter

/// A frame decoder of one of these formats: packets in, frames out (in presentation order).
protocol FrameCodec: AnyObject {
  /// Decodes one packet; nil when it makes no picture (a skipped or broken frame).
  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame?
  /// Forgets the references (after a seek).
  func resetCodec()
  /// Codecs that reorder (B-frames) return frames with their own times through this instead.
  func decodeFrames(_ packet: Data, ptsNs: Int64, keyframe: Bool) -> [(DecodedFrame, Int64)]
  func flushFrames() -> [(DecodedFrame, Int64)]
}

extension FrameCodec {
  func decodeFrames(_ packet: Data, ptsNs: Int64, keyframe: Bool) -> [(DecodedFrame, Int64)] {
    decodeFrame(packet, keyframe: keyframe).map { [($0, ptsNs)] } ?? []
  }

  func flushFrames() -> [(DecodedFrame, Int64)] { [] }
}
