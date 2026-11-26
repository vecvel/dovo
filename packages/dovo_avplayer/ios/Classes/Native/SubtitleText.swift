// OWNER: NAT-03
//
// Text helpers for the native engine's subtitle files (docs/v1.2/player/NATIVE_ENGINE.md, step 2):
//
// - Character encoding: byte-order marks (UTF-8, UTF-16 and UTF-32 in both byte orders), UTF-16
//   without a mark (told by where the zero bytes fall), strict UTF-8, and otherwise a scored guess
//   among the legacy code pages subtitle files still come in: Windows-1250/1251/1252/1253/1254/1255/
//   1256, GBK/GB 18030, Big5, Shift-JIS (code page 932) and EUC-KR (code page 949). Each candidate
//   decodes the bytes and is scored on whether the result reads like text of its script: words
//   that stay in one script, sensible letter case, the share of vowels, characters typical of the
//   script, and penalties for symbols inside words, control characters and half-width kana. The
//   caller can always force an encoding (the player's manual override).
// - Markup: the HTML-like tags of SRT, WebVTT, SAMI and the like (`<i>`, `<b>`, `<u>`, `<s>`,
//   `<font color>`, WebVTT classes, voices, ruby, inline timestamps, entities) become ASS override
//   tags, the one form every renderer of the engine reads.
// - Colours: CSS-style names, `#RGB`, `#RRGGBB(AA)` and `rgb()/rgba()` as ASS `&HBBGGRR&`.
// - Times: the clock forms the formats share.
//
// Foundation only, so the Mac harness compiles it.

import Foundation

enum SubtitleTextEncoding {
  /// The text of [data] and the encoding it was read with: [forced] when given (nil when the bytes
  /// don't decode in it), else the detected one.
  static func decode(_ data: Data, forced: String.Encoding? = nil) -> (text: String, encoding: String.Encoding)? {
    if let forced {
      var body = data
      // A mark that matches the forced encoding is not text.
      if let (encoding, mark) = byteOrderMark(data), encoding == forced { body = data.dropFirst(mark) }
      guard let text = String(data: Data(body), encoding: forced) else { return nil }
      return (text, forced)
    }
    if let (encoding, mark) = byteOrderMark(data) {
      if let text = String(data: Data(data.dropFirst(mark)), encoding: encoding) { return (text, encoding) }
    }
    if let wide = unmarkedUtf16(data), let text = String(data: data, encoding: wide) { return (text, wide) }
    if let text = String(data: data, encoding: .utf8) { return (text, .utf8) }
    let encoding = guessLegacy(data)
    if let text = String(data: data, encoding: encoding) { return (text, encoding) }
    // Every byte means something in ISO 8859-1: the last resort never fails.
    return (String(data: data, encoding: .isoLatin1) ?? "", .isoLatin1)
  }

  /// The encodings a user can pick by hand, with a name to show.
  static var choices: [(name: String, encoding: String.Encoding)] {
    [("UTF-8", .utf8), ("UTF-16", .utf16)] + legacy.map { ($0.name, $0.encoding) }
  }

  // MARK: Marks and wide text

  private static func byteOrderMark(_ d: Data) -> (String.Encoding, Int)? {
    let b = [UInt8](d.prefix(4))
    if b.count >= 4, b[0] == 0xFF, b[1] == 0xFE, b[2] == 0, b[3] == 0 { return (.utf32LittleEndian, 4) }
    if b.count >= 4, b[0] == 0, b[1] == 0, b[2] == 0xFE, b[3] == 0xFF { return (.utf32BigEndian, 4) }
    if b.count >= 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF { return (.utf8, 3) }
    if b.count >= 2, b[0] == 0xFF, b[1] == 0xFE { return (.utf16LittleEndian, 2) }
    if b.count >= 2, b[0] == 0xFE, b[1] == 0xFF { return (.utf16BigEndian, 2) }
    return nil
  }

  /// UTF-16 without a mark: text in Latin script has a zero in every other byte.
  private static func unmarkedUtf16(_ d: Data) -> String.Encoding? {
    let sample = [UInt8](d.prefix(4096))
    guard sample.count >= 8 else { return nil }
    var evenZeros = 0, oddZeros = 0
    for (i, byte) in sample.enumerated() where byte == 0 {
      if i % 2 == 0 { evenZeros += 1 } else { oddZeros += 1 }
    }
    let half = sample.count / 2
    if oddZeros * 10 > half * 3, evenZeros * 20 < half { return .utf16LittleEndian }
    if evenZeros * 10 > half * 3, oddZeros * 20 < half { return .utf16BigEndian }
    return nil
  }

