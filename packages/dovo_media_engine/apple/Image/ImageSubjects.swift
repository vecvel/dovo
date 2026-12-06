// The subject of a picture for the image engine (the core's subject_matte and subject_instances):
// Vision's mask of everything in front (people, animals, objects) and, from iOS 17, each of those
// things on its own, so a tap can keep some and drop the rest. Each matte is the picture's size,
// 255 on the subject. Also where the picture has text (text_regions), which the core keeps with the
// subject: subject models leave flat print out.
//
// The simulator can't run Vision's models (it has no Neural Engine for them): there the subject is
// what stands out from the colours along the picture's edge, split into the pieces that don't
// touch, so the tools that use subjects can be tried. Device builds don't contain that part.

import Accelerate
import CoreGraphics
import DovoCore
import Foundation
import Vision
import simd

enum ImageSubjects {
  /// The most things handed back on their own.
  static let maxThings = 16

  /// Whether each thing in front can be found on its own here.
  static var findsThings: Bool {
    #if targetEnvironment(simulator)
      return true
    #else
      if #available(iOS 17.0, *) { return true }
      return false
    #endif
  }

  /// The subject's matte into `out`: 0 on success.
  static func matte(_ picture: UnsafePointer<DovoImgPixels>?, _ out: UnsafeMutablePointer<DovoImgPixels>?) -> Int32 {
    stack(picture, out, things: false)
  }

  /// The subject's matte, then each thing's, stacked top to bottom into `out`: 0 on success.
  static func things(_ picture: UnsafePointer<DovoImgPixels>?, _ out: UnsafeMutablePointer<DovoImgPixels>?) -> Int32 {
    stack(picture, out, things: true)
  }

  /// Where the picture has text into `out`: a gray matte of its size, 255 over each line Vision
  /// reads (its quadrilateral, so tilted print is covered tightly); 0 on success.
  static func text(_ picture: UnsafePointer<DovoImgPixels>?, _ out: UnsafeMutablePointer<DovoImgPixels>?) -> Int32 {
    guard let picture, let out else { return 1 }
    let p = picture.pointee
    let (width, height) = (Int(p.width), Int(p.height))
    guard width > 0, height > 0, let image = ImageBridge.image(of: p, in: nil) else { return 1 }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    do {
      try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
    } catch {
      return 1
    }
    let made = dovo_img_pixels_new(UInt32(width), UInt32(height), 1)
    guard let target = made.ptr,
      let context = CGContext(
        data: target, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
    else {
      dovo_img_pixels_free(made)
      return 1
    }
    // Vision's points are 0..1 from the bottom left, as the context's are; its first memory row is
    // the picture's top, so no flip.
    context.setFillColor(gray: 1, alpha: 1)
    for line in request.results ?? [] {
      let corners = [line.topLeft, line.topRight, line.bottomRight, line.bottomLeft]
      context.addLines(between: corners.map { CGPoint(x: $0.x * Double(width), y: $0.y * Double(height)) })
      context.closePath()
    }
    context.fillPath()
    out.pointee = made
    return 0
  }

  private static func stack(_ picture: UnsafePointer<DovoImgPixels>?, _ out: UnsafeMutablePointer<DovoImgPixels>?, things: Bool) -> Int32 {
    guard let picture, let out else { return 1 }
    let p = picture.pointee
    let (width, height) = (Int(p.width), Int(p.height))
    guard width > 0, height > 0, let mattes = find(p, things: things) else { return 1 }
    let made = dovo_img_pixels_new(UInt32(width), UInt32(height * mattes.count), 1)
    guard let target = made.ptr else { return 1 }
    for (i, fill) in mattes.enumerated() where !fill(target + i * width * height) {
      dovo_img_pixels_free(made)
      return 1
    }
    out.pointee = made
    return 0
  }

  /// What writes a matte of the picture's size: the subject's, then (with `things`) each thing's.
  /// Nothing found is one empty matte; nil when the system failed.
  private typealias Fill = (UnsafeMutablePointer<UInt8>) -> Bool

  private static func find(_ p: DovoImgPixels, things: Bool) -> [Fill]? {
    let (width, height) = (Int(p.width), Int(p.height))
    #if targetEnvironment(simulator)
      guard let ptr = p.ptr, p.channels == 4 else { return nil }
      let mattes = ColourSplit.mattes(ptr, width: width, height: height, things: things ? maxThings : 0)
      return mattes.map { m in { target in m.withUnsafeBufferPointer { target.update(from: $0.baseAddress!, count: m.count) }; return true } }
    #else
      guard let image = ImageBridge.image(of: p, in: nil) else { return nil }
      let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
      do {
        if #available(iOS 17.0, *) {
          let request = VNGenerateForegroundInstanceMaskRequest()
          try handler.perform([request])
          guard let result = request.results?.first else { return [{ _ in true }] }
          let each = things ? Array(result.allInstances.prefix(maxThings)) : []
          let sets = [result.allInstances] + each.map { IndexSet(integer: $0) }
          return try sets.map { set in
            let mask = try result.generateScaledMaskForImage(forInstances: set, from: handler)
            return { target in ImageBridge.copyMatte(mask, into: target, width: width, height: height) }
          }
        }
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try handler.perform([request])
        guard let mask = request.results?.first?.pixelBuffer else { return [{ _ in true }] }
        return [{ target in ImageBridge.copyMatte(mask, into: target, width: width, height: height) }]
      } catch {
        return nil
      }
    #endif
  }
}

