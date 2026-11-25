// OWNER: NAT-03
//
// Dovo's own SSA/ASS renderer on CoreText (docs/v1.2/player/NATIVE_ENGINE.md, step 2b; it replaces
// libass for the native engine). It reads the script header ([Script Info], [V4+ Styles] /
// [V4 Styles]) and each Dialogue line, and draws the lines active at a time into one transparent
// image the size of the picture:
//
// - Styles: font (attached fonts first, then the system's), size, primary / secondary / outline /
//   back colours with alpha, bold, italic, underline, strike-out, ScaleX/ScaleY, spacing, angle,
//   BorderStyle 1 (outline + shadow) and 3 (opaque box), outline and shadow width, alignment and
//   margins, scaled from PlayResX/PlayResY to the picture.
// - Override tags: \b \i \u \s \fn \fs \fsp \fscx \fscy \frz (\fr) \c \1c \2c \3c \4c \alpha \1a-\4a
//   \bord \shad \be \blur \an \a \pos \move \org (ignored) \fad \fade (two-part) \k \kf \K \ko \r
//   \q, line breaks \N \n and hard space \h; drawing mode (\p) lines are skipped.
// - Layout: wrapping inside the margins (\q2 or WrapStyle 2: no wrapping), alignment 1–9, and
//   collision stacking of positioned-by-alignment lines, like libass.
//
// SRT goes through the same renderer with a default style, so every text subtitle looks the same.
// Rendering happens on the main thread when the set of lines or an animation changes; the last
// image is reused otherwise.

import CoreText
import Foundation
import UIKit

// MARK: - Script

struct AssStyle {
  var name = "Default"
  var font = "Helvetica Neue"
  var size: CGFloat = 20
  var primary = AssColor(r: 1, g: 1, b: 1, a: 1)
  var secondary = AssColor(r: 1, g: 0, b: 0, a: 1)
  var outline = AssColor(r: 0, g: 0, b: 0, a: 1)
  var back = AssColor(r: 0, g: 0, b: 0, a: 0.5)
  var bold = false
  var italic = false
  var underline = false
  var strike = false
  var scaleX: CGFloat = 100
  var scaleY: CGFloat = 100
  var spacing: CGFloat = 0
  var angle: CGFloat = 0
  var boxBorder = false
  var outlineWidth: CGFloat = 2
  var shadow: CGFloat = 2
  var alignment = 2
  var marginL: CGFloat = 10
  var marginR: CGFloat = 10
  var marginV: CGFloat = 10
}

struct AssColor: Equatable {
  var r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat

  /// `&HAABBGGRR` / `&HBBGGRR&` (ASS alpha: 0 opaque, FF transparent) or a decimal value.
  static func parse(_ raw: String) -> AssColor? {
    var s = raw.trimmingCharacters(in: .whitespaces).uppercased()
    s = s.replacingOccurrences(of: "&", with: "").replacingOccurrences(of: "H", with: "")
    let value: UInt64?
    if raw.contains("H") || raw.contains("h") { value = UInt64(s, radix: 16) } else { value = UInt64(s) }
    guard let v = value else { return nil }
    return AssColor(r: CGFloat(v & 0xFF) / 255, g: CGFloat((v >> 8) & 0xFF) / 255, b: CGFloat((v >> 16) & 0xFF) / 255,
                    a: 1 - CGFloat((v >> 24) & 0xFF) / 255)
  }

  /// `&HAA&` as an opacity.
  static func alpha(_ raw: String) -> CGFloat? {
    let s = raw.uppercased().replacingOccurrences(of: "&", with: "").replacingOccurrences(of: "H", with: "")
    return UInt64(s, radix: 16).map { 1 - CGFloat($0 & 0xFF) / 255 }
  }

  func cg(_ extraAlpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a * extraAlpha)
  }
}

/// One Dialogue line.
struct AssEvent {
  let startNs: Int64
  let endNs: Int64
  let layer: Int
  let order: Int
  let style: String
  let marginL: CGFloat?
  let marginR: CGFloat?
  let marginV: CGFloat?
  let text: String
}

/// The script header: play resolution and styles.
final class AssScript {
  private(set) var playResX: CGFloat = 384
  private(set) var playResY: CGFloat = 288
  private(set) var styles: [String: AssStyle] = [:]
  private(set) var wrapNone = false
  private(set) var scaledBorders = true