  // MARK: Legacy code pages

  private enum Script { case latin, cyrillic, greek, hebrew, arabic, chinese, japanese, korean }

  private struct Legacy {
    let name: String
    let encoding: String.Encoding
    let script: Script
    /// Characters frequent in the languages written in this code page.
    let typical: String
  }

  private static func cf(_ value: CFStringEncodings) -> String.Encoding {
    String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(value.rawValue)))
  }

  private static let legacy: [Legacy] = [
    Legacy(name: "Western (Windows-1252)", encoding: .windowsCP1252, script: .latin, typical: "éèàçêüöäñíóáúßôîâûëïœÉÀÇ"),
    Legacy(name: "Central European (Windows-1250)", encoding: .windowsCP1250, script: .latin,
           typical: "čřěůšžťďňąęłśźżćńőűĺľăţČŘŠŽŁŚŻ"),
    Legacy(name: "Cyrillic (Windows-1251)", encoding: .windowsCP1251, script: .cyrillic, typical: ""),
    Legacy(name: "Greek (Windows-1253)", encoding: .windowsCP1253, script: .greek, typical: ""),
    Legacy(name: "Turkish (Windows-1254)", encoding: .windowsCP1254, script: .latin, typical: "ğışçöüİŞĞ"),
    Legacy(name: "Hebrew (Windows-1255)", encoding: cf(.windowsHebrew), script: .hebrew, typical: ""),
    Legacy(name: "Arabic (Windows-1256)", encoding: cf(.windowsArabic), script: .arabic, typical: ""),
    Legacy(name: "Chinese Simplified (GBK)", encoding: cf(.GB_18030_2000), script: .chinese,
           typical: "们这个说来时对会过还没为么国发经现进动问开关长样学话么吗让门见东车"),
    Legacy(name: "Chinese Traditional (Big5)", encoding: cf(.dosChineseTrad), script: .chinese,
           typical: "們這個說來時對會過還沒為麼國發經現進動問開關長樣學話嗎讓門見東車"),
    Legacy(name: "Japanese (Shift-JIS)", encoding: cf(.dosJapanese), script: .japanese, typical: ""),
    Legacy(name: "Korean (EUC-KR)", encoding: cf(.dosKorean), script: .korean, typical: ""),
  ]

  /// Characters common to Chinese in either script.
  private static let chineseCommon = Set("的一是不了我你他在有人这們们个個上来來到大中说說就也要会會可以没沒好看那么麼什知道想去吧啊呢吗嗎".unicodeScalars)

  /// The legacy code page [data] most likely uses (Windows-1252 when nothing stands out).
  static func guessLegacy(_ data: Data) -> String.Encoding {
    let sample = data.prefix(64 * 1024)
    guard sample.contains(where: { $0 >= 0x80 }) else { return .windowsCP1252 }
    var best: (score: Double, encoding: String.Encoding) = (-.infinity, .windowsCP1252)
    for candidate in legacy {
      guard let text = decodeLossy(Data(sample), candidate.encoding) else { continue }
      let s = score(text, candidate)
      if s > best.score + 0.0001 { best = (s, candidate.encoding) }
    }
    return best.encoding
  }

  /// Every legacy candidate's score for [data] (nil: it doesn't decode), for tests.
  static func scores(_ data: Data) -> [(name: String, score: Double?)] {
    legacy.map { c in (c.name, decodeLossy(Data(data.prefix(64 * 1024)), c.encoding).map { score($0, c) }) }
  }

  /// [data] decoded, tolerating a character cut at the end of the sample.
  private static func decodeLossy(_ data: Data, _ encoding: String.Encoding) -> String? {
    for cut in 0..<4 where data.count > cut {
      if let text = String(data: data.dropLast(cut), encoding: encoding) { return text }
    }
    return nil
  }

  private static func scriptOf(_ v: UInt32) -> Script? {
    switch v {
    case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F: return .latin
    case 0x370...0x3FF, 0x1F00...0x1FFF: return .greek
    case 0x400...0x4FF: return .cyrillic
    case 0x590...0x5FF, 0xFB1D...0xFB4F: return .hebrew
    case 0x600...0x6FF, 0x750...0x77F, 0xFB50...0xFDFF, 0xFE70...0xFEFF: return .arabic
    case 0x3040...0x30FF, 0x31F0...0x31FF: return .japanese
    case 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F: return .korean
    case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF: return .chinese
    default: return nil
    }
  }

  /// How much [text] reads like text in [candidate]'s script: about +1 per plausible non-ASCII
  /// character, negative for garbage, divided by the non-ASCII characters seen.
  private static func score(_ text: String, _ candidate: Legacy) -> Double {
    var good = 0.0, bad = 0.0, high = 0
    var vowels = 0, letters = 0, hardSign = 0, shortI = 0
    let typical = Set(candidate.typical.unicodeScalars)
    let scalars = Array(text.unicodeScalars)
    var i = 0
    while i < scalars.count {
      let v = scalars[i].value
      // A word: a run of letters (and marks inside it).
      if scalars[i].properties.isAlphabetic {
        var j = i
        var scripts = Set<Script>()
        var wordHigh = 0, wordLetters = 0, caseFlips = 0, marks = 0
        var sawLower = false
        while j < scalars.count, scalars[j].properties.isAlphabetic {
          let s = scalars[j]
          let sv = s.value
          wordLetters += 1
          if sv >= 0x80 { wordHigh += 1 }
          if let script = scriptOf(sv) {
            // ASCII letters inside a word of another script break it; alone they are Latin.
            scripts.insert(script)
          } else if s.properties.generalCategory == .nonspacingMark {
            marks += 1
          } else {
            scripts.insert(.latin)
            bad += 1
          }
          if s.properties.isLowercase {
            sawLower = true
          } else if s.properties.isUppercase, sawLower {
            caseFlips += 1
          }
          if candidate.script == .cyrillic {
            if (0x430...0x44F).contains(sv) || (0x410...0x42F).contains(sv) {
              letters += 1
              if "аеёиоуыэюяАЕЁИОУЫЭЮЯ".unicodeScalars.contains(s) { vowels += 1 }
              if sv == 0x44A || sv == 0x42A { hardSign += 1 }
              if sv == 0x439 || sv == 0x419 { shortI += 1 }
            }
          } else if candidate.script == .greek, (0x370...0x3FF).contains(sv) {
            letters += 1
            if "αεηιουωάέήίόύώΑΕΗΙΟΥΩΆΈΉΊΌΎΏϊϋΐΰ".unicodeScalars.contains(s) { vowels += 1 }
          }
          if typical.contains(s) { good += 0.5 }
          j += 1
        }
        high += wordHigh
        if wordHigh > 0 {
          var plausible = scripts.count == 1
          if plausible, scripts.first == .latin, wordLetters >= 3, wordHigh * 2 > wordLetters, candidate.script == .latin {
            // Western words are mostly ASCII letters: a word of accented letters is another script.
            plausible = false
          }
          if plausible, caseFlips > 0 { plausible = false }
          if plausible, marks * 3 > wordLetters { plausible = false }
          if plausible || scripts.count > 1, !scripts.allSatisfy({ matches($0, candidate.script) }) { plausible = false }
          if !plausible, scripts.count > 1, scripts.allSatisfy({ matches($0, candidate.script) }),
             [.japanese, .korean].contains(candidate.script) {
            // Kana or hangul run straight into kanji / hanja without spaces.
            plausible = caseFlips == 0
          }
          let word = scalars[i..<j]
          if plausible, candidate.script == .greek {
            // Greek writes ς only at the end of a word and σ never there.
            if word.last == "σ" || word.dropLast().contains("ς") { plausible = false }
          }
          if plausible, candidate.script == .hebrew, let last = word.last, "ךםןףץ".unicodeScalars.contains(last) { good += 0.5 }
          if plausible { good += Double(wordHigh) } else { bad += Double(wordHigh) }
        }
        i = j
        continue
      }
      if v >= 0x80 {
        high += 1
        let p = scalars[i].properties
        if (0xFF61...0xFF9F).contains(v) || (0xE000...0xF8FF).contains(v) || v == 0xFFFD || p.generalCategory == .control {
          bad += 2
        } else if candidate.script == .chinese || candidate.script == .japanese || candidate.script == .korean {
          // Full-width punctuation is normal in East Asian text.
          if (0x3000...0x303F).contains(v) || (0xFF01...0xFF60).contains(v) { good += 1 }
        } else if i > 0, i + 1 < scalars.count, scalars[i - 1].properties.isAlphabetic, scalars[i + 1].properties.isAlphabetic,
                  !"’‘'-–·".unicodeScalars.contains(scalars[i]) {
          // A symbol inside a word is a letter of another code page.
          bad += 1.5
        }
      }
      i += 1
    }
    // CJK candidates: commonness decides between them and over random pairs.
    if candidate.script == .chinese {
      for s in scalars where scriptOf(s.value) == .chinese {
        good -= 0.5
        if chineseCommon.contains(s) { good += 1 }
        if typical.contains(s) { good += 1.5 }
      }
    }
    if candidate.script == .korean {
      for s in scalars where scriptOf(s.value) == .chinese { good -= 0.7 }
    }
    if letters >= 20 {
      let ratio = Double(vowels) / Double(letters)
      if ratio < 0.25 || ratio > 0.6 { bad += Double(letters) }
      if candidate.script == .cyrillic, Double(hardSign) > Double(letters) * 0.02 || Double(shortI) > Double(letters) * 0.05 {
        bad += Double(letters)
      }
    }
    return (good - 2 * bad) / Double(max(high, 1))
  }

  private static func matches(_ word: Script, _ candidate: Script) -> Bool {
    switch candidate {
    case .chinese: return word == .chinese
    case .japanese: return word == .japanese || word == .chinese
    case .korean: return word == .korean || word == .chinese
    default: return word == candidate
    }
  }
}

