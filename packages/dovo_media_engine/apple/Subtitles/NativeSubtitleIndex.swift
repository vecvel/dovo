// OWNER: NAT-03
//
// Every event of a file's text subtitle tracks (SRT, SSA/ASS), read once in the background
// (docs/v1.2/player/NATIVE_ENGINE.md, steps 2b and 4). A seek, or an AirPlay segment made on its
// own, would otherwise only see the events read from its keyframe on and miss a long sign that
// started a minute earlier. With the index the phone's renderer and the TV's burn-in and WebVTT
// renditions find every event active at any moment, whenever it started.
//
// - A local file is read once from start to end with a second reader; Matroska and MP4 readers
//   then skip every other track's payload, so the pass costs little more than the block headers.
// - A link reads only the Matroska clusters its Cues name for the subtitle tracks; a link without
//   such Cues has no index and keeps reading events as playback meets them.
// - Packets are kept as the container gives them (ASS events are small), sorted by start.
//
// Thread-safe. Nothing is logged (rule 30).

import Foundation

/// A reader that can skip the payload of tracks nobody asked for.
protocol MediaTrackFiltering: AnyObject {
  /// Only these tracks' packets are read (nil: all).
  var trackFilter: Set<Int>? { get set }
}

public final class NativeSubtitleIndex {
  enum State { case building, complete, unavailable }

  /// The tracks indexed (their numbers).
  let tracks: Set<Int>
  private let lock = NSCondition()
  private var state = State.building
  private var packets: [Int: [MediaPacket]] = [:]
  private var waiters: [() -> Void] = []
  private var cancelled = false

  /// Text subtitle kinds the index covers (teletext pages end at the next page, so a short lead
  /// covers them already).
  static func indexes(_ kind: NativeFormats.SubtitleKind?) -> Bool { kind == .srt || kind == .ass }

  init(tracks: Set<Int>) {
    self.tracks = tracks
  }

  /// Starts indexing [tracks]' text subtitles of [url] in the background (nil: none to index).
  public static func start(url: URL, tracks: [MediaTrack]) -> NativeSubtitleIndex? {
    let wanted = Set(tracks.filter { indexes(NativeFormats.subtitleKind($0)) }.map(\.number))
    guard !wanted.isEmpty else { return nil }
    let index = NativeSubtitleIndex(tracks: wanted)
    DispatchQueue.global(qos: .utility).async {
      index.finish(index.read(url: url))
    }
    return index
  }

  // MARK: - State

  var isComplete: Bool {
    lock.lock()
    defer { lock.unlock() }
    return state == .complete
  }

  var currentState: State {
    lock.lock()
    defer { lock.unlock() }
    return state
  }

  /// Waits until the index is complete or can't be built, [timeout] seconds at the most; true when
  /// complete.
  @discardableResult
  func wait(timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    lock.lock()
    defer { lock.unlock() }
    while state == .building {
      if !lock.wait(until: deadline) { break }
    }
    return state == .complete
  }

  /// Runs [body] once the index has settled (at once when it has).
  func whenSettled(_ body: @escaping () -> Void) {
    lock.lock()
    if state == .building {
      waiters.append(body)
      lock.unlock()
      return
    }
    lock.unlock()
    body()
  }

