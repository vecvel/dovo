// OWNER: NAT-06
//
// Dovo's own motion-adaptive deinterlacer (docs/v1.2/player/NATIVE_ENGINE.md, step 5): a Metal
// compute kernel that turns a woven interlaced frame into progressive pictures, one per frame or
// one per field (field rate, the smooth motion interlaced video was shot with).
//
// For each output the lines of the kept field are copied; every missing line is rebuilt from
// - a temporal estimate: the average of the same line in the neighbouring fields of the missing
//   parity (the previous frame's and this frame's for the earlier field, this frame's and the next
//   frame's for the later one), right wherever the picture stands still;
// - an edge-directed spatial estimate: the average of the kept lines above and below along the
//   direction (up to two samples either way) whose three-sample neighbourhoods match best, so
//   diagonal edges stay clean where things move;
// - a motion measure from the temporal differences of both field parities, widened where the
//   temporal estimate disagrees with the kept lines around it (combing). The spatial estimate is
//   clamped into the band the motion measure allows around the temporal one: still areas keep full
//   vertical detail, moving ones are interpolated without combing.
//
// The kernel is compiled once per process from the source below (no shader library to bundle) and
// works on every bi-planar video format the picture pool and VideoToolbox hand out: 8-bit or
// 10-bit, 4:2:0, 4:2:2 or 4:4:4. Luma and chroma planes run through the same kernel (interlaced
// chroma alternates field by field like luma does).

import CoreVideo
import Foundation
import Metal

/// How interlaced pictures are shown.
enum NativeDeinterlaceMode {
  /// Woven as decoded (the display shows the fields' combing on motion).
  case off
  /// One progressive picture per frame (the frame's first field rebuilt to full height).
  case frameRate
  /// One progressive picture per field: twice the frame rate (three pictures for a frame that
  /// repeats its first field).
  case fieldRate
}

final class NativeDeinterlacer {
  /// One output: the field whose lines are kept (0 top, 1 bottom) and whether it is the frame's
  /// later field in time (it then takes its temporal estimate from the next frame).
  struct Field {
    let parity: Int
    let later: Bool
  }

  /// The GPU objects every deinterlacer shares (nil where Metal is unavailable).
  private final class Engine {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let kernel: MTLComputePipelineState

    init?() {
      guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
      let options = MTLCompileOptions()
      options.fastMathEnabled = true
      guard let library = try? device.makeLibrary(source: NativeDeinterlacer.source, options: options),
            let function = library.makeFunction(name: "dovo_deinterlace"),
            let kernel = try? device.makeComputePipelineState(function: function) else { return nil }
      self.device = device
      self.queue = queue
      self.kernel = kernel
    }
  }

  private static let engine = Engine()

  private let engine: Engine
  private let textureCache: CVMetalTextureCache
  private var pool: CVPixelBufferPool?
  private var poolWidth = 0
  private var poolHeight = 0
  private var poolFormat: OSType = 0