#if targetEnvironment(simulator)
  /// The subject as what stands out from the colours along the picture's edge (the simulator's
  /// stand-in for Vision): worked out on a small copy, each piece that doesn't touch another a
  /// thing of its own, grown back to the picture's size with soft edges.
  enum ColourSplit {
    static func mattes(_ rgba: UnsafePointer<UInt8>, width: Int, height: Int, things: Int) -> [[UInt8]] {
      let side = 160
      let k = max(1, max(width, height) / side)
      let (sw, sh) = (max(1, width / k), max(1, height / k))
      // The small copy: each pixel the average of its block.
      var small = [Float](repeating: 0, count: sw * sh * 3)
      for y in 0..<sh {
        for x in 0..<sw {
          var (r, g, b) = (Float(0), Float(0), Float(0))
          for yy in (y * k)..<min(height, y * k + k) {
            for xx in (x * k)..<min(width, x * k + k) {
              let i = (yy * width + xx) * 4
              r += Float(rgba[i])
              g += Float(rgba[i + 1])
              b += Float(rgba[i + 2])
            }
          }
          let n = Float(k * k)
          let o = (y * sw + x) * 3
          (small[o], small[o + 1], small[o + 2]) = (r / n, g / n, b / n)
        }
      }
      // The edge's colours, gathered into a few groups.
      var edge: [Int] = []
      for x in 0..<sw { edge += [x, (sh - 1) * sw + x] }
      for y in 0..<sh { edge += [y * sw, y * sw + sw - 1] }
      var centres = (0..<6).map { i -> SIMD3<Float> in
        let o = edge[i * edge.count / 6] * 3
        return SIMD3(small[o], small[o + 1], small[o + 2])
      }
      func colour(_ i: Int) -> SIMD3<Float> { SIMD3(small[i * 3], small[i * 3 + 1], small[i * 3 + 2]) }
      for _ in 0..<6 {
        var sums = [SIMD3<Float>](repeating: .zero, count: centres.count)
        var counts = [Float](repeating: 0, count: centres.count)
        for i in edge {
          let c = colour(i)
          let j = centres.indices.min { simd_length(centres[$0] - c) < simd_length(centres[$1] - c) }!
          sums[j] += c
          counts[j] += 1
        }
        for j in centres.indices where counts[j] > 0 { centres[j] = sums[j] / counts[j] }
      }
      // In front: far from every edge colour; holes inside a thing are part of it.
      var front = [Bool](repeating: false, count: sw * sh)
      for i in 0..<(sw * sh) {
        let c = colour(i)
        front[i] = centres.map { simd_length($0 - c) }.min()! > 48
      }
      var outside = [Bool](repeating: false, count: sw * sh)
      var queue = edge.filter { !front[$0] }
      for i in queue { outside[i] = true }
      while let i = queue.popLast() {
        let (x, y) = (i % sw, i / sw)
        for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < sw && ny < sh {
          let n = ny * sw + nx
          if !outside[n] && !front[n] {
            outside[n] = true
            queue.append(n)
          }
        }
      }
      // The pieces in front, largest first; specks are left out.
      var label = [Int](repeating: 0, count: sw * sh)
      var pieces: [(label: Int, area: Int)] = []
      for start in 0..<(sw * sh) where !outside[start] && label[start] == 0 {
        let l = pieces.count + 1
        var stack = [start]
        label[start] = l
        var area = 0
        while let i = stack.popLast() {
          area += 1
          let (x, y) = (i % sw, i / sw)
          for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < sw && ny < sh {
            let n = ny * sw + nx
            if !outside[n] && label[n] == 0 {
              label[n] = l
              stack.append(n)
            }
          }
        }
        pieces.append((l, area))
      }
      let kept = pieces.filter { $0.area * 100 >= sw * sh }.sorted { $0.area > $1.area }.prefix(max(1, things)).map(\.label)
      func grown(_ keep: (Int) -> Bool) -> [UInt8] {
        var m = [UInt8](repeating: 0, count: sw * sh)
        for i in m.indices where label[i] != 0 && keep(label[i]) { m[i] = 255 }
        var out = [UInt8](repeating: 0, count: width * height)
        m.withUnsafeMutableBytes { from in
          out.withUnsafeMutableBytes { to in
            var src = vImage_Buffer(data: from.baseAddress, height: vImagePixelCount(sh), width: vImagePixelCount(sw), rowBytes: sw)
            var dst = vImage_Buffer(data: to.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
            _ = vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
          }
        }
        return out
      }
      let all = grown { kept.contains($0) }
      return [all] + (things > 0 ? kept.map { l in grown { $0 == l } } : [])
    }
  }
#endif
