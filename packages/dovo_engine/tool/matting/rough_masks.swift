// Saves the platform's subject matte for each picture, as the app gets it on iOS, as an 8-bit
// gray PNG of the picture's size: <out dir>/<picture's name>.png. Pictures that already have one
// are skipped.
//
// Usage: rough_masks <out dir> <list file, one picture path per line>
import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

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

func writePNG(_ path: String, _ w: Int, _ h: Int, _ gray: [UInt8]) {
  let provider = CGDataProvider(data: Data(gray) as CFData)!
  let image = CGImage(
    width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, image, nil)
  CGImageDestinationFinalize(dest)
}

let args = CommandLine.arguments
guard args.count == 3 else {
  FileHandle.standardError.write("usage: rough_masks <out dir> <list file>\n".data(using: .utf8)!)
  exit(2)
}
try FileManager.default.createDirectory(atPath: args[1], withIntermediateDirectories: true)
let paths = try String(contentsOfFile: args[2], encoding: .utf8).split(separator: "\n").map(String.init)
var done = 0
for path in paths {
  let out = "\(args[1])/\(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent).png"
  done += 1
  if FileManager.default.fileExists(atPath: out) { continue }
  autoreleasepool {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return }
    let (w, h) = (image.width, image.height)
    let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
    let request = VNGenerateForegroundInstanceMaskRequest()
    var matte = [UInt8](repeating: 0, count: w * h)
    if (try? handler.perform([request])) != nil, let found = request.results?.first,
      let buffer = try? found.generateScaledMaskForImage(forInstances: found.allInstances, from: handler)
    {
      matte = scaled(buffer, w, h)
    }
    writePNG(out, w, h, matte)
  }
  if done % 500 == 0 { print("\(done)/\(paths.count)") }
}