  /// The default SRT look: white semibold text with a black outline and a soft shadow, at the
  /// bottom, about 5.5 % of the picture height.
  static func srt() -> AssScript {
    let script = AssScript()
    script.playResX = 384
    script.playResY = 288
    var style = AssStyle()
    style.font = ".AppleSystemUIFont"
    style.size = 16
    style.bold = true
    style.outlineWidth = 1.2
    style.shadow = 0.8
    style.back = AssColor(r: 0, g: 0, b: 0, a: 0.6)
    style.marginV = 14
    script.styles["Default"] = style
    return script
  }

  init() {}

  /// Changes every style (the user's subtitle style over a script).
  func restyle(_ change: (inout AssStyle) -> Void) {
    for name in styles.keys { change(&styles[name]!) }
  }

  /// Parses an SSA/ASS header (Matroska CodecPrivate or the start of an .ass file).
  init(header: String) {
    var section = ""
    var format: [String] = []
    var sawX = false, sawY = false
    for rawLine in header.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") {
        section = line.lowercased()
        format = []
        continue
      }
      guard let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      if section == "[script info]" {
        switch key {
        case "playresx": if let v = Double(value), v > 0 { playResX = v; sawX = true }
        case "playresy": if let v = Double(value), v > 0 { playResY = v; sawY = true }
        case "wrapstyle": wrapNone = value == "2"
        case "scaledborderandshadow": scaledBorders = value.lowercased() != "no"
        default: break
        }
      } else if section.contains("styles") {
        if key == "format" { format = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }
        if key == "style", let style = Self.style(value, format: format) { styles[style.name] = style }
      }
    }
    // libass: a missing PlayRes follows the other, with 384×288 when both are missing.
    if sawX && !sawY { playResY = playResX == 1280 ? 1024 : playResX * 3 / 4 }
    if sawY && !sawX { playResX = playResY == 1024 ? 1280 : playResY * 4 / 3 }
  }

  func style(_ name: String) -> AssStyle {
    styles[name] ?? styles[name.trimmingCharacters(in: CharacterSet(charactersIn: "*"))] ?? styles["Default"] ?? AssStyle()
  }

  private static func style(_ value: String, format: [String]) -> AssStyle? {
    let fields = format.isEmpty
      ? ["name", "fontname", "fontsize", "primarycolour", "secondarycolour", "outlinecolour", "backcolour", "bold",
         "italic", "underline", "strikeout", "scalex", "scaley", "spacing", "angle", "borderstyle", "outline", "shadow",
         "alignment", "marginl", "marginr", "marginv", "encoding"]
      : format
    let values = value.split(separator: ",", maxSplits: max(fields.count - 1, 0), omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
    var s = AssStyle()
    let ssa = !format.contains("underline")
    for (i, field) in fields.enumerated() where i < values.count {
      let v = values[i]
      let n = CGFloat(Double(v) ?? 0)
      switch field {
      case "name": s.name = v
      case "fontname": s.font = v
      case "fontsize": s.size = n
      case "primarycolour": if let c = AssColor.parse(v) { s.primary = c }
      case "secondarycolour": if let c = AssColor.parse(v) { s.secondary = c }
      case "outlinecolour", "tertiarycolour": if let c = AssColor.parse(v) { s.outline = c }
      case "backcolour": if let c = AssColor.parse(v) { s.back = c }
      case "bold": s.bold = n != 0
      case "italic": s.italic = n != 0
      case "underline": s.underline = n != 0
      case "strikeout": s.strike = n != 0
      case "scalex": s.scaleX = n
      case "scaley": s.scaleY = n
      case "spacing": s.spacing = n
      case "angle": s.angle = n
      case "borderstyle": s.boxBorder = n == 3
      case "outline": s.outlineWidth = n
      case "shadow": s.shadow = n
      case "alignment": s.alignment = ssa ? Self.ssaAlignment(Int(n)) : Int(n)
      case "marginl": s.marginL = n
      case "marginr": s.marginR = n
      case "marginv": s.marginV = n
      default: break
      }
    }
    return s
  }

  /// SSA's legacy alignment (1–3 bottom, +4 top, +8 middle) as numpad alignment.
  static func ssaAlignment(_ a: Int) -> Int {
    let h = a & 3 == 0 ? 2 : a & 3
    if a & 4 != 0 { return h + 6 }
    if a & 8 != 0 { return h + 3 }
    return h
  }
}

// MARK: - Event parsing