// MARK: - Colours

enum SubtitleColour {
  private static let named: [String: UInt32] = [
    "white": 0xFFFFFF, "black": 0x000000, "red": 0xFF0000, "green": 0x008000, "lime": 0x00FF00, "blue": 0x0000FF,
    "yellow": 0xFFFF00, "cyan": 0x00FFFF, "aqua": 0x00FFFF, "magenta": 0xFF00FF, "fuchsia": 0xFF00FF,
    "silver": 0xC0C0C0, "gray": 0x808080, "grey": 0x808080, "maroon": 0x800000, "olive": 0x808000, "navy": 0x000080,
    "purple": 0x800080, "teal": 0x008080, "orange": 0xFFA500, "pink": 0xFFC0CB, "greenyellow": 0xADFF2F,
    "gold": 0xFFD700, "brown": 0xA52A2A, "violet": 0xEE82EE, "transparent": 0x000000,
  ]

  /// A CSS-like colour as 0xRRGGBB.
  static func rgb(_ raw: String) -> UInt32? {
    let s = raw.trimmingCharacters(in: .whitespaces).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    if let v = named[s] { return v }
    if s.hasPrefix("#") || (s.count == 6 && UInt32(s, radix: 16) != nil) {
      let hex = s.hasPrefix("#") ? String(s.dropFirst()) : s
      guard let v = UInt32(hex, radix: 16) else { return nil }
      switch hex.count {
      case 3: return (v >> 8 & 0xF) * 0x110000 | (v >> 4 & 0xF) * 0x1100 | (v & 0xF) * 0x11
      case 6: return v
      case 8: return v >> 8
      default: return nil
      }
    }
    if s.hasPrefix("rgb"), let open = s.firstIndex(of: "("), let close = s.firstIndex(of: ")"), open < close {
      let parts = s[s.index(after: open)..<close].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
      guard parts.count >= 3 else { return nil }
      let c = parts.prefix(3).map { p -> UInt32 in
        if p.hasSuffix("%") { return UInt32(max(0, min(255, (Double(p.dropLast()) ?? 0) * 2.55))) }
        return UInt32(max(0, min(255, Int(p) ?? 0)))
      }
      return c[0] << 16 | c[1] << 8 | c[2]
    }
    return nil
  }

