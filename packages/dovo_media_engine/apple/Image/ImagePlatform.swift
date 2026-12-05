// What the image engine (the core's dovo_img_* interface) leaves to the system: HEIC read and
// written through ImageIO (the hardware HEVC codec), subject masks from Vision, and text laid out
// by Core Text into outlines. install() hands the core a table of C functions, so the Dart layer
// keeps one binding (the core's) and these stay referenced in a release build.

import Accelerate
import CoreGraphics
import CoreText
import DovoCore
import Foundation
import ImageIO
import Vision

public enum ImagePlatform {
  /// Registers the platform's functions with the core (once per process is enough; later calls
  /// replace the table with the same one).
  public static func install() {
    var table = DovoImgPlatform(
      decode: { data, len, maxPixels, out, orientation, icc in
        ImagePlatform.decode(data, len, maxPixels, out, orientation, icc)
      },
      encode_heic: { picture, icc, iccLen, carrier, carrierLen, quality, out in
        ImagePlatform.encodeHeic(picture, icc, iccLen, carrier, carrierLen, quality, out)
      },
      subject_matte: { picture, out in
        ImagePlatform.subjectMatte(picture, out)
      },
      text_path: { text, textLen, font, fontLen, size, maxWidth, align, out in
        ImagePlatform.textPath(text, textLen, font, fontLen, size, maxWidth, align, out)
      })
    dovo_img_set_platform(&table)
  }

  // MARK: - HEIC

  static func decode(
    _ data: UnsafePointer<UInt8>?, _ len: Int, _ maxPixels: UInt64, _ out: UnsafeMutablePointer<DovoImgPixels>?,
    _ orientation: UnsafeMutablePointer<UInt32>?, _ icc: UnsafeMutablePointer<DovoBuffer>?
  ) -> Int32 {
    guard let data, let out else { return 1 }
    let bytes = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: data), count: len, deallocator: .none)
    guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { return 1 }
    let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
    let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
    var image: CGImage?
    if maxPixels > 0, width > 0, height > 0, UInt64(width) * UInt64(height) > maxPixels {
      // A smaller copy, as stored (the transform is the core's to apply).
      let scale = (Double(maxPixels) / Double(width * height)).squareRoot()
      let side = max(1, Int(Double(max(width, height)) * scale))
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: side,
        kCGImageSourceCreateThumbnailWithTransform: false,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    } else {
      image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
    guard let image else { return 1 }
    let space = ImageBridge.renderSpace(of: image)
    guard let pixels = ImageBridge.pixels(of: image, in: space) else { return 1 }
    out.pointee = pixels
    orientation?.pointee = props[kCGImagePropertyOrientation] as? UInt32 ?? 1
    if let icc, let profile = space.copyICCData() as Data?, space.name != CGColorSpace.sRGB {
      icc.pointee = ImageBridge.buffer(profile)
    }
    return 0
  }

  static func encodeHeic(
    _ picture: UnsafePointer<DovoImgPixels>?, _ icc: UnsafePointer<UInt8>?, _ iccLen: Int,
    _ carrier: UnsafePointer<UInt8>?, _ carrierLen: Int, _ quality: UInt8, _ out: UnsafeMutablePointer<DovoBuffer>?
  ) -> Int32 {
    guard let picture, let out else { return 1 }
    let p = picture.pointee
    var space: CGColorSpace?
    if let icc, iccLen > 0 {
      space = CGColorSpace(iccData: Data(bytes: icc, count: iccLen) as CFData)
    }
    guard let image = ImageBridge.image(of: p, in: space) else { return 1 }
    let file = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(file, "public.heic" as CFString, 1, nil) else { return 1 }
    let options = [kCGImageDestinationLossyCompressionQuality: Double(quality) / 100] as CFDictionary
    var metadata: CGImageMetadata?
    if let carrier, carrierLen > 0 {
      let bytes = Data(bytes: carrier, count: carrierLen)
      if let source = CGImageSourceCreateWithData(bytes as CFData, nil) {
        metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
      }
    }
    if let metadata {
      CGImageDestinationAddImageAndMetadata(destination, image, metadata, options)
    } else {
      CGImageDestinationAddImage(destination, image, options)
    }
    guard CGImageDestinationFinalize(destination) else { return 1 }
    out.pointee = ImageBridge.buffer(file as Data)
    return 0
  }

  // MARK: - Subjects

  static func subjectMatte(_ picture: UnsafePointer<DovoImgPixels>?, _ out: UnsafeMutablePointer<DovoImgPixels>?) -> Int32 {
    guard let picture, let out, let image = ImageBridge.image(of: picture.pointee, in: nil) else { return 1 }
    let (width, height) = (Int(picture.pointee.width), Int(picture.pointee.height))
    let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
    let matte = dovo_img_pixels_new(UInt32(width), UInt32(height), 1)
    guard let target = matte.ptr else { return 1 }
    // Nothing found leaves the matte empty (no subject); Vision failing (the simulator has no
    // Neural Engine for it) is a failure.
    do {
      if #available(iOS 17.0, *) {
        // Every foreground instance: people, animals and objects.
        let request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request])
        if let result = request.results?.first {
          let mask = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
          guard ImageBridge.copyMatte(mask, into: target, width: width, height: height) else { throw CocoaError(.coderInvalidValue) }
        }
      } else {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try handler.perform([request])
        if let mask = request.results?.first?.pixelBuffer {
          guard ImageBridge.copyMatte(mask, into: target, width: width, height: height) else { throw CocoaError(.coderInvalidValue) }
        }
      }
    } catch {
      dovo_img_pixels_free(matte)
      return 1
    }
    out.pointee = matte
    return 0
  }

  // MARK: - Text

  static func textPath(
    _ text: UnsafePointer<UInt8>?, _ textLen: Int, _ font: UnsafePointer<UInt8>?, _ fontLen: Int,
    _ size: Double, _ maxWidth: Double, _ align: Int32, _ out: UnsafeMutablePointer<DovoBuffer>?
  ) -> Int32 {
    guard let out, size > 0 else { return 1 }
    let string = text.map { String(decoding: UnsafeBufferPointer(start: $0, count: textLen), as: UTF8.self) } ?? ""
    let name = font.map { String(decoding: UnsafeBufferPointer(start: $0, count: fontLen), as: UTF8.self) } ?? ""
    let ctFont = TextOutlines.font(name, size: size)
    guard let commands = TextOutlines.outlines(string, font: ctFont, maxWidth: maxWidth, align: align) else { return 1 }
    out.pointee = ImageBridge.buffer(commands)
    return 0
  }
}