enum AssEvents {
  /// A Matroska block: `ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text`.
  static func fromBlock(_ data: Data, startNs: Int64, endNs: Int64) -> AssEvent? {
    let text = String(decoding: data, as: UTF8.self)
    let f = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false).map(String.init)
    guard f.count == 9 else { return nil }
    return AssEvent(startNs: startNs, endNs: endNs, layer: Int(f[1]) ?? 0, order: Int(f[0]) ?? 0, style: f[2],
                    marginL: margin(f[4]), marginR: margin(f[5]), marginV: margin(f[6]), text: f[8])
  }

  /// SRT text (with its few HTML tags) as an event of the default style.
  static func fromSrt(_ text: String, startNs: Int64, endNs: Int64, order: Int) -> AssEvent {
    var t = text.replacingOccurrences(of: "\r", with: "")
    for (tag, ass) in [("<i>", "{\\i1}"), ("</i>", "{\\i0}"), ("<b>", "{\\b1}"), ("</b>", "{\\b0}"),
                       ("<u>", "{\\u1}"), ("</u>", "{\\u0}")] {
      t = t.replacingOccurrences(of: tag, with: ass, options: .caseInsensitive)
    }
    t = t.replacingOccurrences(of: "<font color=\"#([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})\">", with: "{\\c&H$3$2$1&}",
                               options: .regularExpression)
    t = t.replacingOccurrences(of: "</font>", with: "{\\c}", options: .caseInsensitive)
    t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    t = t.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: "\\N")
    return AssEvent(startNs: startNs, endNs: endNs, layer: 0, order: order, style: "Default", marginL: nil, marginR: nil,
                    marginV: nil, text: t)
  }

  /// The Dialogue lines of a whole .ass/.ssa file.
  static func fromFile(_ text: String) -> (AssScript, [AssEvent]) {
    let script = AssScript(header: text)
    var events: [AssEvent] = []
    var format: [String] = []
    var inEvents = false
    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") { inEvents = line.lowercased() == "[events]"; continue }
      guard inEvents, let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].lowercased()
      let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
      if key == "format" { format = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }
      guard key == "dialogue", !format.isEmpty else { continue }
      let f = value.split(separator: ",", maxSplits: format.count - 1, omittingEmptySubsequences: false).map(String.init)
      guard f.count == format.count else { continue }
      func field(_ name: String) -> String? { format.firstIndex(of: name).map { f[$0].trimmingCharacters(in: .whitespaces) } }
      guard let start = field("start").flatMap(time), let end = field("end").flatMap(time) else { continue }
      events.append(AssEvent(startNs: start, endNs: end, layer: Int(field("layer") ?? "") ?? 0, order: events.count,
                             style: field("style") ?? "Default", marginL: field("marginl").flatMap(margin),
                             marginR: field("marginr").flatMap(margin), marginV: field("marginv").flatMap(margin),
                             text: format.firstIndex(of: "text").map { f[$0] } ?? ""))
    }
    return (script, events)
  }

  /// `H:MM:SS.cc` in ns.
  static func time(_ s: String) -> Int64? {
    let parts = s.split(separator: ":")
    guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
    return Int64(((h * 60 + m) * 60 + sec) * 1_000_000_000)
  }

  private static func margin(_ s: String) -> CGFloat? {
    let v = Double(s.trimmingCharacters(in: .whitespaces)) ?? 0
    return v == 0 ? nil : CGFloat(v)
  }
}

// MARK: - Renderer

final class NativeAssRenderer {
  private let script: AssScript
  private var fonts: [String: CTFontDescriptor] = [:]
  private var fontCache: [String: CTFont] = [:]

  init(script: AssScript, attachments: [MediaAttachment] = []) {
    self.script = script
    for attachment in attachments {
      guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(attachment.data as CFData) as? [CTFontDescriptor] else { continue }
      for d in descriptors {
        for key in [kCTFontFamilyNameAttribute, kCTFontNameAttribute, kCTFontDisplayNameAttribute] {
          if let name = CTFontDescriptorCopyAttribute(d, key) as? String { fonts[name.lowercased()] = fonts[name.lowercased()] ?? d }
        }
      }
    }
  }

  /// Whether [events] change over time (moves, fades, karaoke), so they need redrawing per frame.
  static func animated(_ events: [AssEvent]) -> Bool {
    events.contains { e in ["\\move", "\\fad", "\\k", "\\K", "\\t("].contains { e.text.contains($0) } }
  }