  /// 0xRRGGBB as an ASS colour value (`&HBBGGRR&`).
  static func ass(_ rgb: UInt32) -> String {
    String(format: "&H%02X%02X%02X&", rgb & 0xFF, rgb >> 8 & 0xFF, rgb >> 16 & 0xFF)
  }

  static func assTag(_ raw: String) -> String? { rgb(raw).map { "{\\c\(ass($0))}" } }
}

// MARK: - Markup

enum SubtitleMarkup {
  /// HTML-like subtitle markup as ASS override tags: `<i> <b> <u> <s>`, `<font color>`, WebVTT
  /// `<c.class>` (named colours, and [classColours] from a style block), voices, ruby (the base
  /// text), inline timestamps (dropped), `<br>` and line breaks (`\N`), and entities. Existing ASS
  /// tags (`{\an8}`) are kept. [classStyles] maps a class to extra ASS tags.
  static func toAss(_ input: String, classStyles: [String: String] = [:], newlines: Bool = true) -> String {
    var out = ""
    var colours: [String?] = []
    var skipDepth = 0
    var i = input.startIndex
    while i < input.endIndex {
      let ch = input[i]
      if ch == "<", let close = input[i...].prefix(512).firstIndex(of: ">"), !input[input.index(after: i)..<close].contains("<") {
        let raw = String(input[input.index(after: i)..<close])
        i = input.index(after: close)
        var tag = raw.trimmingCharacters(in: .whitespaces)
        let closing = tag.hasPrefix("/")
        if closing { tag.removeFirst() }
        if tag.hasSuffix("/") { tag.removeLast() }
        let nameEnd = tag.firstIndex { $0 == " " || $0 == "." || $0 == "\t" } ?? tag.endIndex
        let name = tag[..<nameEnd].lowercased()
        // Inline timestamps (<00:01.000>) go; text that only looks like a tag (<<Title>>) stays.
        if name.first?.isNumber == true { continue }
        guard Self.knownTags.contains(name) else {
          if skipDepth == 0 { out += "<" + raw + ">" }
          continue
        }
        if skipDepth > 0 {
          if name == "rt" || name == "rp" { skipDepth += closing ? -1 : 1 }
          continue
        }
        switch name {
        case "i", "em": out += closing ? "{\\i0}" : "{\\i1}"
        case "b", "strong": out += closing ? "{\\b0}" : "{\\b1}"
        case "u": out += closing ? "{\\u0}" : "{\\u1}"
        case "s", "strike", "del": out += closing ? "{\\s0}" : "{\\s1}"
        case "br": out += "\\N"
        case "rt", "rp": if !closing { skipDepth = 1 }
        case "font", "c", "span":
          if closing {
            if !colours.isEmpty {
              colours.removeLast()
              out += colours.last.flatMap { $0 }.map { "{\\c\($0)}" } ?? "{\\c}"
            }
            continue
          }
          var colour: String?
          var extra = ""
          if name == "c" || name == "span" {
            let classes = tag.split(separator: ".").dropFirst().map { String($0.split(separator: " ").first ?? "").lowercased() }
            for c in classes {
              if let tags = classStyles[c] { extra += tags }
              if let rgb = SubtitleColour.rgb(c) { colour = SubtitleColour.ass(rgb) }
              if c.hasPrefix("bg_") { continue }
            }
          }
          if let value = attribute(tag, "color"), let rgb = SubtitleColour.rgb(value) { colour = SubtitleColour.ass(rgb) }
          if let style = attribute(tag, "style"), let value = cssValue(style, "color"), let rgb = SubtitleColour.rgb(value) {
            colour = SubtitleColour.ass(rgb)
          }
          colours.append(colour ?? colours.last.flatMap { $0 })
          if let colour { out += "{\\c\(colour)}" }
          out += extra
        default:
          // Voices, languages, classes without a colour, ruby bases, timestamps, unknown tags.
          break
        }
        continue
      }
      if skipDepth > 0 {
        i = input.index(after: i)
        continue
      }
      if ch == "&", let semi = input[i...].prefix(10).firstIndex(of: ";") {
        let entity = String(input[input.index(after: i)..<semi]).lowercased()
        if let text = Self.entity(entity) {
          out += text
          i = input.index(after: semi)
          continue
        }
      }
      if ch == "\n" || ch == "\r\n" {
        out += newlines ? "\\N" : " "
      } else if ch != "\r" {
        out.append(ch)
      }
      i = input.index(after: i)
    }
    return out
  }

