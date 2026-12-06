// A drawing scene for CoreGraphics: the text the core's scene reader takes (core/draw/src/script.rs
// says what each command means), parsed once and then drawn as often as needed, so CoreGraphics
// and the core draw the same work. Used by the drawing oracle on the Mac (tool/draw/cg_oracle.swift)
// and by the drawing bench on the device (DrawBench.swift).
// Built only with the DOVO_ENGINE_BENCH compilation condition.

#if DOVO_ENGINE_BENCH
import CoreGraphics
import CoreText
import Foundation

public final class DrawScene {
  public let width: Int
  public let height: Int
  private var steps: [(CGContext) -> Void] = []

  public struct ParseError: Error, CustomStringConvertible {
    public let description: String
  }

  /// An 8-bit premultiplied RGBA page with the scene's coordinates (y down), in `data` (width ×
  /// height × 4 bytes) or its own memory.
  ///
  /// CoreGraphics keeps the coverage of the fills it has drawn with a context and reuses it when
  /// the same shapes are drawn again (5 to 6 times faster on the busy page), so a bench draws each
  /// time into a new context over the same memory: what a page costs drawn once.
  public func context(data: UnsafeMutableRawPointer? = nil) -> CGContext? {
    guard let c = CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    c.translateBy(x: 0, y: CGFloat(height))
    c.scaleBy(x: 1, y: -1)
    c.setShouldAntialias(true)
    c.setAllowsFontSubpixelPositioning(true)
    c.setShouldSubpixelPositionFonts(true)
    c.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    return c
  }

  /// Draws the scene onto `c` (from `context()`, cleared by the caller when it has no `clear`).
  public func draw(into c: CGContext) {
    c.saveGState()
    for step in steps { step(c) }
    c.restoreGState()
  }

  private enum Paint {
    case solid([CGFloat])
    case linear(CGPoint, CGPoint, CGGradient)
    case radial(CGPoint, CGFloat, CGPoint, CGFloat, CGGradient)
    case picture(CGRect)
  }

  /// The bench picture: 256 × 256 opaque pixels, red along x, green along y, blue their bits'
  /// difference (the core's `script::picture`).
  private static let picture: CGImage? = {
    var bytes = [UInt8](repeating: 255, count: 256 * 256 * 4)
    for y in 0..<256 {
      for x in 0..<256 {
        let i = (y * 256 + x) * 4
        (bytes[i], bytes[i + 1], bytes[i + 2]) = (UInt8(x), UInt8(y), UInt8(x ^ y))
      }
    }
    guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
    return CGImage(width: 256, height: 256, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 256 * 4, space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                   shouldInterpolate: false, intent: .defaultIntent)
  }()

  private static let blends: [String: CGBlendMode] = [
    "Normal": .normal, "Multiply": .multiply, "Screen": .screen, "Overlay": .overlay, "Darken": .darken, "Lighten": .lighten,
    "ColorDodge": .colorDodge, "ColorBurn": .colorBurn, "HardLight": .hardLight, "SoftLight": .softLight, "Difference": .difference,
    "Exclusion": .exclusion, "Hue": .hue, "Saturation": .saturation, "Color": .color, "Luminosity": .luminosity,
  ]