  /// [events] (those active at [timeNs]) drawn into a transparent image of [size] pixels.
  func render(_ events: [AssEvent], atNs timeNs: Int64, size: CGSize) -> CGImage? {
    let width = Int(size.width.rounded()), height = Int(size.height.rounded())
    guard width > 0, height > 0, !events.isEmpty,
          let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // Top-left origin like ASS.
    ctx.translateBy(x: 0, y: CGFloat(height))
    ctx.scaleBy(x: 1, y: -1)
    ctx.setShouldSmoothFonts(false)
    let sx = CGFloat(width) / script.playResX
    let sy = CGFloat(height) / script.playResY
    var stacks: [Int: CGFloat] = [:] // used height per alignment row (bottom, middle, top)
    for event in events.sorted(by: { ($0.layer, $0.order) < ($1.layer, $1.order) }) {
      draw(event, at: timeNs, in: ctx, size: CGSize(width: width, height: height), sx: sx, sy: sy, stacks: &stacks)
    }
    return ctx.makeImage()
  }

  // MARK: Parsed line

  private struct RunStyle {
    var font: String
    var size: CGFloat
    var bold: Bool
    var italic: Bool
    var underline: Bool
    var strike: Bool
    var scaleX: CGFloat
    var scaleY: CGFloat
    var spacing: CGFloat
    var colors: [AssColor] // primary, secondary, outline, back
    var border: CGFloat
    var shadow: CGFloat
    var blur: CGFloat
    var karaokeStartMs: Double?
    var karaokeMs: Double = 0
    var karaokeOutline = false

    init(_ s: AssStyle) {
      font = s.font; size = s.size; bold = s.bold; italic = s.italic; underline = s.underline; strike = s.strike
      scaleX = s.scaleX; scaleY = s.scaleY; spacing = s.spacing
      colors = [s.primary, s.secondary, s.outline, s.back]; border = s.outlineWidth; shadow = s.shadow; blur = 0
    }
  }

  private struct Line {
    var runs: [(String, RunStyle)] = []
    var alignment: Int
    var pos: CGPoint?
    var move: (CGPoint, CGPoint, Double, Double)?
    var fade: (Double, Double)?
    var angle: CGFloat
    var wrapNone: Bool
    var drawing = false
  }

