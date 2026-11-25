// OWNER: NAT-03
//
// Subtitle files next to a video, read by the native engine (docs/v1.2/player/NATIVE_ENGINE.md,
// step 2). Every text format becomes the same document: timed cues whose text is in ASS override
// markup (`{\i1}`, `{\c&HBBGGRR&}`, `{\an8}`, `\N` line breaks), plus an ASS script header for the
// formats that bring their own styles. NativeSubtitles draws them with the ASS renderer.
//
// - Formats, told by their content first and the extension second: SubRip (.srt), WebVTT (.vtt:
//   cue settings as positions, voices, classes, ruby, STYLE blocks), SSA/ASS, MicroDVD (.sub,
//   frame-based, with its style codes and the frame rate on the first line), SubViewer 1 and 2,
//   SAMI (.smi, one track per language class), TTML / DFXP / IMSC (SubtitleTtml.swift), LRC lyrics,
//   YouTube SBV, MPL2, TMPlayer, and VobSub .idx/.sub picture pairs.
// - Encodings: SubtitleTextEncoding (byte-order marks, UTF-8, then a guess among legacy code
//   pages); a caller can force one.
// - Discovery: files whose name starts with the video's (with language and flag suffixes such as
//   `.en.srt`, `.eng.forced.srt`, `.pt-BR.vtt`), files in a `Subs/` or `Subtitles/` folder beside
//   it (or `Subs/<video name>/`), libmpv's looser "name contains the video's" for the common text
//   formats.
//
// Foundation only, so the Mac harness compiles it. Nothing is logged (rule 30).

import Foundation

/// One subtitle line: shown from [startNs] to [endNs].
struct SubtitleCue {
  var startNs: Int64
  var endNs: Int64
  /// ASS override markup with `\N` line breaks.
  var text: String
  var style = "Default"
  var layer = 0
  var marginL: Double?
  var marginR: Double?
  var marginV: Double?
}

/// A subtitle file (or one language of it), ready to draw.
struct SubtitleDocument {
  enum Format: String {
    case srt, webvtt, ass, microdvd, subviewer1, subviewer2, sami, ttml, lrc, sbv, mpl2, tmplayer
  }

  var format: Format
  /// An ASS script header (styles, play resolution) when the file has one; nil: the default look.
  var header: String?
  var cues: [SubtitleCue]
  var language: String?
  var title: String?
}

enum SubtitleFiles {
  /// Extensions of text subtitle files (and `.idx` for VobSub).
  static let extensions: Set<String> = [
    "srt", "vtt", "webvtt", "ass", "ssa", "sub", "smi", "sami", "ttml", "dfxp", "xml", "lrc", "sbv", "mpl", "mpl2", "txt", "idx",
  ]

  /// Video frame rate assumed for frame-based files that don't state one.
  static let defaultFps = 24000.0 / 1001.0

  // MARK: Reading

  /// The documents in a subtitle file's bytes (SAMI may hold several languages). [fps] is the
  /// video's frame rate for MicroDVD files without their own; [encoding] forces a character set.
  static func parse(_ data: Data, extension ext: String = "", fps: Double? = nil, encoding: String.Encoding? = nil)
    -> [SubtitleDocument] {
    guard data.count < 64 * 1024 * 1024, let (raw, _) = SubtitleTextEncoding.decode(data, forced: encoding) else { return [] }
    let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    guard let format = detect(text, extension: ext.lowercased()) else { return [] }
    // Cues in time order (files written out of order still show right; the stable sort keeps the
    // file's order for equal starts, which ASS layering relies on).
    return documents(text, format: format, fps: fps).map { d in
      var d = d
      d.cues = d.cues.enumerated().sorted { ($0.element.startNs, $0.offset) < ($1.element.startNs, $1.offset) }.map { $0.element }
      return d
    }
  }

  private static func documents(_ text: String, format: SubtitleDocument.Format, fps: Double?) -> [SubtitleDocument] {
    switch format {
    case .srt: return [SubtitleDocument(format: .srt, header: nil, cues: srt(text))]
    case .webvtt: return [webvtt(text)]
    case .ass: return [ass(text)]
    case .microdvd: return [SubtitleDocument(format: .microdvd, header: nil, cues: microdvd(text, fps: fps))]
    case .subviewer1: return [SubtitleDocument(format: .subviewer1, header: nil, cues: subviewer1(text))]
    case .subviewer2, .sbv: return [SubtitleDocument(format: format, header: nil, cues: subviewer2(text))]
    case .sami: return sami(text)
    case .ttml: return SubtitleTtml.sidecar(text).map { [$0] } ?? []
    case .lrc: return [lrc(text)]
    case .mpl2: return [SubtitleDocument(format: .mpl2, header: nil, cues: mpl2(text))]
    case .tmplayer: return [SubtitleDocument(format: .tmplayer, header: nil, cues: tmplayer(text))]
    }
  }