/// Pictures between the core's packed 8-bit samples and Core Graphics.
public enum ImageBridge {
  /// The space a decoded picture is drawn in: its own when RGB and drawable, else sRGB.
  static func renderSpace(of image: CGImage) -> CGColorSpace {
    if let space = image.colorSpace, space.model == .rgb, space.supportsOutput {
      return space
    }
    return CGColorSpace(name: CGColorSpace.sRGB)!
  }

  /// RGBA with straight alpha, in `space`, in pixels the core owns.
  public static func pixels(of image: CGImage, in space: CGColorSpace) -> DovoImgPixels? {
    let (width, height) = (image.width, image.height)
    let pixels = dovo_img_pixels_new(UInt32(width), UInt32(height), 4)
    guard let ptr = pixels.ptr,
      let context = CGContext(
        data: ptr, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else {
      dovo_img_pixels_free(pixels)
      return nil
    }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    if image.alphaInfo != .none, image.alphaInfo != .noneSkipLast, image.alphaInfo != .noneSkipFirst {
      var buffer = vImage_Buffer(data: ptr, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
      vImageUnpremultiplyData_RGBA8888(&buffer, &buffer, vImage_Flags(kvImageNoFlags))
    }
    return pixels
  }

  /// A CGImage of the core's gray or RGBA (straight alpha) pixels, copied; `space` nil: sRGB (or
  /// gray gamma 2.2).
  public static func image(of p: DovoImgPixels, in space: CGColorSpace?) -> CGImage? {
    guard let ptr = p.ptr, p.width > 0, p.height > 0, p.channels == 1 || p.channels == 4 else { return nil }
    let (width, height, channels) = (Int(p.width), Int(p.height), Int(p.channels))
    let count = width * height * channels
    guard p.len >= count else { return nil }
    let gray = channels == 1
    let space =
      space.flatMap { ($0.model == .monochrome) == gray ? $0 : nil }
      ?? CGColorSpace(name: gray ? CGColorSpace.genericGrayGamma2_2 : CGColorSpace.sRGB)!
    // Opaque pictures are written without an alpha plane.
    var opaque = true
    if !gray {
      for i in stride(from: 3, to: count, by: 4) where ptr[i] != 255 {
        opaque = false
        break
      }
    }
    let alpha: CGImageAlphaInfo = gray ? .none : (opaque ? .noneSkipLast : .last)
    guard let provider = CGDataProvider(data: Data(bytes: ptr, count: count) as CFData) else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8 * channels, bytesPerRow: width * channels,
      space: space, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue), provider: provider, decode: nil,
      shouldInterpolate: true, intent: .defaultIntent)
  }

  /// Bytes the core owns.
  static func buffer(_ data: Data) -> DovoBuffer {
    let b = dovo_img_buffer_new(data.count)
    if let ptr = b.ptr, b.len == data.count {
      data.copyBytes(to: ptr, count: data.count)
    }
    return b
  }