  /// Tags of the HTML-like subtitle formats; anything else in angle brackets is text.
  private static let knownTags: Set<String> = [
    "i", "em", "b", "strong", "u", "s", "strike", "del", "br", "rt", "rp", "font", "c", "span", "v", "lang", "ruby", "p",
    "div", "small", "big", "sub", "sup", "a", "center", "h1", "h2", "h3", "h4", "h5", "h6", "html", "body", "head",
    "title", "sync", "sami", "ul", "li", "ol", "q", "tt", "dfn", "abbr", "cite", "code", "kbd", "samp", "var", "ins", "mark",
  ]

  private static func entity(_ name: String) -> String? {
    switch name {
    case "amp": return "&"
    case "lt": return "<"
    case "gt": return ">"
    case "quot": return "\""
    case "apos": return "'"
    case "nbsp": return "\\h"
    case "lrm": return "\u{200E}"
    case "rlm": return "\u{200F}"
    default:
      if name.hasPrefix("#x"), let v = UInt32(name.dropFirst(2), radix: 16), let s = Unicode.Scalar(v) { return String(s) }
      if name.hasPrefix("#"), let v = UInt32(name.dropFirst()), let s = Unicode.Scalar(v) { return String(s) }
      return nil
    }
  }

  /// The value of [name]="…" (or '…' or bare) in a tag's text.
  static func attribute(_ tag: String, _ name: String) -> String? {
    let lower = tag.lowercased()
    var search = lower.startIndex
    while let r = lower.range(of: name, range: search..<lower.endIndex) {
      search = r.upperBound
      // A whole attribute name: preceded by a space or the start.
      if r.lowerBound > lower.startIndex {
        let before = lower[lower.index(before: r.lowerBound)]
        guard before == " " || before == "\t" || before == "\n" else { continue }
      }
      var j = r.upperBound
      while j < lower.endIndex, lower[j] == " " { j = lower.index(after: j) }
      guard j < lower.endIndex, lower[j] == "=" else { continue }
      j = lower.index(after: j)
      while j < lower.endIndex, lower[j] == " " { j = lower.index(after: j) }
      guard j < lower.endIndex else { return "" }
      let offset = lower.distance(from: lower.startIndex, to: j)
      let original = tag.index(tag.startIndex, offsetBy: offset)
      let quote = tag[original]
      if quote == "\"" || quote == "'" {
        let rest = tag[tag.index(after: original)...]
        return String(rest.prefix { $0 != quote })
      }
      return String(tag[original...].prefix { $0 != " " && $0 != ">" && $0 != "\t" })
    }
    return nil
  }

