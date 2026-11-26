// OWNER: NAT-03
//
// TTML subtitles (W3C TTML1/TTML2, the IMSC text profile, DFXP): sidecar `.ttml` / `.dfxp` / `.xml`
// files and MP4 `stpp` samples (docs/v1.2/player/NATIVE_ENGINE.md, step 2).
//
// - Timing: `begin`, `end` and `dur` on body, div, p and span, each relative to its parent's begin
//   (parallel time containers); clock times (`hh:mm:ss.fff`, `hh:mm:ss:ff` frames at the document's
//   frame rate) and offsets (`h`, `m`, `s`, `ms`, `f` frames, `t` ticks at `ttp:tickRate`). A
//   paragraph whose spans carry their own times is cut at every change, so each piece shows what
//   is active then.
// - Styling: `tts:fontStyle`, `tts:fontWeight`, `tts:textDecoration` and `tts:color`, inline or
//   through `style` references (chained styles, region styles), inherited down the tree, as ASS
//   tags; `<br/>` breaks lines; white space collapses as in XML's default handling.
// - Layout: the region's `tts:origin`/`tts:extent` and `tts:displayAlign` put a paragraph at the
//   top, middle or bottom; `tts:textAlign` left, centre or right.
//
// Foundation only (XMLParser), so the Mac harness compiles it.

import Foundation

enum SubtitleTtml {
  /// A TTML document as cues (times on the document's own timeline), or nil when it isn't TTML.
  static func document(_ xml: String) -> SubtitleDocument? {
    guard let root = Tree.parse(xml), root.local == "tt" else { return nil }
    var doc = Reader(root: root)
    let cues = doc.read()
    let lang = root.attribute("lang").map { String($0.split(separator: "-").first ?? "").lowercased() }
    return SubtitleDocument(format: .ttml, header: nil, cues: cues, language: lang?.isEmpty == false ? lang : nil, title: nil)
  }

  /// A sidecar TTML file: paragraphs without an end show for five seconds.
  static func sidecar(_ xml: String) -> SubtitleDocument? {
    guard var doc = document(xml) else { return nil }
    doc.cues = doc.cues.map { c in
      var c = c
      if c.endNs >= Int64.max / 4 { c.endNs = c.startNs + 5_000_000_000 }
      return c
    }
    return doc
  }

  /// The paragraphs of one MP4 `stpp` sample spanning [sampleStartNs, sampleEndNs): times inside
  /// the sample's span are on the track's timeline; others count from the sample's start
  /// (documents written per sample).
  static func sample(_ xml: String, sampleStartNs: Int64, sampleEndNs: Int64) -> [(Int64, Int64, String)] {
    guard let doc = document(xml) else { return [] }
    var out: [(Int64, Int64, String)] = []
    for cue in doc.cues {
      var start = cue.startNs, end = cue.endNs
      if end >= Int64.max / 4 { end = sampleEndNs }
      if start < sampleStartNs - 1_000_000 || start > sampleEndNs {
        let length = max(end - start, 0)
        start = sampleStartNs + max(start, 0)
        end = start + length
        if start > sampleEndNs { (start, end) = (sampleStartNs, sampleEndNs) }
      }
      out.append((start, max(end, start), cue.text))
    }
    return out
  }

  // MARK: - Element tree

  final class Tree {
    let name: String
    var attributes: [String: String]
    var children: [Node] = []

    enum Node {
      case element(Tree)
      case text(String)
    }

    init(name: String, attributes: [String: String]) {
      self.name = name
      self.attributes = attributes
    }

    /// The name without its namespace prefix.
    var local: String { name.split(separator: ":").last.map(String.init) ?? name }

    /// An attribute by its local name (`tts:color` by "color"; namespace prefixes vary).
    func attribute(_ local: String) -> String? {
      if let v = attributes[local] { return v }
      for (k, v) in attributes where k.hasSuffix(":" + local) { return v }
      return nil
    }

    var elements: [Tree] { children.compactMap { if case .element(let e) = $0 { return e } else { return nil } } }

