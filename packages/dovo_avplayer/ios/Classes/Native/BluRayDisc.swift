// An unencrypted Blu-ray disc (a BDMV folder, a disc root, or an image): its titles and which one
// is the main movie (docs/v1.2/player/NATIVE_ENGINE.md, "Blu-ray and DVD discs").
//
// Titles are the playlists. Choosing the main one the way good players do:
// - Playlists under a minute (menus, trailers' stubs, warnings) are left out.
// - A playlist that plays exactly the clips, in and out times of another is a duplicate: the
//   lower number stays, the other is hidden.
// - Normally the longest playlist is the movie; within a second of each other, the one a title's
//   movie object plays, then the one with more chapters, then the lower number wins.
// - Discs that hide the movie among many playlists of almost the same length (playlist
//   obfuscation: dozens to hundreds within a few percent of the longest) get a second look: the
//   real one plays its clips in ascending order, so the playlist whose clip order is most
//   sequential wins, then the one with the most chapters, then a movie object's choice.
// Every other title stays listed ([titles]) so the app can offer "Other titles".
//
// Encryption: a disc whose streams are still AACS-encrypted (or BD+ protected and not cleared)
// is refused with DiscError.encrypted, never played as noise and never worked around. The check
// reads aligned units of the main title's first clip: an encrypted unit has its copy-permission
// bits set and its packets after the first 16 bytes scrambled (no sync bytes). A decrypted backup
// that still carries its AACS folder plays.
//
// What was read from a disc is kept for a minute, so the player, its probe, the subtitle index
// and the AirPlay scan don't each read every playlist again. Nothing is logged (rule 30).

import Foundation

/// One playlist the app may offer.
struct BluRayTitle {
  /// The playlist's five-digit name ("00800").
  let playlist: String
  let durationNs: Int64
  let chapters: Int
  /// The main angle's clips, in play order.
  let clips: [String]
  let angles: Int
  let streams: [BdStream]
}

final class BluRayDisc {
  let location: DiscLocation
  /// Every title worth offering, the main one first, then longest first.
  let titles: [BluRayTitle]
  var mainTitle: BluRayTitle { titles[0] }
  /// Playlists hidden as duplicates of a listed title (name → the listed one).
  let duplicates: [String: String]

  private let playlists: [String: BdPlaylist]
  private let names: Names
  private let lock = NSLock()
  private var clipInfos: [String: BdClipInfo?] = [:]

  /// The spellings this disc uses (Blu-ray: `.mpls` / `.clpi` / `.m2ts`; AVCHD: `.mpl` / `.cpi` / `.mts`).
  private struct Names {
    var playlist = "mpls"
    var clipInfo = "clpi"
    var stream = "m2ts"
  }

  static let minimumNs: Int64 = 60_000_000_000

  // MARK: - Opening

  private static let cacheLock = NSLock()
  private static var cache: [(key: String, disc: BluRayDisc, at: Date)] = []

  /// The disc at [location] (a Blu-ray one), read once a minute at most.
  static func open(_ location: DiscLocation) throws -> BluRayDisc {
    cacheLock.lock()
    let now = Date()
    cache.removeAll { now.timeIntervalSince($0.at) > 60 }
    if let hit = cache.first(where: { $0.key == location.key }) {
      cacheLock.unlock()
      return hit.disc
    }
    cacheLock.unlock()
    let disc = try BluRayDisc(location)
    cacheLock.lock()
    cache.append((location.key, disc, now))
    if cache.count > 2 { cache.removeFirst(cache.count - 2) }
    cacheLock.unlock()
    return disc
  }

  private init(_ location: DiscLocation) throws {
    self.location = location
    let files = location.files
    var names = Names()
    let playlistDir = files.resolve("BDMV/PLAYLIST")
    let listed = playlistDir.flatMap { files.entries($0) } ?? []
    if !listed.contains(where: { $0.name.lowercased().hasSuffix(".mpls") }), listed.contains(where: { $0.name.lowercased().hasSuffix(".mpl") }) {
      names = Names(playlist: "mpl", clipInfo: "cpi", stream: "mts")
    }
    self.names = names
    var playlists: [String: BdPlaylist] = [:]
    for e in listed where !e.isDirectory && e.name.lowercased().hasSuffix("." + names.playlist) && e.size < 4 << 20 {
      let name = String(e.name.prefix(5))
      guard let dir = playlistDir, let data = files.contents(dir + "/" + e.name), let p = BdPlaylist(data) else { continue }
      playlists[name] = p
    }
    self.playlists = playlists

    // The playlists movie objects start (titles and first play): a hint, not a rule.
    var hinted = Set<String>()
    if let indexData = files.contents("BDMV/index.bdmv"), let index = BdIndex(indexData),
       let objectData = files.contents("BDMV/MovieObject.bdmv"), let objects = BdMovieObjects(objectData) {
      for object in [index.firstPlay] + index.titles {
        guard case .hdmv(let id) = object.kind, id < objects.playlists.count else { continue }
        for number in objects.playlists[id] { hinted.insert(String(format: "%05d", number)) }
      }
    }
    let chosen = Self.choose(playlists, hinted: hinted)
    duplicates = chosen.duplicates
    titles = chosen.order.compactMap { name in
      guard let p = playlists[name] else { return nil }
      return BluRayTitle(playlist: name, durationNs: Self.ns45k(p.length45k), chapters: p.chapters.count,
                         clips: p.items.map(\.clip), angles: p.angles, streams: p.streams)
    }
    guard !titles.isEmpty else {
      throw Self.anyEncrypted(files, names: names) ? DiscError.encrypted : DiscError.noTitle
    }
    if let first = playlists[titles[0].playlist]?.items.first, isEncrypted(clip: first.clip) { throw DiscError.encrypted }
  }