  /// Stops a build still running (the file closed).
  func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
  }

  private var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  /// Sets the result: [found] per track (nil: no index could be built).
  func finish(_ found: [Int: [MediaPacket]]?) {
    lock.lock()
    if let found {
      packets = found.mapValues { $0.sorted { ($0.ptsNs, $0.data.count) < ($1.ptsNs, $1.data.count) } }
      state = .complete
    } else {
      state = .unavailable
    }
    let run = waiters
    waiters.removeAll()
    lock.broadcast()
    lock.unlock()
    for body in run { body() }
  }

  // MARK: - Queries

  /// Every packet of [track] (nil until complete, or when not indexed).
  func packets(track: Int) -> [MediaPacket]? {
    lock.lock()
    defer { lock.unlock() }
    guard state == .complete, tracks.contains(track) else { return nil }
    return packets[track] ?? []
  }

  /// [track]'s packets shown at some moment of [startNs, endNs) (an event without a length counts
  /// [defaultNs]); nil until complete.
  func packets(track: Int, overlapping startNs: Int64, _ endNs: Int64, defaultNs: Int64) -> [MediaPacket]? {
    guard let all = packets(track: track) else { return nil }
    return all.filter { $0.ptsNs < endNs && $0.ptsNs + ($0.durationNs ?? defaultNs) > startNs }
  }

  // MARK: - Building

  /// Reads the tracks' packets, or nil when that would mean downloading a whole link.
  private func read(url: URL) -> [Int: [MediaPacket]]? {
    guard let reader = MediaReaders.open(url) else { return nil }
    var found: [Int: [MediaPacket]] = [:]
    func take(_ p: MediaPacket) {
      if tracks.contains(p.track) { found[p.track, default: []].append(p) }
    }
    if !url.isFileURL {
      // A link: only the clusters the Cues name for these tracks, when every track has them.
      guard let mkv = reader as? CoreMatroskaReader else { return nil }
      let clusters = tracks.map { mkv.cueClusterOffsets(track: $0) }
      guard clusters.allSatisfy({ !$0.isEmpty }) else { return nil }
      mkv.trackFilter = tracks
      var seen = Set<Int64>()
      for offset in clusters.joined().sorted() where seen.insert(offset).inserted {
        if isCancelled { return nil }
        for p in mkv.packets(inClusterAt: offset) { take(p) }
      }
      return dedupe(found)
    }
    (reader as? MediaTrackFiltering)?.trackFilter = tracks
    reader.seek(toNs: 0, videoTrack: nil)
    var count = 0
    while let p = reader.nextPacket() {
      take(p)
      count += 1
      if count % 4096 == 0, isCancelled { return nil }
    }
    return found
  }

  private func dedupe(_ found: [Int: [MediaPacket]]) -> [Int: [MediaPacket]] {
    found.mapValues { list in
      var seen = Set<String>()
      return list.filter { seen.insert("\($0.ptsNs)|\($0.data.hashValue)").inserted }
    }
  }
}

// MARK: - Which text subtitles the TV can draw itself

/// Decides whether an SSA/ASS track needs to be burnt into the picture on the TV, or can go as a
/// WebVTT rendition the TV draws itself (docs/v1.2/player/NATIVE_ENGINE.md step 4): plain dialogue
/// (bottom placement, default size and angle, bold / italic / underline / strike-out / colour at
/// most) goes as text; anything WebVTT can't carry (positions, alignment off the bottom row,
/// karaoke, transforms, rotation, scaling, fades, vector drawings, clips, font changes, borders,
/// blur, effects such as banners and scrolls, per-event margins) is burnt in, so it looks as on the
/// phone. The styles the events use and every event are looked at once.
enum NativeAssClassifier {
  /// Override tags WebVTT keeps the meaning of (or that change nothing on the TV).
  private static let plainTags: Set<String> = ["b", "i", "u", "s", "c", "1c", "r"]

  /// Whether a Matroska ASS track (its header in [header], its blocks in [blocks]) needs burn-in.
  public static func needsBurnIn(header: String, blocks: [Data]) -> Bool {
    let styles = self.styles(header)
    for block in blocks {
      // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text.
      let f = String(decoding: block, as: UTF8.self).split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
      guard f.count == 9 else { continue }
      if !plainEvent(style: String(f[2]), margins: [f[4], f[5], f[6]].map(String.init), effect: String(f[7]),
                     text: String(f[8]), styles: styles) { return true }
    }
    return false
  }