  /// A property of an inline CSS declaration list (`color: red; font-style: italic`).
  static func cssValue(_ css: String, _ property: String) -> String? {
    for part in css.split(separator: ";") {
      let kv = part.split(separator: ":", maxSplits: 1)
      guard kv.count == 2, kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == property else { continue }
      return kv[1].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
  }

  /// ASS tags for a CSS declaration list (colour, italic, bold, underline).
  static func assTags(css: String) -> String {
    var tags = ""
    if let colour = cssValue(css, "color").flatMap(SubtitleColour.rgb) { tags += "\\c\(SubtitleColour.ass(colour))" }
    if cssValue(css, "font-style")?.lowercased() == "italic" { tags += "\\i1" }
    if let weight = cssValue(css, "font-weight")?.lowercased(), weight == "bold" || (Int(weight) ?? 0) >= 600 { tags += "\\b1" }
    if cssValue(css, "text-decoration")?.lowercased().contains("underline") == true { tags += "\\u1" }
    if cssValue(css, "text-decoration")?.lowercased().contains("line-through") == true { tags += "\\s1" }
    return tags.isEmpty ? "" : "{\(tags)}"
  }
}

// MARK: - Times

enum SubtitleClock {
  /// `[h:]m:s[.,]fraction` (the fraction's digits as a decimal fraction) in nanoseconds.
  static func ns(_ raw: Substring) -> Int64? {
    let s = raw.trimmingCharacters(in: .whitespaces)
    guard !s.isEmpty, s.count < 32 else { return nil }
    var negative = false
    var body = Substring(s)
    if body.hasPrefix("-") {
      negative = true
      body = body.dropFirst()
    }
    var fractionNs: Int64 = 0
    if let dot = body.lastIndex(where: { $0 == "." || $0 == "," }) {
      let digits = body[body.index(after: dot)...]
      guard digits.allSatisfy(\.isNumber), digits.count <= 9 else { return nil }
      if !digits.isEmpty, let v = Int64(digits) {
        var scale: Int64 = 1
        for _ in 0..<(9 - digits.count) { scale *= 10 }
        fractionNs = v * scale
      }
      body = body[..<dot]
    }
    let parts = body.split(separator: ":", omittingEmptySubsequences: false)
    guard (1...3).contains(parts.count) else { return nil }
    var seconds: Int64 = 0
    for p in parts {
      guard !p.isEmpty, p.count <= 6, p.allSatisfy(\.isNumber), let v = Int64(p) else { return nil }
      seconds = seconds * 60 + v
    }
    let total = seconds * 1_000_000_000 + fractionNs
    return negative ? -total : total
  }

  static func ns(_ raw: String) -> Int64? { ns(Substring(raw)) }
}
