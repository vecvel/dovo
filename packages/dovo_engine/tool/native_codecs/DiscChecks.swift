// The disc checks `selfcheck` runs and the `bdinfo` / `bdmake` modes: a synthetic Blu-ray (two
// clips on unrelated clocks, a main playlist that enters and leaves clips at in / out times and
// comes back to the first clip, a duplicate, a multi-angle title, a short one), the same disc as
// UDF 2.50 (metadata partition) and 1.02 images, an encrypted copy, and a DVD title set.

import Foundation

enum DiscChecks {
  private static var failures = 0

  private static func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok    " : "FAIL  ") + what)
    if !ok { failures += 1 }
  }

  static let seeds = NSHomeDirectory() + "/Desktop/vecvel/dovo-test-media/seeds/"

  /// What the synthetic Blu-ray should read as.
  struct Expected {
    var main = "00001"
    var titles = ["00001", "00004"]
    var durationNs: Int64 = 0
    var chaptersNs: [Int64] = []
    /// Where each item of the main playlist starts on its timeline.
    var itemStartsNs: [Int64] = []
    var videoFrames = 0
  }

  // MARK: - Building

  /// Writes the synthetic Blu-ray into [root] (BDMV/…) and says what it should read as.
  @discardableResult
  static func makeBluRay(_ root: URL) -> Expected? {
    guard let seedData = FileManager.default.contents(atPath: seeds + "h264_ac3.m2ts") else { return nil }
    let seed = [UInt8](seedData)
    let span = TestClips.span(seed).span
    let copies = 40
    let a = TestClips.make(seed: seed, copies: copies, start: 900_000)
    let b = TestClips.make(seed: seed, copies: copies, start: 45_000_000)
    let fm = FileManager.default
    let bdmv = root.appendingPathComponent("BDMV")
    for dir in ["PLAYLIST", "CLIPINF", "STREAM", "BACKUP"] {
      try? fm.createDirectory(at: bdmv.appendingPathComponent(dir), withIntermediateDirectories: true)
    }
    func file(_ path: String, _ data: Data) { fm.createFile(atPath: bdmv.appendingPathComponent(path).path, contents: data) }
    for (name, clip) in [("00010", a), ("00011", b), ("00012", a)] {
      file("STREAM/\(name).m2ts", Data(clip.data))
      file("CLIPINF/\(name).clpi", TestBdmv.clipInfo(keys: clip.keys, videoPid: 0x1011, audioPid: 0x1100, start: clip.first,
                                                       end: clip.end, packets: clip.data.count / 192))
    }
    file("index.bdmv", TestBdmv.index())
    file("MovieObject.bdmv", TestBdmv.movieObjects(playlist: 1))
    let streams = [
      TestBdmv.Stream(kind: 0, pid: 0x1011, coding: 0x1B),
      TestBdmv.Stream(kind: 1, pid: 0x1100, coding: 0x81, language: "deu"),
      TestBdmv.Stream(kind: 1, pid: 0x1101, coding: 0x81, language: "fra"), // not in the clip
      TestBdmv.Stream(kind: 3, pid: 0x1400, coding: 0x91, language: "eng"), // menu graphics
    ]
    let half: (Int64) -> Int64 = { $0 / 2 }
    // The keyframe that starts copy [n] of a clip (its first picture; the sound starts a little earlier).
    func key(_ clip: (data: [UInt8], keys: [(pts: Int64, spn: Int)], first: Int64, end: Int64), _ n: Int) -> Int64 {
      clip.keys.first { $0.pts >= clip.first + Int64(n) * span }!.pts
    }
    let main = [
      TestBdmv.Item(clip: "00010", inTime: half(a.first), outTime: half(a.end)),
      TestBdmv.Item(clip: "00011", inTime: half(key(b, 2)), outTime: half(key(b, 38)), connection: 5),
      TestBdmv.Item(clip: "00010", inTime: half(key(a, 10)), outTime: half(key(a, 30))),
    ]
    let marks: [(item: Int, time: Int64)] = [(0, half(a.first)), (0, half(a.first) + 20 * 45_000), (1, main[1].inTime),
                                              (2, main[2].inTime + 5 * 45_000)]
    file("PLAYLIST/00000.mpls", TestBdmv.playlist([TestBdmv.Item(clip: "00010", inTime: half(a.first), outTime: half(a.first) + 20 * 45_000)],
                                                  streams: streams, marks: []))
    file("PLAYLIST/00001.mpls", TestBdmv.playlist(main, streams: streams, marks: marks))
    file("PLAYLIST/00002.mpls", TestBdmv.playlist(main, streams: streams, marks: []))
    file("PLAYLIST/00004.mpls", TestBdmv.playlist([
      TestBdmv.Item(clip: "00011", inTime: half(b.first), outTime: half(b.end)),
      TestBdmv.Item(clip: "00010", inTime: half(a.first), outTime: half(a.end), angles: ["00012"]),
    ], streams: streams, marks: [(0, half(b.first))]))
    var e = Expected()
    // Item lengths from the 45 kHz in / out times, as the playlist states them.
    let lengths = main.map { ($0.outTime - $0.inTime) * 200_000 / 9 }
    e.itemStartsNs = [0, lengths[0], lengths[0] + lengths[1]]
    e.durationNs = lengths.reduce(0, +)
    e.chaptersNs = [0, 20_000_000_000, e.itemStartsNs[1], e.itemStartsNs[2] + 5_000_000_000]
    e.videoFrames = 96 * 18
    return e
  }

  /// A DVD title set (two VOB parts of one program stream) in [root]/VIDEO_TS; [scramble] marks
  /// every PES packet as CSS-scrambled.
  static func makeDvd(_ root: URL, scramble: Bool = false) -> Bool {
    guard let vob = FileManager.default.contents(atPath: seeds + "mpeg2_mp2.vob") else { return false }
    var bytes = [UInt8](vob)
    if scramble {
      var at = 0
      while at + 2048 <= bytes.count {
        defer { at += 2048 }
        guard bytes[at + 3] == 0xBA, bytes[at + 4] >> 6 == 1 else { continue }
        let pes = at + 14 + Int(bytes[at + 13] & 7)
        guard pes + 7 < at + 2048, bytes[pes + 2] == 1, bytes[pes + 3] == 0xBD || (0xC0...0xEF).contains(bytes[pes + 3]) else { continue }
        bytes[pes + 6] |= 0x10
      }
    }
    let folder = root.appendingPathComponent("VIDEO_TS")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let fm = FileManager.default
    fm.createFile(atPath: folder.appendingPathComponent("VIDEO_TS.IFO").path, contents: Data("DVDVIDEO-VMG".utf8) + Data(count: 2036))
    // One program stream split into two parts at a pack boundary, as discs split at 1 GB.
    let cut = bytes.count / 2048 / 2 * 2048
    fm.createFile(atPath: folder.appendingPathComponent("VTS_01_1.VOB").path, contents: Data(bytes[..<cut]))
    fm.createFile(atPath: folder.appendingPathComponent("VTS_01_2.VOB").path, contents: Data(bytes[cut...]))
    // A smaller title set (extras) the main title must not be.
    fm.createFile(atPath: folder.appendingPathComponent("VTS_02_1.VOB").path, contents: Data(bytes.prefix(cut / 2048 / 2 * 2048)))
    return true
  }

  // MARK: - Reading

  /// Every packet of [reader]: (track, pts, keyframe, a hash of the data).
  private static func readAll(_ reader: MediaReader) -> [(track: Int, pts: Int64, key: Bool, hash: Int)] {
    var out: [(Int, Int64, Bool, Int)] = []
    while let p = reader.nextPacket() { out.append((p.track, p.ptsNs, p.keyframe, p.data.hashValue)) }
    return out
  }

  // MARK: - Checks

  static func run() -> Int {
    failures = 0
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dovo-selfcheck-disc-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let disc = dir.appendingPathComponent("MOVIE")
    guard let expected = makeBluRay(disc) else {
      check(false, "the synthetic Blu-ray is written")
      return failures
    }
    titleChoice(disc, expected)
    guard let folderPackets = playback(disc, expected) else { return failures }
    images(dir, disc, expected, folderPackets)
    encryption(dir, disc)
    dvd(dir)
    return failures
  }

  private struct BdSummary {
    struct Title { let playlist: String; let durationNs: Int64; let chapters: Int; let angles: Int; let clips: [String] }
    struct Stream { let kind: String; let pid: Int?; let coding: Int; let language: String }
    var titles: [Title] = []
    var duplicates: [String: String] = [:]
    var streams: [Stream] = []
  }

  private static func bluraySummary(_ url: URL) -> Result<BdSummary, DiscError> {
    var err: Int32 = 0
    var buf = DovoBuffer()
    guard dovo_bluray_summary(url.path, &err, &buf) == 1 else {
      return .failure(err == Int32(DOVO_DISC_ENCRYPTED) ? .encrypted : .noTitle)
    }
    defer { dovo_buffer_free(buf) }
    let text = buf.ptr.map { String(decoding: UnsafeBufferPointer(start: $0, count: buf.len), as: UTF8.self) } ?? ""
    var out = BdSummary()
    for line in text.split(separator: "\n") {
      let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
      switch cols.first {
      case "T" where cols.count >= 6:
        out.titles.append(BdSummary.Title(
          playlist: cols[1],
          durationNs: Int64(cols[2]) ?? 0,
          chapters: Int(cols[3]) ?? 0,
          angles: Int(cols[4]) ?? 1,
          clips: cols[5].split(separator: ",").map(String.init)
        ))
      case "D" where cols.count >= 3:
        out.duplicates[cols[1]] = cols[2]
      case "S" where cols.count >= 5:
        out.streams.append(BdSummary.Stream(
          kind: cols[1],
          pid: cols[2] == "-" ? nil : Int(cols[2]),
          coding: Int(cols[3]) ?? 0,
          language: cols[4]
        ))
      default: break
      }
    }
    return out.titles.isEmpty ? .failure(.noTitle) : .success(out)
  }

  private static func titleChoice(_ disc: URL, _ e: Expected) {
    guard case .success(let bd) = bluraySummary(disc) else {
      return check(false, "the synthetic Blu-ray folder opens as a disc")
    }
    let names = bd.titles.map(\.playlist)
    check(names == e.titles && bd.titles.first?.playlist == e.main,
          "the main title is the longest playlist; short ones are left out (\(names))")
    check(bd.duplicates == ["00002": "00001"], "a playlist repeating the main one is hidden as a duplicate")
    check(bd.titles.first { $0.playlist == "00004" }?.angles == 2, "a multi-angle title lists its angles")
    for url in [disc.appendingPathComponent("BDMV"), disc.appendingPathComponent("BDMV/index.bdmv")] {
      if case .success(let found) = bluraySummary(url) {
        check(found.titles.first?.playlist == e.main, "the disc opens from \(url.lastPathComponent) too")
      } else {
        check(false, "the disc opens from \(url.lastPathComponent) too")
      }
    }
  }

  private static func playback(_ disc: URL, _ e: Expected) -> [(track: Int, pts: Int64, key: Bool, hash: Int)]? {
    guard let reader = MediaReaders.open(disc) as? CoreDiscReader else {
      check(false, "the main title opens as one reader")
      return nil
    }
    check(abs(reader.durationNs - e.durationNs) < 1_000_000, "the duration is the sum of the play items (\(reader.durationNs / 1_000_000) ms)")
    let audio = reader.tracks.filter { $0.kind == .audio }
    check(reader.tracks.map(\.number) == [0x1011, 0x1100] && audio.first?.language == "deu" && audio.first?.isDefault == true,
          "tracks follow the STN table: its language, nothing it doesn't list")
    check(NativeProbe.plan(reader) != nil, "the engine plays the title")
    let chapters = reader.chapters.map(\.startNs)
    check(chapters.count == e.chaptersNs.count && zip(chapters, e.chaptersNs).allSatisfy { abs($0 - $1) < 1_000_000 },
          "chapters come from the playlist marks (\(chapters.map { $0 / 1_000_000 }))")

    let packets = readAll(reader)
    let video = packets.filter { $0.track == 0x1011 }
    let sound = packets.filter { $0.track == 0x1100 }
    check(video.count == e.videoFrames, "every picture of every play item is read once (\(video.count) of \(e.videoFrames))")
    let times = video.map(\.pts)
    let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
    check(gaps.allSatisfy { $0 > 0 && $0 < 80_000_000 }, "picture times run on across clips without a gap or a step back (max step \((gaps.max() ?? 0) / 1_000_000) ms)")
    let audioSteps = zip(sound.dropFirst(), sound).map { $0.pts - $1.pts }
    check(audioSteps.allSatisfy { $0 > 0 && $0 < 100_000_000 }, "sound times run on across clips too")
    check((times.first ?? -1) >= 0 && (times.last ?? .max) < e.durationNs, "every time lies on the playlist's timeline")
    for (i, start) in e.itemStartsNs.enumerated() where i > 0 {
      let first = video.first { $0.pts >= start - 1_000_000 }
      check(first.map { abs($0.pts - start) < 1_000_000 && $0.key } ?? false,
            "item \(i + 1) starts with its in-time keyframe exactly where item \(i) ends (\((first?.pts ?? -1) / 1_000_000) ms, \(start / 1_000_000) ms)")
    }

    // Seeking through the EP maps: the last keyframe at or before the target, every time.
    let keys = video.filter(\.key).map(\.pts)
    var exact = 0
    let targets: [Int64] = [5_000_000_000, 47_900_000_000, 48_500_000_000, 70_000_000_000, 95_000_000_000, 110_000_000_000]
    for t in targets {
      reader.seek(toNs: t, videoTrack: 0x1011)
      var first: MediaPacket?
      while let p = reader.nextPacket() {
        if p.track == 0x1011 {
          first = p
          break
        }
      }
      let want = keys.last { $0 <= t + 6_000_000 }
      if let first, first.keyframe, first.ptsNs == want { exact += 1 } else {
        print("      seek to \(t / 1_000_000) ms: got \(first.map { "\($0.ptsNs / 1_000_000) ms key=\($0.keyframe)" } ?? "-"), want \((want ?? -1) / 1_000_000) ms")
      }
    }
    check(exact == targets.count, "seeks land on the last keyframe at or before the target (\(exact) of \(targets.count))")
    reader.seek(toNs: 0, videoTrack: nil)
    let again = readAll(reader)
    check(again.count == packets.count && zip(again, packets).allSatisfy { $0.pts == $1.pts && $0.hash == $1.hash },
          "a seek back to the start reads the same packets again")
    if let scan = reader.scanKeyframes(videoTrack: 0x1011, progress: { _, _ in true }) {
      check(scan.keys == keys && scan.changes.count == 2,
            "the keyframe scan matches the keyframes the reader hands out (\(scan.keys.count) of \(keys.count), \(scan.changes.count) changes"
              + (scan.keys == keys ? ")" : "; scan \(scan.keys.prefix(3)), reader \(keys.prefix(3)))"))
    } else {
      check(false, "the keyframe scan completes")
    }
    return packets
  }

  private static func images(_ dir: URL, _ disc: URL, _ e: Expected, _ folder: [(track: Int, pts: Int64, key: Bool, hash: Int)]) {
    func same(_ url: URL, _ what: String) {
      guard let reader = MediaReaders.open(url) as? CoreDiscReader else { return check(false, "\(what) opens") }
      let packets = readAll(reader)
      // Track by track (the reader flushes its streams' last packets at a clip's end in no fixed
      // order across readers).
      var same = packets.count == folder.count
      for track in Set(folder.map(\.track)) {
        let mine = packets.filter { $0.track == track }, theirs = folder.filter { $0.track == track }
        same = same && mine.count == theirs.count && zip(mine, theirs).allSatisfy { $0.pts == $1.pts && $0.hash == $1.hash }
      }
      let mainName = (try? bluraySummary(url).get())?.titles.first?.playlist
      check(mainName == e.main && same,
            "\(what): the same title and the same packets as the folder (\(packets.count) of \(folder.count))")
      reader.seek(toNs: 70_000_000_000, videoTrack: nil)
      var first: MediaPacket?
      while let p = reader.nextPacket() { if p.track == 0x1011 { first = p; break } }
      let want = folder.filter { $0.track == 0x1011 && $0.key }.map(\.pts).last { $0 <= 70_006_000_000 }
      check(first?.ptsNs == want, "\(what): seeking reads the clip in place")
    }
    let iso250 = dir.appendingPathComponent("movie-250.iso")
    if TestUdf.write(folder: disc, to: iso250) {
      same(iso250, "a UDF 2.50 image with a metadata partition and continued allocation descriptors")
      var buf = DovoBuffer()
      if dovo_udf_entries(iso250.path, "BDMV/STREAM", &buf) == 1 {
        let listed = buf.ptr.map { String(decoding: UnsafeBufferPointer(start: $0, count: buf.len), as: UTF8.self) } ?? ""
        dovo_buffer_free(buf)
        let files = listed.split(separator: "\n").map(String.init).sorted()
        check(files == ["00010.m2ts", "00011.m2ts", "00012.m2ts"], "the image's directories list as written")
      }
    } else { check(false, "the UDF 2.50 test image is written") }
    let iso102 = dir.appendingPathComponent("movie-102.iso")
    if TestUdf.write(folder: disc, to: iso102, options: .init(metadata: false, extentBlocks: 64, embedLimit: 0)) {
      same(iso102, "a UDF 1.02 image")
    } else { check(false, "the UDF 1.02 test image is written") }
    // An image made by the system's own tool, when there is one.
    let system = dir.appendingPathComponent("movie-system.iso")
    if makeSystemImage(disc, system) {
      same(system, "a UDF image made by hdiutil")
    } else {
      print("      (hdiutil not available: the system-made image is skipped)")
    }
  }

  /// A UDF 1.02 image of [folder] made by macOS's hdiutil (another writer than ours).
  static func makeSystemImage(_ folder: URL, _ output: URL) -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    task.arguments = ["makehybrid", "-quiet", "-udf", "-udf-version", "1.02", "-o", output.path, folder.path]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return false }
    task.waitUntilExit()
    return task.terminationStatus == 0 && FileManager.default.fileExists(atPath: output.path)
  }

  private static func copy(_ from: URL, _ to: URL) -> Bool {
    (try? FileManager.default.copyItem(at: from, to: to)) != nil
  }

  private static func encryption(_ dir: URL, _ disc: URL) {
    // Still encrypted: refused, whether a folder or an image.
    let locked = dir.appendingPathComponent("LOCKED")
    guard copy(disc, locked) else { return check(false, "the encrypted copy is written") }
    let clip = locked.appendingPathComponent("BDMV/STREAM/00010.m2ts")
    if let data = FileManager.default.contents(atPath: clip.path) {
      FileManager.default.createFile(atPath: clip.path, contents: Data(TestClips.scrambled([UInt8](data))))
    }
    try? FileManager.default.createDirectory(at: locked.appendingPathComponent("AACS"), withIntermediateDirectories: true)
    func refused(_ url: URL) -> Bool {
      do {
        _ = try MediaReaders.openChecked(url)
        return false
      } catch { return (error as? DiscError) == .encrypted }
    }
    check(refused(locked), "an AACS-encrypted disc is refused as encrypted, not played as noise")
    let image = dir.appendingPathComponent("locked.iso")
    check(TestUdf.write(folder: locked, to: image) && refused(image), "an encrypted disc image is refused too")
    // A decrypted backup that kept its AACS folder plays.
    let backup = dir.appendingPathComponent("BACKUP")
    if copy(disc, backup) {
      try? FileManager.default.createDirectory(at: backup.appendingPathComponent("AACS"), withIntermediateDirectories: true)
      check((try? MediaReaders.openChecked(backup)) as? CoreDiscReader != nil, "a decrypted backup with its AACS folder still plays")
    }
  }

  private static func dvd(_ dir: URL) {
    let root = dir.appendingPathComponent("DVD")
    guard makeDvd(root) else { return check(false, "the DVD title set is written") }
    let single = MediaReaders.open(URL(fileURLWithPath: seeds + "mpeg2_mp2.vob"))
    let reader = MediaReaders.open(root)
    check(reader?.container == .mpegPs && reader.map { NativeProbe.plan($0) != nil } == true,
          "a DVD folder plays its main title set as a program stream")
    if let reader, let single {
      let parts = readAll(reader), whole = readAll(single)
      check(reader.durationNs == single.durationNs && parts.count == whole.count
              && zip(parts, whole).allSatisfy { $0.pts == $1.pts && $0.hash == $1.hash },
            "the title set's VOB parts read end to end as the one stream they split (\(parts.count) of \(whole.count) packets)")
    }
    check(MediaReaders.open(root.appendingPathComponent("VIDEO_TS"))?.container == .mpegPs, "the DVD opens from its VIDEO_TS folder too")
    let ours = dir.appendingPathComponent("dvd.iso")
    check(TestUdf.write(folder: root, to: ours, options: .init(metadata: false, extentBlocks: 16, embedLimit: 512))
            && MediaReaders.open(ours)?.container == .mpegPs, "a DVD image (UDF 1.02) plays")
    let system = dir.appendingPathComponent("dvd-system.iso")
    if makeSystemImage(root, system) {
      check(MediaReaders.open(system)?.container == .mpegPs, "a DVD image made by hdiutil plays")
    }
    let locked = dir.appendingPathComponent("DVD-CSS")
    if makeDvd(locked, scramble: true) {
      var refused = false
      do { _ = try MediaReaders.openChecked(locked) } catch { refused = (error as? DiscError) == .encrypted }
      check(refused, "a CSS-scrambled DVD is refused as encrypted")
    }
  }

  // MARK: - Modes

  /// `bdinfo <path>`: the disc's titles, the main one, its chapters and streams.
  static func info(_ path: String) {
    let url = URL(fileURLWithPath: path)
    guard CoreMediaReader.isDiscCandidate(url) else {
      fail("not a disc (an .iso, a BDMV or VIDEO_TS folder, a disc root or index.bdmv)")
    }
    let reader: MediaReader?
    do { reader = try MediaReaders.openChecked(url) } catch {
      fail((error as? DiscError)?.message ?? "can't open")
    }
    guard let reader else { fail("not a disc (an .iso, a BDMV or VIDEO_TS folder, a disc root or index.bdmv)") }
    if reader.container == .mpegPs {
      print("DVD: main title set \(reader.durationNs / 1_000_000) ms")
      for t in reader.tracks { print("  track \(t.number) \(t.kind) \(t.codecId) lang=\(t.language ?? "-")") }
      return
    }
    guard let bd = try? bluraySummary(url).get(), let main = bd.titles.first else { fail("can't open") }
    func time(_ ns: Int64) -> String { String(format: "%d:%02d:%02d", ns / 3_600_000_000_000, ns / 60_000_000_000 % 60, ns / 1_000_000_000 % 60) }
    print("Blu-ray: \(bd.titles.count) titles, main \(main.playlist)")
    for t in bd.titles {
      print("  \(t.playlist).mpls \(time(t.durationNs)) chapters=\(t.chapters) clips=\(t.clips.count) angles=\(t.angles)"
        + (t.playlist == main.playlist ? "  [main]" : ""))
    }
    for (hidden, of) in bd.duplicates.sorted(by: { $0.key < $1.key }) { print("  \(hidden).mpls duplicates \(of).mpls (hidden)") }
    let chapters = (reader as? MediaChapterProviding)?.chapters ?? []
    print("main title: \(time(reader.durationNs)), \(chapters.count) chapters")
    for (i, c) in chapters.enumerated() { print("  chapter \(i + 1) at \(time(c.startNs))") }
    for s in bd.streams {
      print("  STN \(s.kind) pid=\(s.pid.map { String(format: "0x%04X", $0) } ?? "sub path") coding=0x\(String(s.coding, radix: 16)) lang=\(s.language)")
    }
    for t in reader.tracks { print("  track \(t.number) \(t.kind) \(t.codecId) lang=\(t.language ?? "-") default=\(t.isDefault)") }
  }

  /// `bdmake <dir> [iso]`: writes the synthetic Blu-ray (and a UDF 2.50 image of it).
  static func make(_ path: String, image: Bool) {
    let root = URL(fileURLWithPath: path)
    guard makeBluRay(root) != nil else { fail("can't write the disc") }
    if image {
      let iso = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + ".iso")
      guard TestUdf.write(folder: root, to: iso) else { fail("can't write the image") }
      print(iso.path)
    }
    print(root.path)
  }
}