  /// The format of [text]: its content decides, the extension breaks ties.
  static func detect(_ text: String, extension ext: String) -> SubtitleDocument.Format? {
    let head = String(text.prefix(8192))
    let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    if trimmed.hasPrefix("WEBVTT") { return .webvtt }
    if lower.contains("[script info]") || lower.contains("[v4+ styles]") || lower.contains("[v4 styles]") { return .ass }
    if lower.hasPrefix("<sami") || lower.contains("<sync start") { return .sami }
    if lower.contains("<tt ") || lower.contains("<tt>") || lower.contains("<tt:tt") { return .ttml }
    let lines = head.split(separator: "\n", omittingEmptySubsequences: true).prefix(60).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    func count(_ test: (String) -> Bool) -> Int { lines.reduce(0) { $0 + (test($1) ? 1 : 0) } }
    if count({ $0.contains("-->") }) > 0 { return ext == "vtt" || ext == "webvtt" ? .webvtt : .srt }
    if count({ $0.range(of: #"^\{-?\d+\}\{-?\d*\}"#, options: .regularExpression) != nil }) > 0 { return .microdvd }
    if count({ $0.range(of: #"^\[\d+\]\[\d*\]"#, options: .regularExpression) != nil }) > 0 { return .mpl2 }
    if count({ $0.range(of: #"^\d{1,2}:\d{2}:\d{2}[.,]\d{1,3}\s*,\s*\d{1,2}:\d{2}:\d{2}[.,]\d{1,3}"#, options: .regularExpression) != nil }) > 0 {
      return lower.contains("[information]") || lower.contains("[subtitle]") || ext == "sub" ? .subviewer2 : .sbv
    }
    if count({ $0.range(of: #"^\[\d{1,2}:\d{2}:\d{2}\]$"#, options: .regularExpression) != nil }) > 0 { return .subviewer1 }
    if count({ $0.range(of: #"^\[\d+:\d{1,2}([.:]\d{1,3})?\]"#, options: .regularExpression) != nil }) > 0 { return .lrc }
    if count({ $0.range(of: #"^\d{1,2}:\d{2}:\d{2}([.,]\d{1,3})?(,\d)?[:= ]"#, options: .regularExpression) != nil }) > 0 {
      return .tmplayer
    }
    switch ext {
    case "srt": return .srt
    case "vtt", "webvtt": return .webvtt
    case "ass", "ssa": return .ass
    case "smi", "sami": return .sami
    case "ttml", "dfxp": return .ttml
    case "lrc": return .lrc
    case "sbv": return .sbv
    default: return nil
    }
  }

  // MARK: SubRip

  static func srt(_ text: String) -> [SubtitleCue] {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let timings = lines.indices.filter { lines[$0].contains("-->") }
    var cues: [SubtitleCue] = []
    for (k, at) in timings.enumerated() {
      let parts = lines[at].components(separatedBy: "-->")
      guard parts.count == 2, let start = srtTime(parts[0]), let end = srtTime(parts[1]) else { continue }
      var body = Array(lines[(at + 1)..<(k + 1 < timings.count ? timings[k + 1] : lines.count)])
      // The next cue's counter, then blank lines, end this one.
      while let last = body.last, last.trimmingCharacters(in: .whitespaces).isEmpty { body.removeLast() }
      if k + 1 < timings.count, let last = body.last, !last.isEmpty, last.trimmingCharacters(in: .whitespaces).allSatisfy(\.isNumber) {
        body.removeLast()
      }
      while let last = body.last, last.trimmingCharacters(in: .whitespaces).isEmpty { body.removeLast() }
      let joined = body.joined(separator: "\n")
      guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
      cues.append(SubtitleCue(startNs: start, endNs: max(end, start), text: SubtitleMarkup.toAss(joined)))
    }
    return cues
  }

  /// A SubRip time (`HH:MM:SS,mmm`, also with `.` or fewer fields); anything after it is ignored.
  private static func srtTime(_ raw: String) -> Int64? {
    let token = raw.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? ""
    return SubtitleClock.ns(token)
  }

  // MARK: WebVTT

  static func webvtt(_ text: String) -> SubtitleDocument {
    var cues: [SubtitleCue] = []
    var classStyles: [String: String] = [:]
    let blocks = text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\n")) }
    for (index, block) in blocks.enumerated() where !block.isEmpty {
      var lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
      if index == 0, lines.first?.hasPrefix("WEBVTT") == true || lines.first?.hasPrefix("\u{FEFF}WEBVTT") == true {
        // The header block (X-TIMESTAMP-MAP lines too): HLS segments map their times with it; a
        // whole file keeps its own times.
        lines.removeFirst()
        guard lines.contains(where: { $0.contains("-->") }) else { continue }
        lines = Array(lines.drop { !$0.contains("-->") })
      }
      guard let first = lines.first else { continue }
      if first.hasPrefix("NOTE") { continue }
      if first.hasPrefix("STYLE") {
        readVttStyles(lines.dropFirst().joined(separator: "\n"), into: &classStyles)
        continue
      }
      if first.hasPrefix("REGION") || first.hasPrefix("Region:") { continue }
      guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
      if let cue = vttCue(timing: lines[timing], payload: lines[(timing + 1)...].joined(separator: "\n"), classStyles: classStyles) {
        cues.append(cue)
      }
    }
    return SubtitleDocument(format: .webvtt, header: nil, cues: cues)
  }

  /// One WebVTT cue from its timing line ("start --> end settings") and payload.
  static func vttCue(timing: String, payload: String, classStyles: [String: String] = [:]) -> SubtitleCue? {
    let parts = timing.components(separatedBy: "-->")
    guard parts.count == 2 else { return nil }
    let rest = parts[1].trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true)
    guard let start = SubtitleClock.ns(parts[0].trimmingCharacters(in: .whitespaces)), let endToken = rest.first,
          let end = SubtitleClock.ns(endToken) else { return nil }
    let text = vttText(payload: payload, settings: rest.dropFirst().joined(separator: " "), classStyles: classStyles)
    guard !text.isEmpty else { return nil }
    return SubtitleCue(startNs: start, endNs: max(end, start), text: text)
  }

  /// A WebVTT payload and its cue settings as ASS markup (the play resolution of the default SRT
  /// look is 384×288).
  static func vttText(payload: String, settings: String, classStyles: [String: String] = [:]) -> String {
    var lineValue: String?, positionValue: String?, align: String?
    for setting in settings.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
      let kv = setting.split(separator: ":", maxSplits: 1).map(String.init)
      guard kv.count == 2 else { continue }
      let value = kv[1].split(separator: ",").first.map(String.init) ?? kv[1]
      switch kv[0] {
      case "line": lineValue = value
      case "position": positionValue = value
      case "align": align = value
      default: break
      }
    }
    let column: Int
    switch align {
    case "start", "left": column = 1
    case "end", "right": column = 3
    default: column = 2
    }
    var prefix = ""
    func percent(_ v: String?) -> Double? {
      guard let v, v.hasSuffix("%"), let n = Double(v.dropLast()) else { return nil }
      return max(0, min(100, n))
    }
    if let y = percent(lineValue) {
      let x = percent(positionValue) ?? (column == 1 ? 10 : column == 3 ? 90 : 50)
      let row = y < 50 ? 6 : 0
      prefix = String(format: "{\\an%d\\pos(%.0f,%.0f)}", column + row, x * 3.84, y * 2.88)
    } else if let n = lineValue.flatMap({ Int($0) }) {
      // A line number counts from the top when positive, from the bottom when negative.
      prefix = n >= 0 ? "{\\an\(column + 6)}" : (column == 2 ? "" : "{\\an\(column)}")
    } else if let x = percent(positionValue) {
      prefix = String(format: "{\\an%d\\pos(%.0f,%.0f)}", column, x * 3.84, 274.0)
    } else if column != 2 {
      prefix = "{\\an\(column)}"
    }
    let body = SubtitleMarkup.toAss(payload.trimmingCharacters(in: .newlines), classStyles: classStyles)
    let visible = body.replacingOccurrences(of: "\\N", with: "").replacingOccurrences(of: "\\h", with: "")
      .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
    guard !visible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
    return prefix + body
  }

  /// A Matroska `S_TEXT/WEBVTT` block (the cue payload) with its BlockAdditional (identifier,
  /// settings and comments on separate lines; the line that reads as settings is taken), as the
  /// SRT-style text with ASS tags the engine's text tracks carry.
  static func matroskaWebVtt(_ block: Data, additional: Data?) -> Data {
    var settings = ""
    if let additional {
      let keys = ["line:", "position:", "align:", "size:", "vertical:", "region:"]
      for line in String(decoding: additional, as: UTF8.self).split(whereSeparator: \.isNewline) where keys.contains(where: { line.contains($0) }) {
        settings = String(line)
        break
      }
    }
    return Data(vttText(payload: String(decoding: block, as: UTF8.self), settings: settings).utf8)
  }

  /// `::cue(.name) { color: …; font-style: italic }` rules as ASS tags by class.
  private static func readVttStyles(_ css: String, into styles: inout [String: String]) {
    var rest = Substring(css)
    while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
      let selector = rest[..<open]
      let body = String(rest[rest.index(after: open)..<close])
      rest = rest[rest.index(after: close)...]
      guard let dot = selector.range(of: ".") else { continue }
      let name = selector[dot.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }.lowercased()
      let tags = SubtitleMarkup.assTags(css: body)
      if !name.isEmpty, !tags.isEmpty { styles[name] = tags }
    }
  }

  // MARK: SSA / ASS

  static func ass(_ text: String) -> SubtitleDocument {
    var cues: [SubtitleCue] = []
    var format: [String] = []
    var inEvents = false
    var headerEnd = text.endIndex
    for rawLine in text.split(separator: "\n") {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") {
        inEvents = line.lowercased() == "[events]"
        if inEvents, let r = text.range(of: String(rawLine)) { headerEnd = min(headerEnd, r.lowerBound) }
        continue
      }
      guard inEvents, let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].lowercased()
      let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
      if key == "format" {
        format = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
      }
      guard key == "dialogue" else { continue }
      // SSA files often lack the Format line: the classic field order stands in.
      let fields = format.isEmpty ? ["marked", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"] : format
      let f = value.split(separator: ",", maxSplits: fields.count - 1, omittingEmptySubsequences: false).map(String.init)
      guard f.count == fields.count else { continue }
      func field(_ name: String) -> String? { fields.firstIndex(of: name).map { f[$0].trimmingCharacters(in: .whitespaces) } }
      guard let start = field("start").flatMap({ SubtitleClock.ns($0) }), let end = field("end").flatMap({ SubtitleClock.ns($0) }) else {
        continue
      }
      func margin(_ name: String) -> Double? { field(name).flatMap(Double.init).flatMap { $0 == 0 ? nil : $0 } }
      cues.append(SubtitleCue(startNs: start, endNs: max(end, start), text: fields.firstIndex(of: "text").map { f[$0] } ?? "",
                              style: field("style") ?? "Default", layer: Int(field("layer") ?? "") ?? 0,
                              marginL: margin("marginl"), marginR: margin("marginr"), marginV: margin("marginv")))
    }
    return SubtitleDocument(format: .ass, header: String(text[..<headerEnd]), cues: cues)
  }

  // MARK: MicroDVD

  static func microdvd(_ text: String, fps given: Double?) -> [SubtitleCue] {
    var fps = given.flatMap { $0 > 1 && $0 < 200 ? $0 : nil } ?? defaultFps
    var defaults = ""
    var raw: [(start: Int64, end: Int64?, text: String)] = []
    for (n, rawLine) in text.split(separator: "\n").enumerated() {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("{DEFAULT}") {
        defaults = String(line.dropFirst(9))
        continue
      }
      guard line.hasPrefix("{"), let a = line.firstIndex(of: "}"), let start = Int64(line[line.index(after: line.startIndex)..<a]) else {
        continue
      }
      var rest = line[line.index(after: a)...]
      var end: Int64?
      if rest.hasPrefix("{"), let b = rest.firstIndex(of: "}") {
        let value = rest[rest.index(after: rest.startIndex)..<b]
        if value.isEmpty || Int64(value) != nil {
          end = Int64(value)
          rest = rest[rest.index(after: b)...]
        }
      }
      // The first cue may state the frame rate instead of text.
      if n < 3, raw.isEmpty, start <= 1, let rate = Double(rest.prefix { $0.isNumber || $0 == "." }), rate > 1, rate < 200,
         rest.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "fps", with: "")
         .trimmingCharacters(in: .whitespaces).allSatisfy({ $0.isNumber || $0 == "." }) {
        fps = rate
        continue
      }
      raw.append((start, end, String(rest)))
    }
    var cues: [SubtitleCue] = []
    for (i, r) in raw.enumerated() {
      let start = Int64(Double(r.start) / fps * 1e9)
      var end: Int64
      if let e = r.end { end = Int64(Double(e) / fps * 1e9) } else {
        // No end: until the next line, or a few seconds.
        let next = raw[(i + 1)...].first { $0.start > r.start }.map { Int64(Double($0.start) / fps * 1e9) }
        end = min(next ?? start + 4_000_000_000, start + 10_000_000_000)
      }
      let body = microdvdText(r.text, defaults: defaults)
      guard !body.isEmpty else { continue }
      cues.append(SubtitleCue(startNs: start, endNs: max(end, start), text: body))
    }
    return cues
  }

  /// MicroDVD control codes ({y:i}, {c:$BBGGRR}, {f:…}, {s:…}, lower case for one line, upper case
  /// for the whole cue) and `|` line breaks as ASS markup.
  private static func microdvdText(_ text: String, defaults: String) -> String {
    func codes(_ s: inout Substring) -> (whole: String, line: String) {
      var whole = "", line = ""
      while s.hasPrefix("{"), let close = s.firstIndex(of: "}") {
        let code = s[s.index(after: s.startIndex)..<close]
        s = s[s.index(after: close)...]
        guard code.count >= 2, code.dropFirst().first == ":" else { continue }
        let key = code.first!
        let value = code.dropFirst(2)
        var tags = ""
        switch key.lowercased() {
        case "y":
          for flag in value.lowercased() {
            switch flag {
            case "i": tags += "\\i1"
            case "b": tags += "\\b1"
            case "u": tags += "\\u1"
            case "s": tags += "\\s1"
            default: break
            }
          }
        case "c":
          let hex = value.drop { $0 == "$" || $0 == "#" }
          if let v = UInt32(hex, radix: 16) { tags += String(format: "\\c&H%06X&", v & 0xFFFFFF) }
        case "f": tags += "\\fn\(value)"
        case "s": if let size = Int(value) { tags += "\\fs\(size)" }
        default: break
        }
        if key.isUppercase { whole += tags } else { line += tags }
      }
      return (whole, line)
    }
    var head = Substring(defaults)
    let base = codes(&head)
    var whole = base.whole + base.line
    var out: [String] = []
    for part in text.split(separator: "|", omittingEmptySubsequences: false) {
      var s = part
      let c = codes(&s)
      // Upper-case codes hold from here to the end of the cue, lower-case ones for this line.
      var startTags = c.whole
      whole += c.whole
      var lineTags = c.line
      if s.hasPrefix("/") {
        // A leading slash is italics for the line.
        s = s.dropFirst()
        lineTags += "\\i1"
      }
      if out.isEmpty { startTags = whole }
      startTags += lineTags
      var line = startTags.isEmpty ? "" : "{\(startTags)}"
      line += s.trimmingCharacters(in: .whitespaces)
      if !lineTags.isEmpty { line += "{\\r}" + (whole.isEmpty ? "" : "{\(whole)}") }
      out.append(line)
    }
    var joined = out.joined(separator: "\\N")
    while joined.hasSuffix("{\\r}") { joined.removeLast(4) }
    let visible = joined.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression).replacingOccurrences(of: "\\N", with: "")
    return visible.trimmingCharacters(in: .whitespaces).isEmpty ? "" : joined
  }

  // MARK: SubViewer

  /// SubViewer 1: `[hh:mm:ss]` then the text (`|` breaks lines); each line shows until the next.
  static func subviewer1(_ text: String) -> [SubtitleCue] {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    var marks: [(ns: Int64, text: String)] = []
    // [DELAY] on its own line, the seconds on the next, shifts every line.
    var delayNs: Int64 = 0
    if let d = lines.firstIndex(where: { $0.uppercased() == "[DELAY]" }), d + 1 < lines.count, let v = Double(lines[d + 1]) {
      delayNs = Int64(v * 1e9)
    }
    var i = 0
    while i < lines.count {
      let line = lines[i]
      if line.count == 10, line.hasPrefix("["), line.hasSuffix("]"), let t = SubtitleClock.ns(line.dropFirst().dropLast()) {
        let body = i + 1 < lines.count && !(lines[i + 1].hasPrefix("[") && lines[i + 1].hasSuffix("]")) ? lines[i + 1] : ""
        marks.append((max(0, t + delayNs), body))
        i += body.isEmpty ? 1 : 2
        continue
      }
      i += 1
    }
    var cues: [SubtitleCue] = []
    for (k, m) in marks.enumerated() where !m.text.isEmpty {
      let end = k + 1 < marks.count ? marks[k + 1].ns : m.ns + 4_000_000_000
      cues.append(SubtitleCue(startNs: m.ns, endNs: max(end, m.ns), text: m.text.replacingOccurrences(of: "|", with: "\\N")))
    }
    return cues
  }

  /// SubViewer 2 and YouTube SBV: a `start,end` line, then text lines up to a blank line
  /// (`[br]` breaks lines in SubViewer 2).
  static func subviewer2(_ text: String) -> [SubtitleCue] {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    var cues: [SubtitleCue] = []
    var i = 0
    while i < lines.count {
      let line = lines[i]
      i += 1
      let parts = line.split(separator: ",")
      guard parts.count == 2, parts[0].contains(":"), let start = SubtitleClock.ns(parts[0]), let end = SubtitleClock.ns(parts[1]) else {
        continue
      }
      var body: [String] = []
      while i < lines.count, !lines[i].isEmpty {
        // A cue running into the next timing line without a blank line ends there.
        let next = lines[i].split(separator: ",")
        if next.count == 2, next[0].contains(":"), SubtitleClock.ns(next[0]) != nil, SubtitleClock.ns(next[1]) != nil { break }
        body.append(lines[i])
        i += 1
      }
      let joined = body.joined(separator: "\n").replacingOccurrences(of: "[br]", with: "\n", options: .caseInsensitive)
      let markup = SubtitleMarkup.toAss(joined)
      guard !markup.replacingOccurrences(of: "\\N", with: "").trimmingCharacters(in: .whitespaces).isEmpty else { continue }
      cues.append(SubtitleCue(startNs: start, endNs: max(end, start), text: markup))
    }
    return cues
  }

  // MARK: SAMI

  /// One document per language class (`.ENUSCC {Name: …; lang: en-US}`).
  static func sami(_ text: String) -> [SubtitleDocument] {
    let lower = text.lowercased()
    // Classes from the STYLE block.
    var classes: [String: (name: String?, lang: String?)] = [:]
    var classOrder: [String] = []
    if let styleStart = lower.range(of: "<style"), let styleEnd = lower.range(of: "</style>", range: styleStart.upperBound..<lower.endIndex) {
      let css = String(text[styleStart.upperBound..<styleEnd.lowerBound])
      var rest = Substring(css)
      while let dot = rest.firstIndex(of: "."), let open = rest[dot...].firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
        let name = rest[rest.index(after: dot)..<open].trimmingCharacters(in: .whitespaces).lowercased()
        let body = String(rest[rest.index(after: open)..<close])
        rest = rest[rest.index(after: close)...]
        guard !name.isEmpty, !name.contains(" ") else { continue }
        let title = SubtitleMarkup.cssValue(body, "name")?.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        let lang = SubtitleMarkup.cssValue(body, "lang")?.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        classes[name] = (title, lang)
        classOrder.append(name)
      }
    }
    // SYNC blocks: each P (by class) shows until the next SYNC that has the same class.
    var entries: [String: [(ns: Int64, text: String)]] = [:]
    var order: [String] = []
    var search = lower.startIndex
    var syncs: [(ns: Int64, body: Range<String.Index>)] = []
    while let open = lower.range(of: "<sync", range: search..<lower.endIndex) {
      guard let tagEnd = lower[open.upperBound...].firstIndex(of: ">") else { break }
      let tag = String(text[open.upperBound..<tagEnd])
      let next = lower.range(of: "<sync", range: lower.index(after: tagEnd)..<lower.endIndex)?.lowerBound
        ?? lower.range(of: "</body", range: lower.index(after: tagEnd)..<lower.endIndex)?.lowerBound ?? lower.endIndex
      search = next
      guard let startValue = SubtitleMarkup.attribute(tag, "start"),
            let ms = Int64(startValue.prefix { $0.isNumber || $0 == "-" }) else { continue }
      syncs.append((ms * 1_000_000, lower.index(after: tagEnd)..<next))
    }
    for sync in syncs {
      let body = String(text[sync.body])
      let lowerBody = body.lowercased()
      // Paragraphs: <P Class=X> up to the next <P or the end.
      var paragraphs: [(cls: String, text: String)] = []
      var at = lowerBody.startIndex
      var found = false
      while let p = lowerBody.range(of: "<p", range: at..<lowerBody.endIndex) {
        let afterP = p.upperBound
        guard afterP < lowerBody.endIndex, lowerBody[afterP] == ">" || lowerBody[afterP] == " " || lowerBody[afterP] == "\t" || lowerBody[afterP] == "\n",
              let tagEnd = lowerBody[afterP...].firstIndex(of: ">") else {
          at = afterP
          continue
        }
        found = true
        let tag = String(body[afterP..<tagEnd])
        let contentStart = lowerBody.index(after: tagEnd)
        var contentEnd = lowerBody.endIndex
        var probe = contentStart
        while let q = lowerBody.range(of: "<p", range: probe..<lowerBody.endIndex) {
          if q.upperBound < lowerBody.endIndex, " >\t\n".contains(lowerBody[q.upperBound]) {
            contentEnd = q.lowerBound
            break
          }
          probe = q.upperBound
        }
        let cls = (SubtitleMarkup.attribute(tag, "class") ?? "").lowercased()
        paragraphs.append((cls, String(body[contentStart..<contentEnd])))
        at = contentEnd
      }
      if !found { paragraphs.append(("", body)) }
      for p in paragraphs {
        var content = p.text.replacingOccurrences(of: "</p>", with: "", options: .caseInsensitive)
        content = content.replacingOccurrences(of: "\n", with: " ")
        content = content.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        content = content.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        var markup = SubtitleMarkup.toAss(content)
        while markup.hasPrefix(" ") || markup.hasPrefix("\\N") { markup.removeFirst(markup.hasPrefix(" ") ? 1 : 2) }
        markup = markup.replacingOccurrences(of: " \\N", with: "\\N").replacingOccurrences(of: "\\N ", with: "\\N")
        while markup.hasSuffix(" ") || markup.hasSuffix("\\N") { markup.removeLast(markup.hasSuffix(" ") ? 1 : 2) }
        if entries[p.cls] == nil { order.append(p.cls) }
        if let last = entries[p.cls]?.last, last.ns == sync.ns {
          // Several paragraphs of one class at one time show together.
          let joined = [last.text, markup].filter { !$0.isEmpty && $0 != "\\h" }.joined(separator: "\\N")
          entries[p.cls]![entries[p.cls]!.count - 1].text = joined
        } else {
          entries[p.cls, default: []].append((sync.ns, markup))
        }
      }
    }
    var docs: [SubtitleDocument] = []
    for cls in order {
      let list = entries[cls] ?? []
      var cues: [SubtitleCue] = []
      for (k, e) in list.enumerated() {
        let visible = e.text.replacingOccurrences(of: "\\h", with: "").replacingOccurrences(of: "\\N", with: "")
          .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        guard !visible.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        let end = k + 1 < list.count ? list[k + 1].ns : e.ns + 4_000_000_000
        cues.append(SubtitleCue(startNs: e.ns, endNs: max(end, e.ns), text: e.text))
      }
      guard !cues.isEmpty else { continue }
      let info = classes[cls]
      let lang = info?.lang.map { String($0.split(separator: "-").first ?? "").lowercased() }
      docs.append(SubtitleDocument(format: .sami, header: nil, cues: cues, language: lang?.isEmpty == false ? lang : nil,
                                   title: info?.name ?? (cls.isEmpty ? nil : cls.uppercased())))
    }
    _ = classOrder
    return docs
  }

  // MARK: LRC

  static func lrc(_ text: String) -> SubtitleDocument {
    var offsetNs: Int64 = 0
    var title: String?
    var lines: [(ns: Int64, text: String)] = []
    for rawLine in text.split(separator: "\n") {
      var line = Substring(rawLine.trimmingCharacters(in: .whitespaces))
      var times: [Int64] = []
      while line.hasPrefix("["), let close = line.firstIndex(of: "]") {
        let tag = line[line.index(after: line.startIndex)..<close]
        if let t = SubtitleClock.ns(tag), tag.first?.isNumber == true {
          times.append(t)
        } else if let colon = tag.firstIndex(of: ":") {
          let key = tag[..<colon].lowercased(), value = tag[tag.index(after: colon)...].trimmingCharacters(in: .whitespaces)
          if key == "offset", let ms = Int64(value.replacingOccurrences(of: "+", with: "")) { offsetNs = ms * 1_000_000 }
          if key == "ti", !value.isEmpty { title = value }
        }
        line = line[line.index(after: close)...]
      }
      guard !times.isEmpty else { continue }
      // Word times of enhanced LRC (<mm:ss.xx>) are dropped.
      let words = String(line).replacingOccurrences(of: #"<\d+:\d+(\.\d+)?>"#, with: "", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
      // A positive offset shows the lyrics earlier.
      for t in times { lines.append((max(0, t - offsetNs), words)) }
    }
    lines.sort { $0.ns < $1.ns }
    var cues: [SubtitleCue] = []
    for (k, l) in lines.enumerated() where !l.text.isEmpty {
      let end = k + 1 < lines.count ? lines[k + 1].ns : l.ns + 5_000_000_000
      cues.append(SubtitleCue(startNs: l.ns, endNs: max(end, l.ns), text: SubtitleMarkup.toAss(l.text)))
    }
    return SubtitleDocument(format: .lrc, header: nil, cues: cues, title: title)
  }

  // MARK: MPL2

  /// `[start][end]text` in tenths of a second; `|` breaks lines, a leading `/` is italic, `\` bold
  /// and `_` underline for that line.
  static func mpl2(_ text: String) -> [SubtitleCue] {
    var raw: [(start: Int64, end: Int64?, text: Substring)] = []
    for rawLine in text.split(separator: "\n") {
      var line = Substring(rawLine.trimmingCharacters(in: .whitespaces))
      guard line.hasPrefix("["), let a = line.firstIndex(of: "]"), let start = Int64(line[line.index(after: line.startIndex)..<a]) else {
        continue
      }
      line = line[line.index(after: a)...]
      var end: Int64?
      if line.hasPrefix("["), let b = line.firstIndex(of: "]") {
        end = Int64(line[line.index(after: line.startIndex)..<b])
        line = line[line.index(after: b)...]
      }
      raw.append((start * 100_000_000, end.map { $0 * 100_000_000 }, line))
    }
    var cues: [SubtitleCue] = []
    for (k, r) in raw.enumerated() {
      var out: [String] = []
      for part in r.text.split(separator: "|", omittingEmptySubsequences: false) {
        var s = part.drop { $0 == " " }
        var tags = ""
        while let c = s.first, c == "/" || c == "\\" || c == "_" {
          tags += c == "/" ? "\\i1" : (c == "\\" ? "\\b1" : "\\u1")
          s = s.dropFirst()
        }
        let body = s.trimmingCharacters(in: .whitespaces)
        out.append(tags.isEmpty ? body : "{\(tags)}\(body){\\r}")
      }
      var joined = out.joined(separator: "\\N")
      while joined.hasSuffix("{\\r}") { joined.removeLast(4) }
      guard !joined.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression).isEmpty else { continue }
      let end = r.end ?? (k + 1 < raw.count ? raw[k + 1].start : r.start + 4_000_000_000)
      cues.append(SubtitleCue(startNs: r.start, endNs: max(end, r.start), text: joined))
    }
    return cues
  }

  // MARK: TMPlayer

  /// `hh:mm:ss:text`, `hh:mm:ss=text` (and `hh:mm:ss,n=` for line n); each shows until the next.
  static func tmplayer(_ text: String) -> [SubtitleCue] {
    var marks: [(ns: Int64, text: String)] = []
    let pattern = try? NSRegularExpression(pattern: #"^(\d{1,2}:\d{2}:\d{2}(?:[.]\d{1,3})?)(?:,(\d))?[:= ](.*)$"#)
    for rawLine in text.split(separator: "\n") {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      let ns = line as NSString
      guard let m = pattern?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
            let t = SubtitleClock.ns(ns.substring(with: m.range(at: 1))) else { continue }
      let body = ns.substring(with: m.range(at: 3)).replacingOccurrences(of: "|", with: "\n")
      if m.range(at: 2).location != NSNotFound, let last = marks.last, last.ns == t {
        // Multi-line form: further lines of the same time join it.
        marks[marks.count - 1].text += "\n" + body
      } else {
        marks.append((t, body))
      }
    }
    var cues: [SubtitleCue] = []
    for (k, m) in marks.enumerated() {
      let markup = SubtitleMarkup.toAss(m.text.trimmingCharacters(in: .whitespacesAndNewlines))
      guard !markup.isEmpty else { continue }
      let end = k + 1 < marks.count ? marks[k + 1].ns : m.ns + 4_000_000_000
      cues.append(SubtitleCue(startNs: m.ns, endNs: max(end, m.ns), text: markup))
    }
    return cues
  }
}

// MARK: - VobSub (.idx + .sub)

/// A VobSub pair: the index's tracks, each with its subpictures' times and where they start in
/// the `.sub` program stream.
struct VobSubIndex {
  struct Track {
    let language: String?
    /// The sub-stream (0…31): private stream 1 sub-stream 0x20 + index.
    let index: Int
    var entries: [(ns: Int64, position: Int64)]
  }

  /// The `size:` and `palette:` lines, as NativeVobSubDecoder takes its configuration.
  let config: Data
  let tracks: [Track]
  /// `langidx:`: the track the author meant to show.
  let defaultIndex: Int?

  init?(idx text: String) {
    var configLines: [String] = []
    var tracks: [Track] = []
    var defaultIndex: Int?
    var delayNs: Int64 = 0
    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      guard !line.hasPrefix("#"), let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      switch key {
      case "size", "palette": configLines.append(line)
      case "langidx": defaultIndex = Int(value)
      case "id":
        // "id: en, index: 0"
        let parts = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let lang: String? = parts.first
        var index = tracks.count
        if parts.count > 1, let i = parts[1].split(separator: ":").last.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) { index = i }
        tracks.append(Track(language: lang?.isEmpty == false && lang != "--" ? lang : nil, index: index, entries: []))
        delayNs = 0
      case "delay":
        // "delay: [-]hh:mm:ss:ms", cumulative for the entries after it.
        var v = Substring(value)
        let negative = v.hasPrefix("-")
        if negative { v = v.dropFirst() }
        if let d = Self.time(v) { delayNs += negative ? -d : d }
      case "timestamp":
        // "timestamp: 00:02:12:499, filepos: 000000000"
        let parts = value.split(separator: ",")
        guard parts.count == 2, let t = Self.time(parts[0].trimmingCharacters(in: .whitespaces)[...]),
              let pos = parts[1].split(separator: ":").last.flatMap({ Int64($0.trimmingCharacters(in: .whitespaces), radix: 16) }),
              !tracks.isEmpty else { continue }
        tracks[tracks.count - 1].entries.append((max(0, t + delayNs), pos))
      default:
        break
      }
    }
    guard !tracks.isEmpty else { return nil }
    config = Data(configLines.joined(separator: "\n").utf8)
    self.tracks = tracks.filter { !$0.entries.isEmpty }
    self.defaultIndex = defaultIndex
    guard !self.tracks.isEmpty else { return nil }
  }

  /// `hh:mm:ss:mmm`.
  private static func time(_ s: Substring) -> Int64? {
    let p = s.split(separator: ":")
    guard p.count == 4, let h = Int64(p[0]), let m = Int64(p[1]), let sec = Int64(p[2]), let ms = Int64(p[3]) else { return nil }
    return ((h * 60 + m) * 60 + sec) * 1_000_000_000 + ms * 1_000_000
  }

  /// The subpicture unit of sub-stream [index] that starts in the pack at [position] of [sub] (the
  /// `.sub` file's program stream), gathered from its private stream 1 packets.
  static func unit(_ sub: Data, at position: Int64, index: Int) -> Data? {
    guard position >= 0, position < Int64(sub.count) else { return nil }
    return sub.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Data? in
      var i = Int(position)
      var out = Data()
      var wanted = -1
      var packets = 0
      while i + 6 <= b.count, packets < 512 {
        guard b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 else {
          // Lost: find the next start code.
          i += 1
          continue
        }
        let code = b[i + 3]
        packets += 1
        if code == 0xBA {
          // Pack header: MPEG-2 (stuffing length in byte 13) or MPEG-1.
          if i + 14 <= b.count, b[i + 4] & 0xC0 == 0x40 { i += 14 + Int(b[i + 13] & 7) } else { i += 12 }
          continue
        }
        if code == 0xB9 { break }
        let length = Int(b[i + 4]) << 8 | Int(b[i + 5])
        let end = i + 6 + length
        guard end <= b.count else { break }
        if code == 0xBD {
          var at = i + 6
          if at < end, b[at] & 0xC0 == 0x80 {
            guard at + 3 <= end else { break }
            at += 3 + Int(b[at + 2])
          } else {
            // MPEG-1 PES header: stuffing, buffer size, time stamps.
            while at < end, b[at] == 0xFF { at += 1 }
            if at < end, b[at] & 0xC0 == 0x40 { at += 2 }
            if at < end, b[at] & 0xF0 == 0x20 { at += 5 } else if at < end, b[at] & 0xF0 == 0x30 { at += 10 } else { at += 1 }
          }
          if at < end, Int(b[at]) == 0x20 + index {
            out.append(contentsOf: UnsafeRawBufferPointer(rebasing: b[(at + 1)..<end]))
            if wanted < 0, out.count >= 2 { wanted = Int(out[out.startIndex]) << 8 | Int(out[out.startIndex + 1]) }
            if wanted > 0, out.count >= wanted { return out.prefix(wanted) }
          }
        }
        i = end
      }
      return wanted > 0 && out.count >= 4 ? out : nil
    }
  }
}

// MARK: - Finding sidecar files

/// A subtitle file found next to a video.
struct SubtitleSidecar {
  let url: URL
  /// ISO 639 language from the file name (`movie.en.srt`, `Subs/2_English.srt`).
  let language: String?
  let forced: Bool
  /// Subtitles for the deaf and hard of hearing (`.sdh`, `.cc`, `.hi`).
  let sdh: Bool
  /// What the name adds to the video's (shown when nothing better names the track).
  let label: String?
  /// VobSub: the `.sub` beside the `.idx`.
  let pictures: URL?
}

enum SubtitleSidecars {
  /// Subtitle files for a local [media] file: beside it, then in `Subs/` / `Subtitles/` folders.
  static func find(for media: URL) -> [SubtitleSidecar] {
    guard media.isFileURL else { return [] }
    let fm = FileManager.default
    let dir = media.deletingLastPathComponent()
    let stem = media.deletingPathExtension().lastPathComponent
    let lowerStem = stem.lowercased()
    guard !stem.isEmpty else { return [] }
    var found: [URL] = []
    func list(_ folder: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    let mediaName = media.lastPathComponent
    for name in list(dir) where name != mediaName {
      let url = dir.appendingPathComponent(name)
      let ext = url.pathExtension.lowercased()
      guard SubtitleFiles.extensions.contains(ext) else { continue }
      let base = url.deletingPathExtension().lastPathComponent.lowercased()
      // Strict for the generic extensions, libmpv's fuzzy match for the subtitle-only ones.
      let strict = ["xml", "txt", "sub", "idx"].contains(ext)
      if base == lowerStem || base.hasPrefix(lowerStem + ".") || base.hasPrefix(lowerStem + "_") || base.hasPrefix(lowerStem + "-")
        || base.hasPrefix(lowerStem + " ") || (!strict && base.contains(lowerStem)) {
        found.append(url)
      }
    }
    // Subs/ and Subtitles/ folders: Subs/<video name>/ first, else the files naming the video, else all.
    for folderName in list(dir) where ["subs", "subtitles", "sub", "subtitle"].contains(folderName.lowercased()) {
      let folder = dir.appendingPathComponent(folderName)
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { continue }
      let names = list(folder)
      if let own = names.first(where: { $0.lowercased() == lowerStem }) {
        let ownFolder = folder.appendingPathComponent(own)
        found += list(ownFolder).map { ownFolder.appendingPathComponent($0) }.filter { isSubtitle($0) }
        continue
      }
      let files = names.map { folder.appendingPathComponent($0) }.filter { isSubtitle($0) }
      let named = files.filter { $0.deletingPathExtension().lastPathComponent.lowercased().contains(lowerStem) }
      found += named.isEmpty ? files : named
    }
    // A .sub with its .idx is the picture half of a VobSub pair; the .idx stands for both.
    var out: [SubtitleSidecar] = []
    var seen = Set<String>()
    for url in found where seen.insert(url.path).inserted {
      let ext = url.pathExtension.lowercased()
      let partner = url.deletingPathExtension()
      if ext == "sub", fm.fileExists(atPath: partner.appendingPathExtension("idx").path)
        || fm.fileExists(atPath: partner.appendingPathExtension("IDX").path) { continue }
      var pictures: URL?
      if ext == "idx" {
        pictures = [partner.appendingPathExtension("sub"), partner.appendingPathExtension("SUB")].first { fm.fileExists(atPath: $0.path) }
        guard pictures != nil else { continue }
      }
      let info = describe(url, stem: stem)
      out.append(SubtitleSidecar(url: url, language: info.language, forced: info.forced, sdh: info.sdh, label: info.label,
                                 pictures: pictures))
    }
    return out
  }

  private static func isSubtitle(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    return SubtitleFiles.extensions.contains(ext) && ext != "xml"
  }

  /// Language and flags from what the file name adds to the video's.
  static func describe(_ url: URL, stem: String) -> (language: String?, forced: Bool, sdh: Bool, label: String?) {
    var base = url.deletingPathExtension().lastPathComponent
    if base.lowercased().hasPrefix(stem.lowercased()) { base = String(base.dropFirst(stem.count)) }
    let label = base.trimmingCharacters(in: CharacterSet(charactersIn: ". _-"))
    var language: String?
    var forced = false, sdh = false
    for raw in label.split(whereSeparator: { $0 == "." || $0 == "_" || $0 == " " || $0 == "[" || $0 == "]" || $0 == "(" || $0 == ")" }) {
      let token = raw.lowercased()
      switch token {
      case "forced", "foreign": forced = true
      case "sdh", "cc", "hi", "hoh": sdh = true
      default:
        if language == nil, let code = languageCode(token) { language = code }
      }
    }
    return (language, forced, sdh, label.isEmpty ? nil : label)
  }

  /// An ISO 639 code (two or three letters, with an optional region: `pt-br`) or an English
  /// language name, as the two-letter code where there is one.
  static func languageCode(_ token: String) -> String? {
    let t = token.lowercased()
    let primary = String(t.split(separator: "-").first ?? "")
    if let code = threeLetter[primary] { return t.contains("-") ? t : code }
    if primary.count == 2, twoLetter.contains(primary) { return t }
    if let code = names[t] { return code }
    return nil
  }

  private static let twoLetter: Set<String> = [
    "en", "fr", "de", "es", "it", "pt", "ru", "ja", "zh", "ko", "ar", "he", "el", "tr", "pl", "cs", "hu", "ro", "nl", "sv",
    "no", "nb", "nn", "da", "fi", "th", "vi", "id", "ms", "hi", "uk", "bg", "hr", "sr", "sl", "sk", "fa", "ca", "et", "lv",
    "lt", "is", "bn", "ta", "te", "ur", "tl", "eu", "gl", "mk", "sq", "bs", "ka", "hy", "az", "kk", "uz", "mn", "ml", "mr",
    "kn", "gu", "pa", "si", "my", "km", "lo", "am", "sw", "af", "cy", "ga",
  ]

  private static let threeLetter: [String: String] = [
    "eng": "en", "fre": "fr", "fra": "fr", "ger": "de", "deu": "de", "spa": "es", "ita": "it", "por": "pt", "rus": "ru",
    "jpn": "ja", "chi": "zh", "zho": "zh", "chs": "zh-hans", "cht": "zh-hant", "kor": "ko", "ara": "ar", "heb": "he", "gre": "el",
    "ell": "el", "tur": "tr", "pol": "pl", "cze": "cs", "ces": "cs", "hun": "hu", "rum": "ro", "ron": "ro", "dut": "nl",
    "nld": "nl", "swe": "sv", "nor": "no", "nob": "nb", "dan": "da", "fin": "fi", "tha": "th", "vie": "vi", "ind": "id",
    "may": "ms", "msa": "ms", "hin": "hi", "ukr": "uk", "bul": "bg", "hrv": "hr", "srp": "sr", "slv": "sl", "slo": "sk",
    "slk": "sk", "per": "fa", "fas": "fa", "cat": "ca", "est": "et", "lav": "lv", "lit": "lt", "ice": "is", "isl": "is",
    "ben": "bn", "tam": "ta", "tel": "te", "urd": "ur", "fil": "tl", "tgl": "tl", "baq": "eu", "eus": "eu", "glg": "gl",
    "mac": "mk", "mkd": "mk", "alb": "sq", "sqi": "sq", "bos": "bs", "geo": "ka", "kat": "ka", "arm": "hy", "hye": "hy",
  ]

  private static let names: [String: String] = [
    "english": "en", "french": "fr", "francais": "fr", "german": "de", "deutsch": "de", "spanish": "es", "espanol": "es",
    "castilian": "es", "italian": "it", "italiano": "it", "portuguese": "pt", "brazilian": "pt-br", "russian": "ru",
    "japanese": "ja", "chinese": "zh", "korean": "ko", "arabic": "ar", "hebrew": "he", "greek": "el", "turkish": "tr",
    "polish": "pl", "czech": "cs", "hungarian": "hu", "romanian": "ro", "dutch": "nl", "swedish": "sv", "norwegian": "no",
    "danish": "da", "finnish": "fi", "thai": "th", "vietnamese": "vi", "indonesian": "id", "malay": "ms", "hindi": "hi",
    "ukrainian": "uk", "bulgarian": "bg", "croatian": "hr", "serbian": "sr", "slovenian": "sl", "slovak": "sk",
    "persian": "fa", "farsi": "fa", "catalan": "ca", "estonian": "et", "latvian": "lv", "lithuanian": "lt",
    "icelandic": "is", "bengali": "bn", "tamil": "ta", "telugu": "te", "urdu": "ur", "filipino": "tl", "basque": "eu",
    "galician": "gl",
  ]
}