    static func parse(_ xml: String) -> Tree? {
      guard let data = xml.data(using: .utf8) else { return nil }
      let builder = Builder()
      let parser = XMLParser(data: data)
      parser.delegate = builder
      parser.shouldProcessNamespaces = false
      _ = parser.parse()
      return builder.root
    }
  }

  private final class Builder: NSObject, XMLParserDelegate {
    var root: Tree?
    var stack: [Tree] = []
    var nodes = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
      nodes += 1
      // A runaway document (or a hostile one) stops growing.
      guard nodes < 200_000, stack.count < 64 else {
        parser.abortParsing()
        return
      }
      let e = Tree(name: elementName, attributes: attributeDict)
      if let parent = stack.last { parent.children.append(.element(e)) } else if root == nil { root = e }
      stack.append(e)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
      _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      guard let parent = stack.last else { return }
      if case .text(let previous)? = parent.children.last {
        parent.children[parent.children.count - 1] = .text(previous + string)
      } else {
        parent.children.append(.text(string))
      }
    }
  }

  // MARK: - Reading

  private struct Style {
    var italic: Bool?
    var bold: Bool?
    var underline: Bool?
    var colour: UInt32?
    var textAlign: String?
    var displayAlign: String?
    var origin: (Double, Double)?
    var extent: (Double, Double)?

    mutating func merge(_ o: Style) {
      italic = o.italic ?? italic
      bold = o.bold ?? bold
      underline = o.underline ?? underline
      colour = o.colour ?? colour
      textAlign = o.textAlign ?? textAlign
      displayAlign = o.displayAlign ?? displayAlign
      origin = o.origin ?? origin
      extent = o.extent ?? extent
    }
  }

  /// A run of text with its time span and style, or a line break.
  private struct Run {
    let text: String?
    let begin: Int64
    let end: Int64
    let style: Style
  }

  private struct Reader {
    let root: Tree
    var tickRate: Double = 0
    var frameRate: Double = 30
    var subFrameRate: Double = 1
    var styles: [String: (style: Style, refs: [String])] = [:]
    var regions: [String: Style] = [:]
    static let forever = Int64.max / 2

    init(root: Tree) {
      self.root = root
      if let v = root.attribute("frameRate").flatMap(Double.init), v > 0 { frameRate = v }
      if let m = root.attribute("frameRateMultiplier") {
        let p = m.split(separator: " ").compactMap { Double($0) }
        if p.count == 2, p[1] > 0 { frameRate = frameRate * p[0] / p[1] }
      }
      if let v = root.attribute("subFrameRate").flatMap(Double.init), v > 0 { subFrameRate = v }
      tickRate = root.attribute("tickRate").flatMap(Double.init) ?? (root.attribute("frameRate") != nil ? frameRate * subFrameRate : 1)
    }

    mutating func read() -> [SubtitleCue] {
      if let head = root.elements.first(where: { $0.local == "head" }) {
        for section in head.elements {
          for e in section.elements {
            guard let id = e.attribute("id") else { continue }
            if e.local == "style" { styles[id] = (Self.own(e), refs(e)) }
            if e.local == "region" {
              var s = Style()
              // A region's nested style elements and references style what it holds.
              for r in refs(e) { s.merge(resolve(r, depth: 0)) }
              for inner in e.elements where inner.local == "style" { s.merge(Self.own(inner)) }
              s.merge(Self.own(e))
              regions[id] = s
            }
          }
        }
      }
      guard let body = root.elements.first(where: { $0.local == "body" }) else { return [] }
      var cues: [SubtitleCue] = []
      walk(body, parentBegin: 0, parentEnd: Self.forever, style: Style(), region: nil, into: &cues)
      return cues.sorted { $0.startNs < $1.startNs }
    }

    private func refs(_ e: Tree) -> [String] {
      (e.attribute("style") ?? "").split(separator: " ").map(String.init)
    }

    private func resolve(_ id: String, depth: Int) -> Style {
      guard depth < 8, let entry = styles[id] else { return Style() }
      var s = Style()
      for r in entry.refs { s.merge(resolve(r, depth: depth + 1)) }
      s.merge(entry.style)
      return s
    }

    /// An element's own tts: attributes.
    static func own(_ e: Tree) -> Style {
      var s = Style()
      if let v = e.attribute("fontStyle") { s.italic = v == "italic" || v == "oblique" }
      if let v = e.attribute("fontWeight") { s.bold = v == "bold" }
      if let v = e.attribute("textDecoration") {
        if v.contains("noUnderline") { s.underline = false } else if v.contains("underline") { s.underline = true }
      }
      if let v = e.attribute("color") { s.colour = SubtitleColour.rgb(v) }
      if let v = e.attribute("textAlign") { s.textAlign = v }
      if let v = e.attribute("displayAlign") { s.displayAlign = v }
      if let v = e.attribute("origin") { s.origin = pair(v) }
      if let v = e.attribute("extent") { s.extent = pair(v) }
      return s
    }

    /// "10% 80%" as percentages (pixel values of a 1920×1080 root are scaled to it).
    static func pair(_ v: String) -> (Double, Double)? {
      let p = v.split(separator: " ")
      guard p.count == 2 else { return nil }
      func one(_ s: Substring, _ full: Double) -> Double? {
        if s.hasSuffix("%") { return Double(s.dropLast()) }
        if s.hasSuffix("px"), let px = Double(s.dropLast(2)) { return px / full * 100 }
        return nil
      }
      guard let a = one(p[0], 1920), let b = one(p[1], 1080) else { return nil }
      return (a, b)
    }

    /// A time expression in ns.
    func time(_ raw: String?) -> Int64? {
      guard let s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
      let parts = s.split(separator: ":")
      if parts.count >= 3 {
        guard let h = Double(parts[0]), let m = Double(parts[1]) else { return nil }
        var seconds = h * 3600 + m * 60
        if parts.count == 4 {
          // hh:mm:ss:frames(.subframes)
          guard let sec = Double(parts[2]) else { return nil }
          let fp = parts[3].split(separator: ".")
          let frames = Double(fp[0]) ?? 0, sub = fp.count > 1 ? (Double(fp[1]) ?? 0) : 0
          seconds += sec + (frames + sub / subFrameRate) / frameRate
        } else {
          guard let sec = Double(parts[2]) else { return nil }
          seconds += sec
        }
        return Int64(seconds * 1e9)
      }
      let units: [(String, Double)] = [("ms", 0.001), ("h", 3600), ("m", 60), ("s", 1), ("f", 1 / frameRate),
                                       ("t", tickRate > 0 ? 1 / tickRate : 1)]
      for (suffix, scale) in units where s.hasSuffix(suffix) {
        guard let v = Double(s.dropLast(suffix.count)) else { continue }
        return Int64(v * scale * 1e9)
      }
      return Double(s).map { Int64($0 * 1e9) }
    }

    /// Walks timed content, emitting a cue per paragraph (cut where its spans change).
    private func walk(_ e: Tree, parentBegin: Int64, parentEnd: Int64, style inherited: Style, region inheritedRegion: String?,
                      into cues: inout [SubtitleCue]) {
      var style = inherited
      let region = e.attribute("region") ?? inheritedRegion
      if e.attribute("region") != nil, let r = region.flatMap({ regions[$0] }) { style.merge(r) }
      for r in refs(e) { style.merge(resolve(r, depth: 0)) }
      style.merge(Self.own(e))
      let (begin, end) = span(e, parentBegin: parentBegin, parentEnd: parentEnd)
      guard end > begin || end == Self.forever else { return }
      if e.local == "p" {
        var runs: [Run] = []
        collect(e.children, begin: begin, end: end, style: style, into: &runs, top: true)
        emit(runs, begin: begin, end: end, style: style, into: &cues)
        return
      }
      for child in e.elements where ["div", "p", "body"].contains(child.local) {
        walk(child, parentBegin: begin, parentEnd: end, style: style, region: region, into: &cues)
      }
    }

    private func span(_ e: Tree, parentBegin: Int64, parentEnd: Int64) -> (Int64, Int64) {
      let begin = parentBegin + (time(e.attribute("begin")) ?? 0)
      var end = parentEnd
      if let t = time(e.attribute("end")) { end = min(parentEnd, parentBegin + t) }
      if let d = time(e.attribute("dur")) { end = min(end, begin + d) }
      return (begin, end)
    }

    private func collect(_ nodes: [Tree.Node], begin: Int64, end: Int64, style: Style, into runs: inout [Run], top: Bool) {
      for node in nodes {
        switch node {
        case .text(let raw):
          // Default white space handling: runs of spaces and line ends become one space.
          let text = raw.replacingOccurrences(of: #"[ \t\r\n]+"#, with: " ", options: .regularExpression)
          if !text.isEmpty { runs.append(Run(text: text, begin: begin, end: end, style: style)) }
        case .element(let child):
          if child.local == "br" {
            runs.append(Run(text: nil, begin: begin, end: end, style: style))
            continue
          }
          guard child.local == "span" || child.local == "p" else { continue }
          var s = style
          for r in refs(child) { s.merge(resolve(r, depth: 0)) }
          s.merge(Self.own(child))
          let (b, e) = span(child, parentBegin: begin, parentEnd: end)
          guard e > b else { continue }
          collect(child.children, begin: b, end: e, style: s, into: &runs, top: false)
        }
      }
    }

    private func emit(_ runs: [Run], begin: Int64, end: Int64, style: Style, into cues: inout [SubtitleCue]) {
      guard !runs.isEmpty else { return }
      // The moments the paragraph's visible content changes.
      var points = Set<Int64>([begin])
      for r in runs where r.begin > begin && r.begin < end { points.insert(r.begin) }
      for r in runs where r.end > begin && r.end < end { points.insert(r.end) }
      let sorted = points.sorted()
      for (k, start) in sorted.enumerated() {
        let stop = k + 1 < sorted.count ? sorted[k + 1] : end
        let active = runs.filter { $0.begin <= start && $0.end > start }
        let text = markup(active, paragraph: style)
        guard !text.isEmpty else { continue }
        if let last = cues.last, last.endNs == start, last.text == text {
          cues[cues.count - 1].endNs = stop
        } else {
          cues.append(SubtitleCue(startNs: start, endNs: stop, text: text))
        }
      }
    }

    /// Runs as ASS markup, with the paragraph's place on screen.
    private func markup(_ runs: [Run], paragraph: Style) -> String {
      var lines: [String] = [""]
      for r in runs {
        guard let text = r.text else {
          lines.append("")
          continue
        }
        var tags = ""
        if r.style.italic == true { tags += "\\i1" }
        if r.style.bold == true { tags += "\\b1" }
        if r.style.underline == true { tags += "\\u1" }
        if let c = r.style.colour, c != 0xFFFFFF { tags += "\\c\(SubtitleColour.ass(c))" }
        let escaped = text.replacingOccurrences(of: "{", with: "(").replacingOccurrences(of: "}", with: ")")
        lines[lines.count - 1] += (tags.isEmpty ? "" : "{\(tags)}") + escaped + (tags.isEmpty ? "" : "{\\r}")
      }
      let cleaned = lines.map { line -> String in
        var l = line
        while l.hasPrefix(" ") { l.removeFirst() }
        while l.hasSuffix(" ") { l.removeLast() }
        while l.hasSuffix("{\\r}") { l.removeLast(4) }
        return l
      }
      var body = cleaned.joined(separator: "\\N")
      while body.hasPrefix("\\N") { body.removeFirst(2) }
      while body.hasSuffix("\\N") { body.removeLast(2) }
      let visible = body.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: "\\N", with: "")
      guard !visible.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
      return placement(paragraph) + body
    }

    /// `{\anN}` from the region and alignment (nothing for the default bottom centre).
    private func placement(_ s: Style) -> String {
      var column = 2
      switch s.textAlign {
      case "left", "start": column = 1
      case "right", "end": column = 3
      default: break
      }
      var row = 0
      if let origin = s.origin {
        let height = s.extent?.1 ?? 0
        let y: Double
        switch s.displayAlign {
        case "after": y = origin.1 + height
        case "center": y = origin.1 + height / 2
        default: y = origin.1
        }
        if y < 33 { row = 6 } else if y < 66, s.displayAlign == "center" || height < 50 { row = 3 }
      } else if s.displayAlign == "before" {
        row = 6
      }
      let an = column + row
      return an == 2 ? "" : "{\\an\(an)}"
    }
  }
}
