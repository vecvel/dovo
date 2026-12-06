// Saves, for each picture, what the cut-out asks the platform for, as the app gets it on iOS: the
// picture (RGBA), the subject's matte and the text lines (gray, 255 inside each line), all PAM.
//
// Usage: platform_masks <out dir> <picture>...
import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Vision

func pam(_ path: String, _ w: Int, _ h: Int, _ depth: Int, _ bytes: [UInt8]) {
  let tuple = depth == 4 ? "RGB_ALPHA" : "GRAYSCALE"
  var data = Data("P7\nWIDTH \(w)\nHEIGHT \(h)\nDEPTH \(depth)\nMAXVAL 255\nTUPLTYPE \(tuple)\nENDHDR\n".utf8)
  data.append(contentsOf: bytes)
  FileManager.default.createFile(atPath: path, contents: data)
}

func rgba(_ image: CGImage) -> [UInt8] {
  let (w, h) = (image.width, image.height)
  var px = [UInt8](repeating: 0, count: w * h * 4)
  let ctx = CGContext(
    data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
  return px
}

/// The mask scaled to the picture's size, 8-bit.
func scaled(_ buffer: CVPixelBuffer, _ w: Int, _ h: Int) -> [UInt8] {
  CVPixelBufferLockBaseAddress(buffer, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
  let (mw, mh, stride) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), CVPixelBufferGetBytesPerRow(buffer))
  let base = CVPixelBufferGetBaseAddress(buffer)!
  let float = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float
  var small = [UInt8](repeating: 0, count: mw * mh)
  for y in 0..<mh {
    for x in 0..<mw {
      small[y * mw + x] = float
        ? UInt8(max(0, min(255, (base + y * stride).assumingMemoryBound(to: Float.self)[x] * 255 + 0.5)))
        : (base + y * stride).assumingMemoryBound(to: UInt8.self)[x]
    }
  }
  var out = [UInt8](repeating: 0, count: w * h)
  small.withUnsafeMutableBytes { from in
    out.withUnsafeMutableBytes { to in
      var src = vImage_Buffer(data: from.baseAddress, height: vImagePixelCount(mh), width: vImagePixelCount(mw), rowBytes: mw)
      var dst = vImage_Buffer(data: to.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
      _ = vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
    }
  }
  return out
}

let args = CommandLine.arguments
guard args.count > 2 else {
  FileHandle.standardError.write("usage: platform_masks <out dir> <picture>...\n".data(using: .utf8)!)
  exit(2)
}
let out = args[1]
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for path in args.dropFirst(2) {
  let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)!
  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
  let (w, h) = (image.width, image.height)
  let stem = "\(out)/\(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)"
  let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
  let subject = VNGenerateForegroundInstanceMaskRequest()
  let text = VNRecognizeTextRequest()
  text.recognitionLevel = .accurate
  text.usesLanguageCorrection = false
  try handler.perform([subject, text])
  var matte = [UInt8](repeating: 0, count: w * h)
  if let found = subject.results?.first {
    matte = scaled(try found.generateScaledMaskForImage(forInstances: found.allInstances, from: handler), w, h)
  }
  // Vision's points and the context's both start at the bottom left, so the rows come out top first.
  var lines = [UInt8](repeating: 0, count: w * h)
  let ctx = CGContext(
    data: &lines, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
  ctx.setFillColor(gray: 1, alpha: 1)
  for line in text.results ?? [] {
    let corners = [line.topLeft, line.topRight, line.bottomRight, line.bottomLeft]
      .map { CGPoint(x: $0.x * Double(w), y: $0.y * Double(h)) }
    ctx.addLines(between: corners)
    ctx.closePath()
    ctx.fillPath()
  }
  pam("\(stem).pam", w, h, 4, rgba(image))
  pam("\(stem).subject.pam", w, h, 1, matte)
  pam("\(stem).text.pam", w, h, 1, lines)
}
