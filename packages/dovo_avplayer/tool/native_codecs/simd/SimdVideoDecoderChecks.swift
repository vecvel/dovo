// Whole-decoder checks of the video kernels: each test stream found on this Mac decodes through
// its software decoder with the kernels and with the Swift reference paths; every picture's
// planes must hash the same. Prints the decode times of both. Streams that are not present are
// skipped. DOVO_EXTRA_MEDIA names one more folder to search (for example locally made HD clips).

import CoreVideo
import Foundation

private let videoMediaRoot = ("~/Desktop/vecvel/dovo-test-media" as NSString).expandingTildeInPath

private let videoStreams = [
  "vp90-2-00-quantizer-00.webm",
  "vp90-2-00-quantizer-32.webm",
  "vp90-2-01-sharpness-5.webm",
  "vp90-2-02-size-66x66.webm",
  "vp90-2-06-bilinear.webm",
  "vp90-2-09-lf_deltas.webm",
  "vp90-2-tiling-pedestrian.webm",
  "vp91-2-04-yuv444.webm",
  "vp92-2-20-10bit-yuv420.webm",
  "vp93-2-20-12bit-yuv422.webm",
  "vp9_opus.webm",
  "wmv3.mkv",
  "vc1_advanced.mkv",
  "vc1_interlaced.mkv",
  "SA10143.mkv",
  "SMM0005.avi",
  "ilaced_twomv.mkv",
  "wmv1_wmav1.asf",
  "wmv2_wmav2.wmv",
  "wmv2_x8.wmv",
  "wmv8_x8intra.wmv",
  "mp43_wmav2.avi",
  "mpeg4_mp3.avi",
  "h263_aac.3gp",
  "flv1_mp3.flv",
  "mpeg2_mp2.ts",
  "mpeg1_mp2.mpg",
  "hd_mpeg4.avi",
  "hd_mpeg4_qpel.avi",
  "hd_msmpeg4.avi",
  "hd_wmv1.wmv",
  "hd_wmv2.wmv",
  "hd_vp9.webm",
]

/// The test stream named `name` anywhere under the media folder.
private func mediaFile(named name: String) -> String? {
  let roots = [videoMediaRoot] + (ProcessInfo.processInfo.environment["DOVO_EXTRA_MEDIA"].map { [$0] } ?? [])
  for root in roots {
    guard let walker = FileManager.default.enumerator(atPath: root) else { continue }
    while let relative = walker.nextObject() as? String {
      if (relative as NSString).lastPathComponent == name { return (root as NSString).appendingPathComponent(relative) }
    }
  }
  return nil
}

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
private func decodeVideo(_ path: String, kernels: Bool, threads: Bool) -> (hashes: [UInt64], ms: Double)? {
  let saved = NativeSimd.enabled, savedThreads = (Mpeg4VideoDecoder.frameThreading, Vc1Decoder.frameThreading)
  NativeSimd.enabled = kernels
  Mpeg4VideoDecoder.frameThreading = threads
  Vc1Decoder.frameThreading = threads
  defer {
    NativeSimd.enabled = saved
    (Mpeg4VideoDecoder.frameThreading, Vc1Decoder.frameThreading) = savedThreads
  }
  guard let reader = MediaReaders.open(URL(fileURLWithPath: path)),
        let track = reader.tracks.first(where: { $0.kind == .video }),
        let decoder = NativeVideoDecoders.make(for: track) else { return nil }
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
  // Each picture's content and its time, in output order.
  for picture in pictures { hashes.append(pictureHash(picture.pixels) ^ UInt64(bitPattern: picture.ptsNs) &* 0x9E37_79B9_7F4A_7C15) }
  return (hashes, ms)
}

func simdVideoDecoderChecks() -> [SimdCheck] {
  videoStreams.map { stream in
    SimdCheck(name: "video.\(stream)") {
      guard let path = mediaFile(named: stream) else {
        print("  \(stream): not on this Mac, skipped")
        return true
      }
      guard let reference = decodeVideo(path, kernels: false, threads: false),
            let kernel = decodeVideo(path, kernels: true, threads: false),
            let threaded = decodeVideo(path, kernels: true, threads: true) else {
        print("  \(stream): no software decoder for it, skipped")
        return true
      }
      for (name, run) in [("kernels", kernel), ("frame threads", threaded)] where run.hashes != reference.hashes {
        let common = min(reference.hashes.count, run.hashes.count)
        let first = (0..<common).first { reference.hashes[$0] != run.hashes[$0] } ?? common
        print("  \(stream): \(name) differ from picture \(first) (\(run.hashes.count) vs \(reference.hashes.count) pictures)")
        return false
      }
      print(String(format: "  %@: %d identical pictures; decode %.1f ms reference, %.1f ms kernels (x%.2f), %.1f ms threaded (x%.2f)",
                   (stream as NSString).lastPathComponent, kernel.hashes.count, reference.ms, kernel.ms,
                   reference.ms / max(kernel.ms, 0.001), threaded.ms, reference.ms / max(threaded.ms, 0.001)))
      return true
    }
  }
}
