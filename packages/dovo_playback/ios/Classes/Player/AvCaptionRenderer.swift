// OWNER: HYB-01
//
// AVPlayer's captions drawn by Dovo instead of iOS (AVPlayerItemLegibleOutput with
// suppressesPlayerRendering), so they sit in the surface's subtitle layer and move above the
// player's controls like the native engine's. The output resolves the styling AVPlayerLayer would
// use (the cue's own markup plus the user's caption style from Settings > Accessibility > Subtitles
// & Captioning) into CMTextMarkup attributes; this draws them as iOS does: the font, size, colours,
// backgrounds, edge style and position they give, and where they give none, white text with a soft
// drop shadow, 5 % of the picture high, centred near its bottom.
//
// Nothing is logged here, least of all the caption text (rule 30).

import CoreGraphics
import CoreMedia
import CoreText
import Foundation

enum AvCaptionRenderer {
  /// The font size where a cue gives none, in percent of the picture height.
  static let defaultFontPercent: CGFloat = 5

  /// How far the lowest cue without a line position sits above the picture's bottom, in percent of
  /// its height.
  static let bottomMarginPercent: CGFloat = 5

  /// The width a cue may take where it gives none, in percent of the picture width.
  static let defaultWidthPercent: CGFloat = 80

  /// [cues] drawn on a transparent canvas the size of the picture ([pixels]); nil when nothing shows.
  static func image(_ cues: [NSAttributedString], pixels: CGSize) -> CGImage? {
    let width = Int(pixels.width.rounded()), height = Int(pixels.height.rounded())
    let visible = cues.filter { !$0.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    guard width > 0, height > 0, !visible.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    let canvas = CGSize(width: width, height: height)
    ctx.textMatrix = .identity
    var blocks = visible.map { Block($0, canvas: canvas) }
    // Cues without a line position stack up from the bottom margin, the first one on top (Core
    // Graphics' y grows upwards).
    var bottom = canvas.height * bottomMarginPercent / 100
    for i in blocks.indices.reversed() where blocks[i].linePercent == nil {
      blocks[i].rect.origin.y = bottom
      bottom += blocks[i].rect.height
    }
    for block in blocks { block.draw(in: ctx) }
    return ctx.makeImage()
  }

  // MARK: One cue

  private struct Block {
    var rect: CGRect
    let linePercent: CGFloat?
    let fontSize: CGFloat
    let edge: String?
    let boxColor: CGColor?
    let lineColor: CGColor?
    let text: NSAttributedString

    init(_ cue: NSAttributedString, canvas: CGSize) {
      let whole = cue.length > 0 ? cue.attributes(at: 0, effectiveRange: nil) : [:]
      func number(_ key: CFString) -> CGFloat? { AvCaptionRenderer.number(whole[ctKey(key)]) }
      fontSize = canvas.height * (number(kCMTextMarkupAttribute_BaseFontSizePercentageRelativeToVideoHeight)
        ?? AvCaptionRenderer.defaultFontPercent) / 100
      edge = whole[ctKey(kCMTextMarkupAttribute_CharacterEdgeStyle)] as? String
      boxColor = AvCaptionRenderer.color(whole[ctKey(kCMTextMarkupAttribute_BackgroundColorARGB)])
      lineColor = AvCaptionRenderer.color(whole[ctKey(kCMTextMarkupAttribute_CharacterBackgroundColorARGB)])
      linePercent = number(kCMTextMarkupAttribute_OrthogonalLinePositionPercentageRelativeToWritingDirection)
      let alignment = whole[ctKey(kCMTextMarkupAttribute_Alignment)] as? String
      text = AvCaptionRenderer.coreText(cue, fontSize: fontSize, alignment: alignment)

      let width = canvas.width * min(100, number(kCMTextMarkupAttribute_WritingDirectionSizePercentage)
        ?? AvCaptionRenderer.defaultWidthPercent) / 100
      let setter = CTFramesetterCreateWithAttributedString(text)
      let fit = CTFramesetterSuggestFrameSizeWithConstraints(
        setter, CFRange(location: 0, length: 0), nil,
        CGSize(width: width, height: .greatestFiniteMagnitude), nil)
      let height = min(canvas.height, fit.height.rounded(.up))
      // The box's centre at the cue's position (else the picture's centre), kept inside the picture.
      let centreX = canvas.width * (number(kCMTextMarkupAttribute_TextPositionPercentageRelativeToWritingDirection) ?? 50) / 100
      let x = min(max(0, centreX - width / 2), canvas.width - width)
      var y: CGFloat = 0
      if let linePercent {
        let centreFromTop = canvas.height * linePercent / 100
        y = min(max(0, canvas.height - centreFromTop - height / 2), canvas.height - height)
      }
      rect = CGRect(x: x, y: y, width: width, height: height)
    }

    /// Lays the text out at [rect] (where the stacking put it) and draws it.
    func draw(in ctx: CGContext) {
      let frame = AvCaptionRenderer.frame(text, in: rect)
      let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
      guard !lines.isEmpty else { return }
      var origins = [CGPoint](repeating: .zero, count: lines.count)
      CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
      let pad = fontSize * 0.25
      let lineRects: [CGRect] = zip(lines, origins).map { line, origin in
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let trailing = CGFloat(CTLineGetTrailingWhitespaceWidth(line))
        return CGRect(x: rect.minX + origin.x, y: rect.minY + origin.y - descent,
                      width: max(0, width - trailing), height: ascent + descent)
      }
      if let boxColor, boxColor.alpha > 0 {
        let box = lineRects.dropFirst().reduce(lineRects[0]) { $0.union($1) }.insetBy(dx: -pad, dy: -pad / 2)
        ctx.setFillColor(boxColor)
        ctx.addPath(CGPath(roundedRect: box, cornerWidth: pad / 2, cornerHeight: pad / 2, transform: nil))
        ctx.fillPath()
      }
      if let lineColor, lineColor.alpha > 0 {
        ctx.setFillColor(lineColor)
        for r in lineRects where r.width > 0 { ctx.fill(r.insetBy(dx: -pad / 2, dy: 0)) }
      }
      ctx.saveGState()
      let k = fontSize
      let shade = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.85)
      if edge == kCMTextMarkupCharacterEdgeStyle_None as String {
        // None asked for.
      } else if edge == kCMTextMarkupCharacterEdgeStyle_Uniform as String {
        CTFrameDraw(AvCaptionRenderer.frame(AvCaptionRenderer.outline(text, width: 16), in: rect), ctx)
      } else if edge == kCMTextMarkupCharacterEdgeStyle_Raised as String {
        ctx.setShadow(offset: CGSize(width: k * 0.04, height: -k * 0.04), blur: 0, color: shade)
      } else if edge == kCMTextMarkupCharacterEdgeStyle_Depressed as String {
        ctx.setShadow(offset: CGSize(width: -k * 0.04, height: k * 0.04), blur: 0, color: shade)
      } else {
        // A drop shadow, and iOS's look where the cue names no edge.
        ctx.setShadow(offset: CGSize(width: k * 0.05, height: -k * 0.05), blur: k * 0.12, color: shade)
      }
      CTFrameDraw(frame, ctx)
      ctx.restoreGState()
    }
  }