  /// Whether a whole SSA/ASS file needs burn-in.
  public static func needsBurnIn(file text: String) -> Bool {
    let styles = self.styles(text)
    var format: [String] = []
    var inEvents = false
    for raw in text.split(whereSeparator: \.isNewline) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") {
        inEvents = line.lowercased() == "[events]"
        continue
      }
      guard inEvents, let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].lowercased()
      let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
      if key == "format" {
        format = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        continue
      }
      guard key == "dialogue", !format.isEmpty else { continue }
      let f = value.split(separator: ",", maxSplits: format.count - 1, omittingEmptySubsequences: false).map(String.init)
      guard f.count == format.count else { continue }
      func field(_ name: String) -> String { format.firstIndex(of: name).map { f[$0] } ?? "" }
      if !plainEvent(style: field("style"), margins: [field("marginl"), field("marginr"), field("marginv")],
                     effect: field("effect"), text: field("text"), styles: styles) { return true }
    }
    return false
  }

  /// Plain-ness of each style the header defines, by name (lowercased; "*default" style names too).
  private static func styles(_ header: String) -> [String: Bool] {
    var out: [String: Bool] = [:]
    var format: [String] = []
    var inStyles = false
    for raw in header.split(whereSeparator: \.isNewline) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("[") {
        let section = line.lowercased()
        inStyles = section == "[v4+ styles]" || section == "[v4 styles]"
        continue
      }
      guard inStyles, let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].lowercased()
      let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
      if key == "format" {
        format = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        continue
      }
      guard key == "style", !format.isEmpty else { continue }
      let f = value.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
      guard f.count >= format.count else { continue }
      func number(_ name: String, _ fallback: Double) -> Double {
        format.firstIndex(of: name).flatMap { Double(f[$0]) } ?? fallback
      }
      // Bottom row: numpad 1–3 (SSA's own numbering also uses 1–3 there; 5–7 top, 9–11 middle).
      let bottom = (1...3).contains(Int(number("alignment", 2)))
      let plain = bottom && number("angle", 0) == 0 && number("scalex", 100) == 100 && number("scaley", 100) == 100
        && number("spacing", 0) == 0
      let name = format.firstIndex(of: "name").map { f[$0] } ?? "Default"
      out[name.lowercased()] = plain
    }
    return out
  }

  private static func plainEvent(style: String, margins: [String], effect: String, text: String,
                                 styles: [String: Bool]) -> Bool {
    let name = style.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "*", with: "")
    if styles[name] == false { return false }
    if !effect.trimmingCharacters(in: .whitespaces).isEmpty { return false }
    if margins.contains(where: { (Int($0.trimmingCharacters(in: .whitespaces)) ?? 0) != 0 }) { return false }
    return plainText(text)
  }

  /// Whether every override block of [text] holds only tags WebVTT keeps.
  static func plainText(_ text: String) -> Bool {
    var rest = text[...]
    while let open = rest.firstIndex(of: "{") {
      guard let close = rest[open...].firstIndex(of: "}") else { break }
      let block = rest[rest.index(after: open)..<close]
      rest = rest[rest.index(after: close)...]
      // A block without a backslash is a comment.
      guard block.contains("\\") else { continue }
      for part in block.split(separator: "\\") {
        let tag = part.trimmingCharacters(in: .whitespaces)
        guard !tag.isEmpty else { continue }
        if !plainTags.contains(name(tag)) { return false }
      }
    }
    return true
  }

  /// The name of an override tag: an optional leading digit, then letters ("1c", "fscx", "b").
  private static func name(_ tag: String) -> String {
    var out = ""
    for (i, c) in tag.enumerated() {
      if c.isLetter || (i == 0 && c.isNumber) {
        out.append(c)
      } else {
        break
      }
    }
    // "r" with a style name after it is still a reset.
    if out.hasPrefix("r"), out != "r", !["rnd", "rndx", "rndy", "rndz"].contains(out) { return "r" }
    return out.lowercased()
  }
}