  /// Nil where the device has no Metal (interlaced pictures are then shown woven).
  init?() {
    guard let engine = Self.engine else { return nil }
    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, engine.device, nil, &cache) == kCVReturnSuccess,
          let cache else { return nil }
    self.engine = engine
    textureCache = cache
  }

  /// Whether [format] is one the kernel reads and writes.
  static func handles(_ format: OSType) -> Bool { planeFormats(format) != nil }

  /// Progressive pictures for [fields] of [current], with [previous] and [next] (the neighbouring
  /// frames in display order, nil at a start or an end) as temporal references. Nil when the
  /// pictures can't be processed (the caller then shows [current] as it is).
  func render(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
              fields: [Field]) -> [CVPixelBuffer]? {
    let format = CVPixelBufferGetPixelFormatType(current)
    guard !fields.isEmpty, let planes = Self.planeFormats(format) else { return nil }
    let width = CVPixelBufferGetWidth(current), height = CVPixelBufferGetHeight(current)
    @inline(__always) func compatible(_ other: CVPixelBuffer?) -> CVPixelBuffer {
      guard let other, CVPixelBufferGetPixelFormatType(other) == format, CVPixelBufferGetWidth(other) == width,
            CVPixelBufferGetHeight(other) == height else { return current }
      return other
    }
    let prev = compatible(previous), nxt = compatible(next)
    var keep: [CVMetalTexture] = []
    func textures(_ buffer: CVPixelBuffer) -> [MTLTexture]? {
      var out: [MTLTexture] = []
      for (plane, pixelFormat) in planes.enumerated() {
        var made: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
          kCFAllocatorDefault, textureCache, buffer, nil, pixelFormat,
          CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane,
          &made) == kCVReturnSuccess, let made, let texture = CVMetalTextureGetTexture(made) else { return nil }
        keep.append(made)
        out.append(texture)
      }
      return out
    }
    guard let prevT = textures(prev), let curT = textures(current), let nextT = textures(nxt),
          let commands = engine.queue.makeCommandBuffer(),
          let encoder = commands.makeComputeCommandEncoder() else { return nil }
    let attachments = CVBufferCopyAttachments(current, .shouldPropagate)
    var outputs: [CVPixelBuffer] = []
    encoder.setComputePipelineState(engine.kernel)
    let threads = MTLSize(width: 16, height: 16, depth: 1)
    for field in fields {
      guard let output = make(width: width, height: height, format: format), let outT = textures(output) else {
        encoder.endEncoding()
        return nil
      }
      if let attachments { CVBufferSetAttachments(output, attachments, .shouldPropagate) }
      CVBufferSetAttachment(output, kCVImageBufferFieldCountKey, 1 as CFNumber, .shouldPropagate)
      CVBufferRemoveAttachment(output, kCVImageBufferFieldDetailKey)
      var params = SIMD2<UInt32>(UInt32(field.parity), field.later ? 1 : 0)
      for plane in 0..<planes.count {
        encoder.setTexture(prevT[plane], index: 0)
        encoder.setTexture(curT[plane], index: 1)
        encoder.setTexture(nextT[plane], index: 2)
        encoder.setTexture(outT[plane], index: 3)
        encoder.setBytes(&params, length: MemoryLayout<SIMD2<UInt32>>.size, index: 0)
        let w = outT[plane].width, h = outT[plane].height
        encoder.dispatchThreadgroups(MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1),
                                     threadsPerThreadgroup: threads)
      }
      outputs.append(output)
    }
    encoder.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    withExtendedLifetime(keep) {}
    return commands.status == .completed ? outputs : nil
  }

  /// Lets the texture cache drop textures of buffers no longer in use (after a seek).
  func flush() {
    CVMetalTextureCacheFlush(textureCache, 0)
  }

  // MARK: - Private

  /// The texture format of each plane of [format], or nil for formats the kernel doesn't take.
  private static func planeFormats(_ format: OSType) -> [MTLPixelFormat]? {
    switch format {
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
         kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
         kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
      return [.r8Unorm, .rg8Unorm]
    case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
         kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
         kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
      return [.r16Unorm, .rg16Unorm]
    default:
      return nil
    }
  }

  private func make(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
    if pool == nil || width != poolWidth || height != poolHeight || format != poolFormat {
      let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: format,
        kCVPixelBufferWidthKey: width,
        kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        kCVPixelBufferMetalCompatibilityKey: true,
      ]
      let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 6]
      var made: CVPixelBufferPool?
      guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, attributes as CFDictionary,
                                    &made) == kCVReturnSuccess else { return nil }
      pool = made
      poolWidth = width
      poolHeight = height
      poolFormat = format
    }
    guard let pool else { return nil }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else { return nil }
    return buffer
  }

  /// The kernel. Samples are normalized, so 8-bit and 10-bit planes share it; one-channel (luma)
  /// textures read zeros in their unused channels, which then add nothing to the match scores.
  private static let source = """
  #include <metal_stdlib>
  using namespace metal;

  struct Params { uint parity; uint later; };

  static inline float4 at(texture2d<float, access::read> t, int x, int y, int w) {
    return t.read(uint2(clamp(x, 0, w - 1), y));
  }

  static inline float score(float4 a, float4 b) {
    float4 d = abs(a - b);
    return d.x + d.y + d.z;
  }

  kernel void dovo_deinterlace(texture2d<float, access::read> prev [[texture(0)]],
                               texture2d<float, access::read> cur [[texture(1)]],
                               texture2d<float, access::read> next [[texture(2)]],
                               texture2d<float, access::write> out [[texture(3)]],
                               constant Params& p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
    int w = int(out.get_width()), h = int(out.get_height());
    int x = int(gid.x), y = int(gid.y);
    if (x >= w || y >= h) return;
    if ((uint(y) & 1u) == p.parity) {
      out.write(cur.read(gid), gid);
      return;
    }
    // The kept lines around the missing one (mirrored inside the kept field at the edges), and the
    // missing field's lines two above and below.
    int up = y > 0 ? y - 1 : y + 1;
    int dn = y + 1 < h ? y + 1 : y - 1;
    int up2 = y > 1 ? y - 2 : y;
    int dn2 = y + 2 < h ? y + 2 : y;
    up = clamp(up, 0, h - 1);
    dn = clamp(dn, 0, h - 1);

    float4 c = at(cur, x, up, w), e = at(cur, x, dn, w);

    // Temporal estimate from the two fields of the missing parity around this one in time.
    bool later = p.later != 0;
    float4 ta = later ? at(cur, x, y, w) : at(prev, x, y, w);
    float4 tb = later ? at(next, x, y, w) : at(cur, x, y, w);
    float4 d = (ta + tb) * 0.5f;

    // Motion: how much the missing field changes, and how much the kept field changes against the
    // previous and the next frame.
    float4 motion = abs(ta - tb) * 0.5f;
    motion = max(motion, (abs(at(prev, x, up, w) - c) + abs(at(prev, x, dn, w) - e)) * 0.5f);
    motion = max(motion, (abs(at(next, x, up, w) - c) + abs(at(next, x, dn, w) - e)) * 0.5f);

    // Combing check: the temporal estimate against the kept lines and the missing field's lines
    // two away; where it sticks out of them, the band widens towards the spatial estimate.
    float4 b2 = later ? (at(cur, x, up2, w) + at(next, x, up2, w)) * 0.5f
                      : (at(prev, x, up2, w) + at(cur, x, up2, w)) * 0.5f;
    float4 f2 = later ? (at(cur, x, dn2, w) + at(next, x, dn2, w)) * 0.5f
                      : (at(prev, x, dn2, w) + at(cur, x, dn2, w)) * 0.5f;
    float4 hi = max(max(d - e, d - c), min(b2 - c, f2 - e));
    float4 lo = min(min(d - e, d - c), max(b2 - c, f2 - e));
    motion = max(max(motion, lo), -hi);

    // Edge-directed spatial estimate: vertical first, then one and two samples either way, the
    // farther direction only when the nearer one already matched better.
    float4 spatial = (c + e) * 0.5f;
    float best = score(at(cur, x - 1, up, w), at(cur, x - 1, dn, w)) + score(c, e)
               + score(at(cur, x + 1, up, w), at(cur, x + 1, dn, w)) - 1.0f / 256.0f;
    for (int dir = -1; dir <= 1; dir += 2) {
      for (int k = 1; k <= 2; ++k) {
        int o = dir * k;
        float s = score(at(cur, x + o - 1, up, w), at(cur, x - o - 1, dn, w))
                + score(at(cur, x + o, up, w), at(cur, x - o, dn, w))
                + score(at(cur, x + o + 1, up, w), at(cur, x - o + 1, dn, w));
        if (s >= best) break;
        best = s;
        spatial = (at(cur, x + o, up, w) + at(cur, x - o, dn, w)) * 0.5f;
      }
    }

    out.write(clamp(spatial, d - motion, d + motion), gid);
  }
  """
}