  /// A Vision mask (8-bit or 32-bit float, any size) scaled into a `width` x `height` gray matte.
  static func copyMatte(_ mask: CVPixelBuffer, into target: UnsafeMutablePointer<UInt8>, width: Int, height: Int) -> Bool {
    CVPixelBufferLockBaseAddress(mask, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(mask) else { return false }
    let (mw, mh) = (CVPixelBufferGetWidth(mask), CVPixelBufferGetHeight(mask))
    let rowBytes = CVPixelBufferGetBytesPerRow(mask)
    var eight = [UInt8](repeating: 0, count: mw * mh)
    switch CVPixelBufferGetPixelFormatType(mask) {
    case kCVPixelFormatType_OneComponent8:
      for y in 0..<mh {
        memcpy(&eight[y * mw], base + y * rowBytes, mw)
      }
    case kCVPixelFormatType_OneComponent32Float:
      for y in 0..<mh {
        let row = (base + y * rowBytes).assumingMemoryBound(to: Float.self)
        for x in 0..<mw {
          eight[y * mw + x] = UInt8(max(0, min(255, row[x] * 255 + 0.5)))
        }
      }
    default:
      return false
    }
    return eight.withUnsafeMutableBytes { from in
      var src = vImage_Buffer(data: from.baseAddress, height: vImagePixelCount(mh), width: vImagePixelCount(mw), rowBytes: mw)
      var dst = vImage_Buffer(data: target, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
      return vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError
    }
  }
}

/// Text set by Core Text, as outlines in the core's path commands.
enum TextOutlines {
  /// A font file's path, a font's name, or the system font (empty).
  static func font(_ name: String, size: Double) -> CTFont {
    if name.hasPrefix("/"),
      let descriptors = CTFontManagerCreateFontDescriptorsFromURL(URL(fileURLWithPath: name) as CFURL) as? [CTFontDescriptor],
      let first = descriptors.first
    {
      return CTFontCreateWithFontDescriptor(first, size, nil)
    }
    if !name.isEmpty {
      return CTFontCreateWithName(name as CFString, size, nil)
    }
    return CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
  }

  /// Count u32, then per command a verb u8 and its f64 values: 0 move, 1 line, 2 quad, 3 cubic,
  /// 4 close; y down, the first line's top at 0.
  static func outlines(_ text: String, font: CTFont, maxWidth: Double, align: Int32) -> Data? {
    var alignment: CTTextAlignment = align == 1 ? .center : (align == 2 ? .right : .natural)
    let style = withUnsafeBytes(of: &alignment) { raw in
      var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: raw.baseAddress!)
      return CTParagraphStyleCreate(&setting, 1)
    }
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
    ]
    let string = NSAttributedString(string: text, attributes: attributes)
    let setter = CTFramesetterCreateWithAttributedString(string)
    let limit = maxWidth > 0 ? maxWidth : Double(CGFloat.greatestFiniteMagnitude)
    let fit = CTFramesetterSuggestFrameSizeWithConstraints(
      setter, CFRange(location: 0, length: 0), nil, CGSize(width: limit, height: .greatestFiniteMagnitude), nil)
    let frameSize = CGSize(width: maxWidth > 0 ? maxWidth : ceil(fit.width), height: ceil(fit.height) + 1)
    let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: CGRect(origin: .zero, size: frameSize), transform: nil), nil)
    let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
    var origins = [CGPoint](repeating: .zero, count: lines.count)
    CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)

    var out = Data(count: 4)
    var count: UInt32 = 0
    func put(_ verb: UInt8, _ points: [CGPoint]) {
      out.append(verb)
      for p in points {
        var x = Double(p.x).bitPattern.littleEndian
        var y = Double(frameSize.height - p.y).bitPattern.littleEndian
        withUnsafeBytes(of: &x) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &y) { out.append(contentsOf: $0) }
      }
      count += 1
    }
    for (line, origin) in zip(lines, origins) {
      for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
        let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName].map { $0 as! CTFont } ?? font
        let n = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: n)
        var positions = [CGPoint](repeating: .zero, count: n)
        CTRunGetGlyphs(run, CFRange(location: 0, length: n), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: n), &positions)
        for (glyph, position) in zip(glyphs, positions) {
          var at = CGAffineTransform(translationX: origin.x + position.x, y: origin.y + position.y)
          guard let path = CTFontCreatePathForGlyph(runFont, glyph, &at) else { continue }
          path.applyWithBlock { element in
            let e = element.pointee
            switch e.type {
            case .moveToPoint: put(0, [e.points[0]])
            case .addLineToPoint: put(1, [e.points[0]])
            case .addQuadCurveToPoint: put(2, [e.points[0], e.points[1]])
            case .addCurveToPoint: put(3, [e.points[0], e.points[1], e.points[2]])
            case .closeSubpath: put(4, [])
            @unknown default: break
            }
          }
        }
      }
    }
    withUnsafeBytes(of: count.littleEndian) { out.replaceSubrange(0..<4, with: $0) }
    return out
  }
}
