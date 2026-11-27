// OWNER: SHR-09
//
// The pictures Share on Wi-Fi serves next to the files (docs/v1.2/player/ENGINE_TODO.md §3B): a
// small preview of every item (a photo scaled down, a video's frame, a PDF's first page) for the
// browser page's grid and the other Dovo's list, and a large JPEG of a photo whose format the
// browser may not show (HEIC, RAW, TIFF). Made on demand with ImageIO, AVFoundation and
// CoreGraphics, and a video AVFoundation can't open (MKV, WebM, AVI, …) through the engine's own
// readers and decoders; JPEG out. Nothing is logged (rule 30).

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

enum NativeShareImages {
  /// A JPEG preview of [url] (an item of [kind]) at most [size] pixels on its long side, or nil
  /// when there is nothing to show (a document other than a PDF, a video no decoder reads).
  static func preview(of url: URL, kind: NativeShareServer.Item.Kind, size: Int) -> Data? {
    switch kind {
    case .photo:
      return photo(url, size: size)
    case .video:
      return (videoFrame(url, size: size) ?? engineFrame(url, size: size)).flatMap { jpeg($0, quality: 0.75) }
    case .document:
      guard url.pathExtension.lowercased() == "pdf" else { return nil }
      return pdfPage(url, size: size).flatMap { jpeg($0, quality: 0.8) }
    }
  }

  /// The photo at [url] as a JPEG at most [size] pixels on its long side, turned upright.
  static func photo(_ url: URL, size: Int) -> Data? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: size,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return jpeg(image, quality: 0.82)
  }

  private static func videoFrame(_ url: URL, size: Int) -> CGImage? {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: size, height: size)
    generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
    generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
    let done = DispatchSemaphore(value: 0)
    var frame: CGImage?
    // A second in, past a fade from black; the first frame when the video is shorter.
    let times = [CMTime(seconds: 1, preferredTimescale: 600), .zero].map { NSValue(time: $0) }
    var left = times.count
    generator.generateCGImagesAsynchronously(forTimes: times) { _, image, _, _, _ in
      if frame == nil, let image { frame = image }
      left -= 1
      if left == 0 { done.signal() }
    }
    if done.wait(timeout: .now() + 10) == .timedOut { generator.cancelAllCGImageGeneration() }
    return frame
  }

  /// A frame the engine decodes (any container its readers know), for videos AVFoundation can't open.
  /// (The player is iOS code; the Mac checks build without it.)
  private static func engineFrame(_ url: URL, size: Int) -> CGImage? {
    #if canImport(UIKit)
    guard let data = NativePlayer.thumbnail(url: url, maxPixels: size),
          let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
    #else
    return nil
    #endif
  }

  private static func pdfPage(_ url: URL, size: Int) -> CGImage? {
    guard let document = CGPDFDocument(url as CFURL), !document.isEncrypted || document.unlockWithPassword(""),
          let page = document.page(at: 1) else { return nil }
    let box = page.getBoxRect(.cropBox)
    guard box.width > 0, box.height > 0 else { return nil }
    let scale = CGFloat(size) / max(box.width, box.height)
    let width = max(1, Int(box.width * scale)), height = max(1, Int(box.height * scale))
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: -box.minX, y: -box.minY)
    context.drawPDFPage(page)
    return context.makeImage()
  }

  private static func jpeg(_ image: CGImage, quality: Double) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
  }
}
