// Whole-decoder checks of the video kernels: each test stream found on this Mac decodes through
// its software decoder with the kernels and with the Swift reference paths; every picture's
// planes must hash the same. Prints the decode times of both. Streams that are not present are
// skipped.

import CoreVideo
import Foundation

private let videoMediaRoot = ("~/Desktop/vecvel/dovo-test-media" as NSString).expandingTildeInPath

private let videoStreams = [
  "fate-suite/vp9-test-vectors/vp90-2-00-quantizer-00.webm",
  "fate-suite/vp9-test-vectors/vp90-2-00-quantizer-32.webm",
  "fate-suite/vp9-test-vectors/vp90-2-01-sharpness-5.webm",
  "fate-suite/vp9-test-vectors/vp90-2-02-size-66x66.webm",
  "fate-suite/vp9-test-vectors/vp90-2-06-bilinear.webm",
  "fate-suite/vp9-test-vectors/vp90-2-09-lf_deltas.webm",
  "fate-suite/vp9-test-vectors/vp90-2-tiling-pedestrian.webm",
  "fate-suite/vp9-test-vectors/vp91-2-04-yuv444.webm",
  "fate-suite/vp9-test-vectors/vp92-2-20-10bit-yuv420.webm",
  "fate-suite/vp9-test-vectors/vp93-2-20-12bit-yuv422.webm",
  "seeds/vp9_opus.webm",
  "seeds/wmv3.mkv",
  "seeds/vc1_advanced.mkv",
  "seeds/vc1_interlaced.mkv",
  "seeds/wmv1_wmav1.asf",
  "seeds/wmv2_wmav2.wmv",
  "seeds/wmv2_x8.wmv",
  "fate-suite/wmv8/wmv8_x8intra.wmv",
  "seeds/mp43_wmav2.avi",
  "seeds/mpeg4_mp3.avi",
  "seeds/h263_aac.3gp",
  "seeds/flv1_mp3.flv",
  "seeds/mpeg2_mp2.ts",
  "seeds/mpeg1_mp2.mpg",
]

/// FNV-1a over the visible bytes of every plane.
private func pictureHash(_ buffer: CVPixelBuffer) -> UInt64 {
  CVPixelBufferLockBaseAddress(buffer, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
  var h: UInt64 = 0xcbf2_9ce4_8422_2325
  func mix(_ base: UnsafeRawPointer, _ stride: Int, _ rowBytes: Int, _ rows: Int) {
    for y in 0..<rows {
      let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
      for x in 0..<rowBytes { h = (h ^ UInt64(row[x])) &* 0x100_0000_01b3 }
    }
  }
  let planes = CVPixelBufferGetPlaneCount(buffer)
  if planes == 0, let base = CVPixelBufferGetBaseAddress(buffer) {
    mix(base, CVPixelBufferGetBytesPerRow(buffer), CVPixelBufferGetBytesPerRow(buffer), CVPixelBufferGetHeight(buffer))
  }
  for p in 0..<planes {
    guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, p) else { continue }
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, p)
    mix(base, stride, stride, CVPixelBufferGetHeightOfPlane(buffer, p))
  }
  return h
}

/// The picture hashes of the first video track and the decode time in ms; nil when the file or
/// its software decoder is missing.
private func decodeVideo(_ path: String, kernels: Bool) -> (hashes: [UInt64], ms: Double)? {
  guard let reader = MediaReaders.open(URL(fileURLWithPath: path)),
        let track = reader.tracks.first(where: { $0.kind == .video }),
        let decoder = NativeVideoDecoders.make(for: track) else { return nil }
  let saved = NativeSimd.enabled
  NativeSimd.enabled = kernels
  defer { NativeSimd.enabled = saved }
  var packets: [MediaPacket] = []
  while packets.count < 400, let p = reader.nextPacket() {
    if p.track == track.number { packets.append(p) }
  }
  var hashes: [UInt64] = []
  let start = DispatchTime.now().uptimeNanoseconds
  var pictures: [NativePicture] = []
  for p in packets {
    pictures += decoder.decode(p.data, ptsNs: p.ptsNs, dtsNs: p.dtsNs, keyframe: p.keyframe)
  }
  pictures += decoder.flush()
  let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
  for picture in pictures { hashes.append(pictureHash(picture.pixels)) }
  return (hashes, ms)
}

func simdVideoDecoderChecks() -> [SimdCheck] {
  videoStreams.map { stream in
    SimdCheck(name: "video.\((stream as NSString).lastPathComponent)") {
      let path = (videoMediaRoot as NSString).appendingPathComponent(stream)
      guard FileManager.default.fileExists(atPath: path) else {
        print("  \(stream): not on this Mac, skipped")
        return true
      }
      guard let reference = decodeVideo(path, kernels: false), let kernel = decodeVideo(path, kernels: true) else {
        print("  \(stream): no software decoder for it, skipped")
        return true
      }
      guard reference.hashes == kernel.hashes else {
        let common = min(reference.hashes.count, kernel.hashes.count)
        let first = (0..<common).first { reference.hashes[$0] != kernel.hashes[$0] } ?? common
        print("  \(stream): pictures differ from picture \(first) (\(kernel.hashes.count) vs \(reference.hashes.count) pictures)")
        return false
      }
      print(String(format: "  %@: %d identical pictures; decode %.1f ms reference, %.1f ms kernels (x%.2f)",
                   (stream as NSString).lastPathComponent, kernel.hashes.count, reference.ms, kernel.ms,
                   reference.ms / max(kernel.ms, 0.001)))
      return true
    }
  }
}