  static func ns45k(_ ticks: Int64) -> Int64 { ticks * 200_000 / 9 }

  // MARK: - Title choice

  /// The titles in offering order (main first) and the duplicates hidden.
  static func choose(_ playlists: [String: BdPlaylist], hinted: Set<String>) -> (order: [String], duplicates: [String: String]) {
    let long = playlists.filter { Self.ns45k($0.value.length45k) >= minimumNs }.sorted { $0.key < $1.key }
    var kept: [(String, BdPlaylist)] = []
    var duplicates: [String: String] = [:]
    var seen: [String: String] = [:]
    for (name, p) in long {
      let signature = p.items.map { "\($0.clip):\($0.inTime):\($0.outTime)" }.joined(separator: ",")
      if let first = seen[signature] {
        duplicates[name] = first
        continue
      }
      seen[signature] = name
      kept.append((name, p))
    }
    guard let longest = kept.map({ $0.1.length45k }).max() else { return ([], duplicates) }
    let near = kept.filter { Double($0.1.length45k) >= Double(longest) * 0.9 }
    let main: String
    if near.count >= 8 {
      // Playlist obfuscation: the real movie plays its clips in order.
      main = near.max { a, b in
        let sa = sequential(a.1), sb = sequential(b.1)
        if abs(sa - sb) > 0.001 { return sa < sb }
        if a.1.chapters.count != b.1.chapters.count { return a.1.chapters.count < b.1.chapters.count }
        if hinted.contains(a.0) != hinted.contains(b.0) { return !hinted.contains(a.0) }
        return a.0 > b.0
      }!.0
    } else {
      let second: Int64 = 45_000
      main = kept.max { a, b in
        if abs(a.1.length45k - b.1.length45k) > second { return a.1.length45k < b.1.length45k }
        if hinted.contains(a.0) != hinted.contains(b.0) { return !hinted.contains(a.0) }
        if a.1.chapters.count != b.1.chapters.count { return a.1.chapters.count < b.1.chapters.count }
        return a.0 > b.0
      }!.0
    }
    let rest = kept.filter { $0.0 != main }.sorted { $0.1.length45k > $1.1.length45k || ($0.1.length45k == $1.1.length45k && $0.0 < $1.0) }
    return ([main] + rest.map(\.0), duplicates)
  }

  /// How much of [p]'s clip order ascends (1: every next clip has a higher number).
  static func sequential(_ p: BdPlaylist) -> Double {
    let numbers = p.items.map { Int($0.clip) ?? 0 }
    guard numbers.count > 1 else { return 1 }
    let up = zip(numbers, numbers.dropFirst()).filter { $1 > $0 }.count
    return Double(up) / Double(numbers.count - 1)
  }

  // MARK: - Files

  func playlist(_ name: String) -> BdPlaylist? { playlists[name] }

  /// A clip's stream ("00012" → BDMV/STREAM/00012.m2ts), opened anew.
  func clipSource(_ clip: String) -> MediaByteSource? {
    location.files.open("BDMV/STREAM/\(clip).\(names.stream)")
  }

  func clipInfo(_ clip: String) -> BdClipInfo? {
    lock.lock()
    defer { lock.unlock() }
    if let hit = clipInfos[clip] { return hit }
    let info = location.files.contents("BDMV/CLIPINF/\(clip).\(names.clipInfo)").flatMap(BdClipInfo.init)
    clipInfos[clip] = info
    return info
  }

  // MARK: - Encryption

  /// Whether [clip]'s stream is still encrypted (or not a readable BDAV stream at all because of it).
  func isEncrypted(clip: String) -> Bool {
    guard let source = clipSource(clip) else { return false }
    return Self.encryptedUnits(source)
  }

  /// Whether the aligned units (32 packets of 192 bytes) sampled across [source] are encrypted.
  static func encryptedUnits(_ source: MediaByteSource) -> Bool {
    let unit: Int64 = 6144
    let units = source.size / unit
    guard units > 0 else { return false }
    var encrypted = 0, sampled = 0
    for fraction in [0.0, 0.25, 0.5, 0.75] {
      let first = Int64(Double(units) * fraction)
      for u in first..<min(units, first + 4) {
        guard let d = source.read(u * unit, Int(unit)) else { continue }
        let b = [UInt8](d)
        sampled += 1
        let copyBits = b[0] >> 6
        let broken = (0..<32).filter { b[$0 * 192 + 4] != 0x47 }.count
        // Scrambled packets, flagged by the copy-permission bits (or past doubt without them).
        if broken > 4 && copyBits != 0 || broken > 24 { encrypted += 1 }
      }
    }
    return sampled > 0 && encrypted * 2 >= sampled
  }

  /// No title was found: whether that is because the disc is encrypted (its marker folders, or
  /// its first stream).
  private static func anyEncrypted(_ files: DiscFileSystem, names: Names) -> Bool {
    if files.exists("AACS") || files.exists("BDSVM") { return true }
    guard let stream = files.resolve("BDMV/STREAM"),
          let first = files.entries(stream)?.filter({ !$0.isDirectory }).max(by: { $0.size < $1.size }),
          let source = files.open(stream + "/" + first.name) else { return false }
    return encryptedUnits(source)
  }
}