  // MARK: Markup to Core Text

  private static func ctKey(_ name: CFString) -> NSAttributedString.Key { NSAttributedString.Key(name as String) }

  /// [cue]'s text with its CMTextMarkup turned into Core Text attributes at [fontSize].
  static func coreText(_ cue: NSAttributedString, fontSize: CGFloat, alignment: String?) -> NSAttributedString {
    let out = NSMutableAttributedString(string: cue.string)
    let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    cue.enumerateAttributes(in: NSRange(location: 0, length: cue.length)) { attrs, range, _ in
      func value(_ key: CFString) -> Any? { attrs[ctKey(key)] }
      func on(_ key: CFString) -> Bool { (value(key) as? NSNumber)?.boolValue ?? false }
      let size = fontSize * (number(value(kCMTextMarkupAttribute_RelativeFontSize)) ?? 100) / 100
      var font = baseFont(family: value(kCMTextMarkupAttribute_FontFamilyName) as? String,
                          generic: value(kCMTextMarkupAttribute_GenericFontFamilyName) as? String, size: size)
      var traits: CTFontSymbolicTraits = []
      if on(kCMTextMarkupAttribute_BoldStyle) { traits.insert(.traitBold) }
      if on(kCMTextMarkupAttribute_ItalicStyle) { traits.insert(.traitItalic) }
      if !traits.isEmpty, let styled = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits) {
        font = styled
      }
      var ct: [NSAttributedString.Key: Any] = [
        ctKey(kCTFontAttributeName): font,
        ctKey(kCTForegroundColorAttributeName): color(value(kCMTextMarkupAttribute_ForegroundColorARGB)) ?? white,
      ]
      if on(kCMTextMarkupAttribute_UnderlineStyle) {
        ct[ctKey(kCTUnderlineStyleAttributeName)] = CTUnderlineStyle.single.rawValue
      }
      out.addAttributes(ct, range: range)
    }
    let starts: Set<String> = [kCMTextMarkupAlignmentType_Start as String, kCMTextMarkupAlignmentType_Left as String]
    let ends: Set<String> = [kCMTextMarkupAlignmentType_End as String, kCMTextMarkupAlignmentType_Right as String]
    var align: CTTextAlignment = .center
    if let alignment, starts.contains(alignment) { align = .left }
    if let alignment, ends.contains(alignment) { align = .right }
    let paragraph = withUnsafeMutablePointer(to: &align) { pointer in
      var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size,
                                            value: pointer)
      return CTParagraphStyleCreate(&setting, 1)
    }
    out.addAttribute(ctKey(kCTParagraphStyleAttributeName), value: paragraph,
                     range: NSRange(location: 0, length: out.length))
    return out
  }

  /// The font a cue names: its family, else its generic family, else the system font.
  private static func baseFont(family: String?, generic: String?, size: CGFloat) -> CTFont {
    if let family, !family.isEmpty {
      let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
      return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }
    let mono: Set<String> = [kCMTextMarkupGenericFontName_Monospace as String,
                             kCMTextMarkupGenericFontName_MonospaceSansSerif as String]
    let serif: Set<String> = [kCMTextMarkupGenericFontName_Serif as String,
                              kCMTextMarkupGenericFontName_ProportionalSerif as String]
    if let generic, mono.contains(generic) {
      return CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil) ?? CTFontCreateWithName("Menlo" as CFString, size, nil)
    }
    if generic == kCMTextMarkupGenericFontName_MonospaceSerif as String {
      return CTFontCreateWithName("Courier" as CFString, size, nil)
    }
    if let generic, serif.contains(generic) {
      return CTFontCreateWithName("Times New Roman" as CFString, size, nil)
    }
    return CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
  }

  /// [text] as an outline only, [width] percent of each font's size, in black (the uniform edge).
  private static func outline(_ text: NSAttributedString, width: CGFloat) -> NSAttributedString {
    let stroked = NSMutableAttributedString(attributedString: text)
    stroked.addAttributes([
      ctKey(kCTStrokeWidthAttributeName): width,
      ctKey(kCTStrokeColorAttributeName): CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1),
    ], range: NSRange(location: 0, length: stroked.length))
    return stroked
  }

  private static func frame(_ text: NSAttributedString, in rect: CGRect) -> CTFrame {
    let setter = CTFramesetterCreateWithAttributedString(text)
    return CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
  }

  static func number(_ value: Any?) -> CGFloat? {
    (value as? NSNumber).map { CGFloat($0.doubleValue) }
  }

  /// A CMTextMarkup colour: alpha, red, green and blue from 0 to 1, in sRGB.
  static func color(_ value: Any?) -> CGColor? {
    guard let argb = value as? [NSNumber], argb.count == 4 else { return nil }
    let c = argb.map { CGFloat($0.doubleValue) }
    return CGColor(srgbRed: c[1], green: c[2], blue: c[3], alpha: c[0])
  }
}