  private func parse(_ event: AssEvent, base: AssStyle) -> Line {
    var line = Line(alignment: base.alignment, angle: base.angle, wrapNone: script.wrapNone)
    var style = RunStyle(base)
    var karaokeClock: Double = 0
    var text = event.text
    var i = text.startIndex
    var plain = ""
    func flush() {
      if !plain.isEmpty { line.runs.append((plain, style)) }
      plain = ""
    }
    text = text.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: line.wrapNone ? "\n" : " ")
      .replacingOccurrences(of: "\\h", with: "\u{00A0}")
    while i < text.endIndex {
      if text[i] == "{", let close = text[i...].firstIndex(of: "}") {
        flush()
        let block = String(text[text.index(after: i)..<close])
        for tag in block.components(separatedBy: "\\").dropFirst() where !tag.isEmpty {
          apply(tag, to: &style, line: &line, base: base, karaoke: &karaokeClock)
        }
        i = text.index(after: close)
        continue
      }
      if !line.drawing { plain.append(text[i]) }
      i = text.index(after: i)
    }
    flush()
    return line
  }

  private func apply(_ raw: String, to s: inout RunStyle, line: inout Line, base: AssStyle, karaoke: inout Double) {
    let tag = raw.trimmingCharacters(in: .whitespaces)
    func num(_ prefix: String) -> CGFloat? { Double(tag.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: " ()"))).map { CGFloat($0) } }
    func args(_ prefix: String) -> [Double] {
      tag.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: " ()")).split(separator: ",")
        .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }
    if tag.hasPrefix("fscx") { s.scaleX = num("fscx") ?? base.scaleX }
    else if tag.hasPrefix("fscy") { s.scaleY = num("fscy") ?? base.scaleY }
    else if tag.hasPrefix("fsp") { s.spacing = num("fsp") ?? base.spacing }
    else if tag.hasPrefix("fs") { s.size = num("fs").map { $0 > 0 ? $0 : base.size } ?? base.size }
    else if tag.hasPrefix("fn") { let n = tag.dropFirst(2).trimmingCharacters(in: .whitespaces); s.font = n.isEmpty ? base.font : n }
    else if tag.hasPrefix("frz") { line.angle = num("frz") ?? base.angle }
    else if tag.hasPrefix("fr") && !tag.hasPrefix("frx") && !tag.hasPrefix("fry") { line.angle = num("fr") ?? base.angle }
    else if tag.hasPrefix("fade") {
      // \fade(a1,a2,a3,t1,t2,t3,t4): use its fade-in / fade-out times.
      let a = args("fade")
      if a.count == 7 { line.fade = (a[4] - a[3], a[6] - a[5]) }
    }
    else if tag.hasPrefix("fad") { let a = args("fad"); if a.count == 2 { line.fade = (a[0], a[1]) } }
    else if tag.hasPrefix("bord") { s.border = num("bord") ?? base.outlineWidth }
    else if tag.hasPrefix("blur") { s.blur = num("blur") ?? 0 }
    else if tag.hasPrefix("be") { s.blur = num("be") ?? 0 }
    else if tag.hasPrefix("shad") { s.shadow = num("shad") ?? base.shadow }
    else if tag.hasPrefix("an") { if let v = num("an"), (1...9).contains(Int(v)) { line.alignment = Int(v) } }
    else if tag.hasPrefix("a") && !tag.hasPrefix("alpha") { if let v = num("a") { line.alignment = AssScript.ssaAlignment(Int(v)) } }
    else if tag.hasPrefix("pos") { let a = args("pos"); if a.count >= 2 { line.pos = CGPoint(x: a[0], y: a[1]) } }
    else if tag.hasPrefix("move") {
      let a = args("move")
      if a.count >= 4 { line.move = (CGPoint(x: a[0], y: a[1]), CGPoint(x: a[2], y: a[3]), a.count >= 6 ? a[4] : 0, a.count >= 6 ? a[5] : 0) }
    }
    else if tag.hasPrefix("alpha") { if let v = AssColor.alpha(String(tag.dropFirst(5))) { for j in 0..<4 { s.colors[j].a = v } } }
    else if let index = ["1a", "2a", "3a", "4a"].firstIndex(where: { tag.hasPrefix($0) }) {
      if let v = AssColor.alpha(String(tag.dropFirst(2))) { s.colors[index].a = v }
    }
    else if let index = ["1c", "2c", "3c", "4c"].firstIndex(where: { tag.hasPrefix($0) }) {
      let base4 = [base.primary, base.secondary, base.outline, base.back]
      let alpha = s.colors[index].a
      s.colors[index] = AssColor.parse(String(tag.dropFirst(2))) ?? base4[index]
      s.colors[index].a = alpha
    }
    else if tag.hasPrefix("c") {
      let alpha = s.colors[0].a
      s.colors[0] = AssColor.parse(String(tag.dropFirst(1))) ?? base.primary
      s.colors[0].a = alpha
    }
    else if tag.hasPrefix("kf") || tag.hasPrefix("ko") || tag.hasPrefix("K") || tag.hasPrefix("k") {
      let prefix = tag.hasPrefix("kf") || tag.hasPrefix("ko") ? 2 : 1
      let cs = Double(tag.dropFirst(prefix)) ?? 0
      s.karaokeStartMs = karaoke
      s.karaokeMs = cs * 10
      s.karaokeOutline = tag.hasPrefix("ko")
      karaoke += cs * 10
    }
    else if tag.hasPrefix("b") { if let v = num("b") { s.bold = v == 1 || v >= 500 } }
    else if tag.hasPrefix("i") { s.italic = num("i") == 1 }
    else if tag.hasPrefix("u") { s.underline = num("u") == 1 }
    else if tag.hasPrefix("s") { s.strike = num("s") == 1 }
    else if tag.hasPrefix("q") { line.wrapNone = num("q") == 2 }
    else if tag.hasPrefix("p") { line.drawing = (num("p") ?? 0) > 0 }
    else if tag.hasPrefix("r") {
      let name = tag.dropFirst().trimmingCharacters(in: .whitespaces)
      s = RunStyle(name.isEmpty ? base : script.style(name))
    }
  }

  // MARK: Drawing

  private func font(_ s: RunStyle, scale: CGFloat) -> CTFont {
    let size = max(1, s.size * scale)
    let key = "\(s.font)|\(size)|\(s.bold)|\(s.italic)"
    if let cached = fontCache[key] { return cached }
    var font: CTFont
    if let descriptor = fonts[s.font.lowercased()] {
      font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
    } else {
      font = CTFontCreateWithName(s.font as CFString, size, nil)
      // An unknown family falls back to the system font, like libass's fallback.
      let family = (CTFontCopyFamilyName(font) as String).lowercased()
      if !s.font.hasPrefix("."), !family.contains(s.font.lowercased().split(separator: " ").first.map(String.init) ?? "") {
        font = CTFontCreateUIFontForLanguage(.system, size, nil) ?? font
      }
    }
    var traits: CTFontSymbolicTraits = []
    if s.bold { traits.insert(.traitBold) }
    if s.italic { traits.insert(.traitItalic) }
    if !traits.isEmpty, let styled = CTFontCreateCopyWithSymbolicTraits(font, size, nil, traits, traits) { font = styled }
    fontCache[key] = font
    return font
  }

  private enum Pass { case shadow, outline, fill }

  private func attributed(_ line: Line, pass: Pass, scale: CGFloat, timeMs: Double, alpha: CGFloat) -> NSAttributedString {
    let out = NSMutableAttributedString()
    for (text, s) in line.runs {
      var colors = s.colors
      if let start = s.karaokeStartMs {
        // Before its syllable a karaoke run shows the secondary colour, after it the primary.
        let sung = timeMs >= start + (s.karaokeOutline ? 0 : s.karaokeMs * 0.5)
        if !sung { colors[0] = colors[1] }
      }
      let f = font(s, scale: scale * s.scaleY / 100)
      var attributes: [NSAttributedString.Key: Any] = [
        .font: f,
        .kern: s.spacing * scale,
      ]
      let stroke = s.border * scale * 2
      switch pass {
      case .fill:
        attributes[.foregroundColor] = colors[0].cg(alpha)
      case .outline:
        attributes[.foregroundColor] = colors[2].cg(alpha)
        attributes[.strokeColor] = colors[2].cg(alpha)
        attributes[.strokeWidth] = -(stroke / max(CTFontGetSize(f), 1) * 100)
      case .shadow:
        attributes[.foregroundColor] = colors[3].cg(alpha)
        attributes[.strokeColor] = colors[3].cg(alpha)
        attributes[.strokeWidth] = -(stroke / max(CTFontGetSize(f), 1) * 100)
      }
      if s.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
      if s.strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
      out.append(NSAttributedString(string: text, attributes: attributes))
    }
    return out
  }

  private func draw(_ event: AssEvent, at timeNs: Int64, in ctx: CGContext, size: CGSize, sx: CGFloat, sy: CGFloat,
                    stacks: inout [Int: CGFloat]) {
    let base = script.style(event.style)
    let line = parse(event, base: base)
    guard !line.drawing, line.runs.contains(where: { !$0.0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return }
    let scale = sy
    let timeMs = Double(timeNs - event.startNs) / 1_000_000
    let durationMs = Double(event.endNs - event.startNs) / 1_000_000
    var alpha: CGFloat = 1
    if let (fadeIn, fadeOut) = line.fade {
      if fadeIn > 0, timeMs < fadeIn { alpha = CGFloat(timeMs / fadeIn) }
      if fadeOut > 0, timeMs > durationMs - fadeOut { alpha = min(alpha, CGFloat((durationMs - timeMs) / fadeOut)) }
      alpha = max(0, min(1, alpha))
    }
    guard alpha > 0 else { return }

    let marginL = (event.marginL ?? base.marginL) * sx
    let marginR = (event.marginR ?? base.marginR) * sx
    let marginV = (event.marginV ?? base.marginV) * sy
    let wrapWidth = line.wrapNone || line.pos != nil || line.move != nil ? 100_000 : max(10, size.width - marginL - marginR)
    let fill = attributed(line, pass: .fill, scale: scale, timeMs: timeMs, alpha: alpha)
    let setter = CTFramesetterCreateWithAttributedString(fill)
    let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil,
                                                          CGSize(width: wrapWidth, height: .greatestFiniteMagnitude), nil)
    let box = CGSize(width: ceil(fit.width), height: ceil(fit.height))
    let h = line.alignment % 3 == 1 ? 0 : (line.alignment % 3 == 2 ? 1 : 2) // left, centre, right
    let v = line.alignment <= 3 ? 0 : (line.alignment <= 6 ? 1 : 2) // bottom, middle, top

    // The text box's top-left corner.
    var origin: CGPoint
    if let anchor = anchorPoint(line, timeMs: timeMs) {
      let p = CGPoint(x: anchor.x * sx, y: anchor.y * sy)
      origin = CGPoint(x: p.x - box.width * CGFloat(h) / 2, y: p.y - box.height * CGFloat(2 - v) / 2)
    } else {
      let x: CGFloat = h == 0 ? marginL : (h == 1 ? (marginL + (size.width - marginL - marginR - box.width) / 2) : size.width - marginR - box.width)
      let used = stacks[v] ?? 0
      let y: CGFloat
      switch v {
      case 0: y = size.height - marginV - box.height - used
      case 2: y = marginV + used
      default: y = (size.height - box.height) / 2
      }
      origin = CGPoint(x: x, y: y)
      if v != 1 { stacks[v] = used + box.height }
    }

    ctx.saveGState()
    if line.angle != 0 {
      let pivot = CGPoint(x: origin.x + box.width / 2, y: origin.y + box.height / 2)
      ctx.translateBy(x: pivot.x, y: pivot.y)
      ctx.rotate(by: -line.angle * .pi / 180)
      ctx.translateBy(x: -pivot.x, y: -pivot.y)
    }
    let firstRun = line.runs.first?.1 ?? RunStyle(base)
    let border = firstRun.border * scale
    let shadow = firstRun.shadow * scale
    let rect = CGRect(origin: origin, size: box)
    if base.boxBorder {
      // BorderStyle 3: an opaque box in the outline colour, its shadow in the back colour.
      let padded = rect.insetBy(dx: -max(border, 1), dy: -max(border, 1))
      if shadow > 0 {
        ctx.setFillColor(firstRun.colors[3].cg(alpha))
        ctx.fill(padded.offsetBy(dx: shadow, dy: shadow))
      }
      ctx.setFillColor(firstRun.colors[2].cg(alpha))
      ctx.fill(padded)
      drawText(fill, in: rect, align: h, ctx: ctx)
    } else {
      if shadow > 0 {
        drawText(attributed(line, pass: .shadow, scale: scale, timeMs: timeMs, alpha: alpha), in: rect.offsetBy(dx: shadow, dy: shadow), align: h, ctx: ctx)
      }
      if border > 0 {
        if firstRun.blur > 0 {
          ctx.setShadow(offset: .zero, blur: firstRun.blur * scale * 2, color: firstRun.colors[2].cg(alpha))
        }
        drawText(attributed(line, pass: .outline, scale: scale, timeMs: timeMs, alpha: alpha), in: rect, align: h, ctx: ctx)
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
      }
      drawText(fill, in: rect, align: h, ctx: ctx)
    }
    ctx.restoreGState()
  }

  private func anchorPoint(_ line: Line, timeMs: Double) -> CGPoint? {
    if let (from, to, t1, t2) = line.move {
      let start = t1, end = t2 > t1 ? t2 : .greatestFiniteMagnitude
      let k = end == .greatestFiniteMagnitude ? (timeMs >= start ? 1.0 : 0.0) : max(0, min(1, (timeMs - start) / (end - start)))
      return CGPoint(x: from.x + (to.x - from.x) * k, y: from.y + (to.y - from.y) * k)
    }
    return line.pos
  }

  /// Draws [text] laid out in [rect] (top-left origin context), each line placed by [align]
  /// (0 left, 1 centre, 2 right) like ASS.
  private func drawText(_ text: NSAttributedString, in rect: CGRect, align: Int, ctx: CGContext) {
    let setter = CTFramesetterCreateWithAttributedString(text)
    let path = CGPath(rect: CGRect(x: 0, y: 0, width: rect.width + 2, height: rect.height + 2), transform: nil)
    let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
    guard let lines = CTFrameGetLines(frame) as? [CTLine] else { return }
    var origins = [CGPoint](repeating: .zero, count: lines.count)
    CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
    ctx.saveGState()
    // CoreText draws bottom-up: flip back locally.
    ctx.translateBy(x: rect.minX, y: rect.maxY + 2)
    ctx.scaleBy(x: 1, y: -1)
    for (i, ctLine) in lines.enumerated() {
      let width = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
      ctx.textPosition = CGPoint(x: (rect.width - width) * CGFloat(align) / 2, y: origins[i].y)
      CTLineDraw(ctLine, ctx)
    }
    ctx.restoreGState()
  }
}