  /// Parses `text`; fonts are read from `directory`.
  public init(text: String, directory: URL) throws {
    var size: (Int, Int)?
    var ctm = CGAffineTransform.identity
    var path = CGMutablePath()
    var paint = Paint.solid([0, 0, 0, 1])
    var (alpha, blend): (CGFloat, CGBlendMode) = (1, .normal)
    var mask: (CGPoint, CGPoint)?
    var font: CGFont?
    var fonts: [CGFloat: CTFont] = [:]
    var run: (font: CTFont, colour: [CGFloat], glyphs: [CGGlyph], at: [CGPoint])?
    let rgb = CGColorSpaceCreateDeviceRGB()
    var out: [(CGContext) -> Void] = []

    func gradient(_ n: [Double], _ i: Int) -> CGGradient? {
      CGGradient(colorSpace: rgb, colorComponents: n[i..<i + 8].map { CGFloat($0) }, locations: [0, 1], count: 2)
    }
    // The glyphs gathered so far, drawn in one call.
    func flush() {
      guard let r = run else { return }
      run = nil
      out.append { c in
        c.setFillColor(red: r.colour[0], green: r.colour[1], blue: r.colour[2], alpha: r.colour[3])
        CTFontDrawGlyphs(r.font, r.glyphs, r.at, r.glyphs.count, c)
      }
    }
    // Draws with the current look what `add` puts in the context's path: `fill` paints it in a
    // solid colour; other paints fill it through a clip by `rule`.
    func put(_ add: @escaping (CGContext) -> Void, rule: CGPathFillRule, fill: @escaping (CGContext) -> Void) {
      let (paint, alpha, blend, mask) = (paint, alpha, blend, mask)
      let (w, h) = (size?.0 ?? 0, size?.1 ?? 0)
      out.append { c in
        c.saveGState()
        if let (a, b) = mask { DrawScene.clip(c, mask: a, b, w, h) }
        c.setAlpha(alpha)
        c.setBlendMode(blend)
        add(c)
        switch paint {
        case .solid(let k):
          c.setFillColor(red: k[0], green: k[1], blue: k[2], alpha: k[3])
          c.setStrokeColor(red: k[0], green: k[1], blue: k[2], alpha: k[3])
          fill(c)
        case .linear(let a, let b, let g):
          c.clip(using: rule)
          c.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        case .radial(let a, let ra, let b, let rb, let g):
          c.clip(using: rule)
          c.drawRadialGradient(g, startCenter: a, startRadius: ra, endCenter: b, endRadius: rb,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        case .picture(let r):
          c.clip(using: rule)
          c.interpolationQuality = .none
          // Picture rows run down the page, as in the core.
          c.translateBy(x: r.minX, y: r.maxY)
          c.scaleBy(x: 1, y: -1)
          if let image = DrawScene.picture { c.draw(image, in: CGRect(origin: .zero, size: r.size)) }
        }
        c.restoreGState()
      }
    }

    for (number, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
      let words = line.split(separator: " ").map(String.init)
      guard let op = words.first else { continue }
      let n = words.dropFirst().compactMap { Double($0) }
      let bad = ParseError(description: "line \(number + 1): \(line)")
      func need(_ k: Int) throws { if n.count < k { throw bad } }
      func p(_ i: Int) -> CGPoint { CGPoint(x: n[i], y: n[i + 1]) }
      let rule: CGPathFillRule = words.count > 1 && words[1] == "evenodd" ? .evenOdd : .winding
      if op != "glyph" { flush() }
      switch op {
      case "size":
        try need(2)
        size = (Int(n[0]), Int(n[1]))
      case "clear":
        try need(4)
        let (k, page) = (n.map { CGFloat($0) }, CGRect(x: 0, y: 0, width: size?.0 ?? 0, height: size?.1 ?? 0))
        out.append { c in
          c.saveGState()
          c.setBlendMode(.copy)
          c.setFillColor(red: k[0], green: k[1], blue: k[2], alpha: k[3])
          c.fill(page)
          c.restoreGState()
        }
      case "ctm":
        try need(6)
        ctm = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
      case "m": try need(2); path.move(to: p(0), transform: ctm)
      case "l": try need(2); path.addLine(to: p(0), transform: ctm)
      case "q": try need(4); path.addQuadCurve(to: p(2), control: p(0), transform: ctm)
      case "c": try need(6); path.addCurve(to: p(4), control1: p(0), control2: p(2), transform: ctm)
      case "z": path.closeSubpath()
      case "fill":
        let shape = path.copy()!
        put({ c in c.addPath(shape) }, rule: rule, fill: { c in c.fillPath(using: rule) })
        path = CGMutablePath()
      case "stroke":
        try need(2)
        // Stroke in user space: the pen is the user-space pen under the transform. CoreGraphics
        // draws nothing for width 0, so a hairline is its one-pixel pen in device space.
        let hairline = n[0] == 0
        let user = CGMutablePath()
        user.addPath(path, transform: hairline ? .identity : ctm.inverted())
        let (t, width, miter) = (ctm, hairline ? 1 : n[0], n[1])
        let cap: CGLineCap = words.count > 2 && words[2] == "round" ? .round : words.count > 2 && words[2] == "square" ? .square : .butt
        let join: CGLineJoin = words.count > 3 && words[3] == "round" ? .round : words.count > 3 && words[3] == "bevel" ? .bevel : .miter
        let dash = n.count > 3 ? (n[2], n[3...].map { CGFloat($0) }) : nil
        var solid = false
        if case .solid = paint { solid = true }
        put({ [solid] c in
          if !hairline { c.concatenate(t) }
          c.setLineWidth(width); c.setLineCap(cap); c.setLineJoin(join); c.setMiterLimit(miter)
          if let d = dash { c.setLineDash(phase: d.0, lengths: d.1) }
          c.addPath(user)
          if !solid {
            // The outline, then the paint in page space.
            c.replacePathWithStrokedPath()
            if !hairline { c.concatenate(t.inverted()) }
          }
        }, rule: .winding, fill: { c in c.strokePath() })
        path = CGMutablePath()
      case "clip":
        let shape = path.copy()!
        out.append { c in c.saveGState(); c.addPath(shape); c.clip(using: rule) }
        path = CGMutablePath()
      case "unclip": out.append { c in c.restoreGState() }
      case "rgba": try need(4); paint = .solid(n.map { CGFloat($0) })
      case "linear":
        try need(12)
        guard let g = gradient(n, 4) else { throw bad }
        paint = .linear(p(0), p(2), g)
      case "radial":
        try need(14)
        guard let g = gradient(n, 6) else { throw bad }
        paint = .radial(p(0), n[2], p(3), n[5], g)
      case "picture": try need(4); paint = .picture(CGRect(x: n[0], y: n[1], width: n[2], height: n[3]))
      case "alpha": try need(1); alpha = n[0]
      case "blend":
        guard words.count > 1, let b = DrawScene.blends[words[1]] else { throw bad }
        blend = b
      case "group":
        try need(3)
        let (opacity, mode) = (CGFloat(n[2]), blend)
        out.append { c in
          c.saveGState()
          c.setAlpha(opacity)
          c.setBlendMode(mode)
          c.beginTransparencyLayer(auxiliaryInfo: nil)
        }
      case "endgroup": out.append { c in c.endTransparencyLayer(); c.restoreGState() }
      case "softmask": try need(4); mask = (p(0), p(2))
      case "nomask": mask = nil
      case "font":
        guard words.count > 1, let provider = CGDataProvider(url: directory.appendingPathComponent(words[1]) as CFURL),
              let f = CGFont(provider) else { throw bad }
        (font, fonts) = (f, [:])
      case "glyph":
        try need(4)
        guard let f = font, case .solid(let colour) = paint else { throw bad }
        let px = CGFloat(n[1])
        let ct = fonts[px] ?? CTFontCreateWithGraphicsFont(f, px, nil, nil)
        fonts[px] = ct
        if let r = run, r.font !== ct || r.colour != colour { flush() }
        if run == nil { run = (ct, colour, [], []) }
        run!.glyphs.append(CGGlyph(n[0]))
        // Positions are in text space, which the flipped text matrix turns upright.
        run!.at.append(CGPoint(x: n[2], y: -n[3]))
      default: throw bad
      }
    }
    flush()
    guard let (w, h) = size else { throw ParseError(description: "size first") }
    (width, height, steps) = (w, h, out)
  }

  /// Clips `c` to a luminosity mask from black at `a` to white at `b`.
  private static func clip(_ c: CGContext, mask a: CGPoint, _ b: CGPoint, _ w: Int, _ h: Int) {
    let gray = CGColorSpaceCreateDeviceGray()
    guard let m = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: gray, bitmapInfo: 0),
          let g = CGGradient(colorSpace: gray, colorComponents: [0, 1, 1, 1], locations: [0, 1], count: 2) else { return }
    // Drawn unflipped: the image then lands on the flipped page where the points say.
    m.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    if let image = m.makeImage() { c.clip(to: CGRect(x: 0, y: 0, width: w, height: h), mask: image) }
  }
}
#endif
