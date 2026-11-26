// The Blu-ray (BDMV) navigation files the player needs (docs/v1.2/player/NATIVE_ENGINE.md,
// "Blu-ray and DVD discs"), read from their published structure:
//
// - `index.bdmv`: the first-play object, the top menu and the title table (each title an HDMV
//   movie object or a BD-J object).
// - `MovieObject.bdmv`: each movie object's navigation commands, read only for the playlists
//   they start with an immediate "play playlist" command (a hint for the main title).
// - `PLAYLIST/*.mpls`: play items (clip, in / out time, connection condition, angles), the STN
//   table (the streams a play item offers: PIDs, coding types, languages) and the playlist marks
//   (chapters).
// - `CLIPINF/*.clpi`: the clip's programme (stream PIDs and coding info), its STC sequences
//   (presentation start and end), and the EP map: for each video PID, the entry points (keyframe
//   times and source packet numbers) that make seeking exact.
//
// Times in these files run on a 45 kHz clock (playlist times) or the 90 kHz PTS clock (EP map).
// Malformed files give nil, never a trap. Nothing is logged (rule 30).

import Foundation

/// Big-endian reads with bounds checks: any read past the end gives 0 and marks the reader failed.
struct BigEndianBytes {
  let b: [UInt8]
  private(set) var failed = false

  init(_ data: Data) { b = [UInt8](data) }

  var count: Int { b.count }

  mutating func u8(_ i: Int) -> Int {
    guard i >= 0, i < b.count else { failed = true; return 0 }
    return Int(b[i])
  }

  mutating func u16(_ i: Int) -> Int { u8(i) << 8 | u8(i + 1) }

  mutating func u32(_ i: Int) -> Int { u16(i) << 16 | u16(i + 2) }

  mutating func text(_ i: Int, _ n: Int) -> String {
    guard i >= 0, i + n <= b.count else { failed = true; return "" }
    return String(bytes: b[i..<(i + n)], encoding: .ascii) ?? ""
  }
}

/// `index.bdmv`: what the disc plays first and its titles.
struct BdIndex {
  struct Object: Equatable {
    /// An HDMV movie object (by id) or a BD-J object (by its five-digit name).
    enum Kind: Equatable { case hdmv(Int), bdj(String), none }
    let kind: Kind
  }

  let firstPlay: Object
  let topMenu: Object
  let titles: [Object]

  init?(_ data: Data) {
    var r = BigEndianBytes(data)
    guard r.text(0, 4) == "INDX" else { return nil }
    let start = r.u32(8)
    func object(_ at: Int) -> Object {
      let type = r.u8(at) >> 6
      switch type {
      case 1: return Object(kind: .hdmv(r.u16(at + 6)))
      case 2: return Object(kind: .bdj(r.text(at + 6, 5)))
      default: return Object(kind: .none)
      }
    }
    firstPlay = object(start + 4)
    topMenu = object(start + 16)
    let count = r.u16(start + 28)
    titles = (0..<count).map { object(start + 30 + $0 * 12) }
    if r.failed { return nil }
  }
}

/// `MovieObject.bdmv`: per movie object, the playlists its commands play by number.
struct BdMovieObjects {
  let playlists: [[Int]]

  init?(_ data: Data) {
    var r = BigEndianBytes(data)
    guard r.text(0, 4) == "MOBJ" else { return nil }
    let count = r.u16(40 + 8)
    var at = 40 + 10
    var all: [[Int]] = []
    for _ in 0..<count {
      let commands = r.u16(at + 2)
      at += 4
      var played: [Int] = []
      for c in 0..<commands {
        let op = at + c * 12
        let group = (r.u8(op) >> 3) & 3, subGroup = r.u8(op) & 7
        let immediate = r.u8(op + 1) & 0x80 != 0
        let branch = r.u8(op + 1) & 0x0F
        // Branch group, play sub-group: PlayPL, PlayPL at a play item, PlayPL at a mark.
        if group == 0, subGroup == 2, branch <= 2, immediate { played.append(r.u32(op + 4)) }
      }
      at += commands * 12
      all.append(played)
      if r.failed { break }
    }
    if r.failed && all.isEmpty { return nil }
    playlists = all
  }
}

/// One stream a playlist offers (STN table entry).
struct BdStream: Equatable {
  enum Kind: Equatable { case video, audio, subtitle, textSubtitle, interactive, secondaryAudio, secondaryVideo }
  let kind: Kind
  /// The stream's PID in the main clip, or nil for a stream of a sub path (another file).
  let pid: Int?
  let codingType: Int
  let language: String?
}

/// `PLAYLIST/nnnnn.mpls`.
struct BdPlaylist {
  struct Item {
    /// The clip's five-digit name ("00012"), per angle (the first is the main one).
    let clips: [String]
    /// In and out times on the clip's 45 kHz clock.
    let inTime: Int64
    let outTime: Int64
    /// How the item joins the one before: 1 not seamless, 5 seamless at a clean break, 6 seamless.
    let connection: Int
    let stcId: Int
    var clip: String { clips[0] }
    var length45k: Int64 { max(0, outTime - inTime) }
  }

  struct Mark {
    /// 1: an entry mark (a chapter); 2: a link point.
    let type: Int
    let item: Int
    /// On the item's clip clock (45 kHz).
    let time: Int64
  }

  let items: [Item]
  let marks: [Mark]
  /// The first play item's STN table.
  let streams: [BdStream]

  var length45k: Int64 { items.reduce(0) { $0 + $1.length45k } }
  var angles: Int { items.map(\.clips.count).max() ?? 1 }
  var chapters: [Mark] { marks.filter { $0.type == 1 } }

  init?(_ data: Data) {
    var r = BigEndianBytes(data)
    guard r.text(0, 4) == "MPLS" else { return nil }
    let listStart = r.u32(8), markStart = r.u32(12)
    let itemCount = r.u16(listStart + 6)
    var at = listStart + 10
    var items: [Item] = []
    var streams: [BdStream] = []
    for index in 0..<itemCount {
      let length = r.u16(at)
      let body = at + 2
      var clips = [r.text(body, 5)]
      let multiAngle = r.u8(body + 10) & 0x10 != 0
      let connection = r.u8(body + 10) & 0x0F
      let stc = r.u8(body + 11)
      let inTime = Int64(r.u32(body + 12)), outTime = Int64(r.u32(body + 16))
      var next = body + 32
      if multiAngle {
        let angles = r.u8(next)
        next += 2
        for _ in 1..<max(angles, 1) {
          clips.append(r.text(next, 5))
          next += 10
        }
      }
      if index == 0 { streams = Self.stn(&r, at: next) }
      if r.failed { return nil }
      items.append(Item(clips: clips, inTime: inTime, outTime: outTime, connection: connection, stcId: stc))
      at = body + length
    }
    var marks: [Mark] = []
    if markStart > 0 {
      let count = r.u16(markStart + 4)
      for i in 0..<count {
        let m = markStart + 6 + i * 14
        marks.append(Mark(type: r.u8(m + 1), item: r.u16(m + 2), time: Int64(r.u32(m + 4))))
      }
    }
    if r.failed || items.isEmpty { return nil }
    self.items = items
    self.marks = marks
    self.streams = streams
  }

  /// The STN table at [at]: primary video, primary audio, presentation graphics and text
  /// subtitles, interactive graphics, secondary audio and secondary video, in that order.
  private static func stn(_ r: inout BigEndianBytes, at: Int) -> [BdStream] {
    let counts = (video: r.u8(at + 4), audio: r.u8(at + 5), pg: r.u8(at + 6), ig: r.u8(at + 7),
                  secondaryAudio: r.u8(at + 8), secondaryVideo: r.u8(at + 9))
    var i = at + 16
    var out: [BdStream] = []
    func entry(_ kind: BdStream.Kind) {
      let entryLength = r.u8(i)
      let type = r.u8(i + 1)
      let pid: Int? = switch type {
      case 1: r.u16(i + 2)
      case 3: r.u16(i + 3)
      default: nil
      }
      i += 1 + entryLength
      let attributesLength = r.u8(i)
      let coding = r.u8(i + 1)
      var language: String?
      switch coding {
      case 0x03, 0x04, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0xA1, 0xA2: language = r.text(i + 3, 3)
      case 0x90, 0x91: language = r.text(i + 2, 3)
      case 0x92: language = r.text(i + 3, 3)
      default: break
      }
      i += 1 + attributesLength
      let resolved: BdStream.Kind = kind == .subtitle && coding == 0x92 ? .textSubtitle : kind
      out.append(BdStream(kind: resolved, pid: pid, codingType: coding, language: language.flatMap(Self.language)))
    }
    for _ in 0..<counts.video { entry(.video) }
    for _ in 0..<counts.audio { entry(.audio) }
    for _ in 0..<counts.pg { entry(.subtitle) }
    for _ in 0..<counts.ig { entry(.interactive) }
    for _ in 0..<counts.secondaryAudio {
      entry(.secondaryAudio)
      // Which primary audio streams it may mix with.
      let n = r.u8(i)
      i += 2 + n + (n & 1)
    }
    for _ in 0..<counts.secondaryVideo {
      entry(.secondaryVideo)
      let audio = r.u8(i)
      i += 2 + audio + (audio & 1)
      let pg = r.u8(i)
      i += 2 + pg + (pg & 1)
    }
    return r.failed ? out.filter { $0.kind == .video || $0.kind == .audio || $0.kind == .subtitle } : out
  }

  /// An ISO 639-2 code as the disc writes it, or nil for none / "und".
  private static func language(_ code: String) -> String? {
    let c = code.lowercased()
    guard c.count == 3, c.allSatisfy({ $0.isLetter }), c != "und" else { return nil }
    return c
  }
}

/// `CLIPINF/nnnnn.clpi`.
struct BdClipInfo {
  /// One entry point: a keyframe's PTS (90 kHz, its low nine bits cleared: the map stores only the
  /// bits above them) and the source packet it starts in.
  struct EntryPoint {
    let pts: Int64
    let packet: Int64
  }

  /// The programme's streams: PID and coding type.
  let streams: [(pid: Int, codingType: Int)]
  /// Per video PID, its entry points in time order.
  let entryPoints: [Int: [EntryPoint]]
  /// The presentation start and end of the first STC sequence (45 kHz), when given.
  let presentation: (start: Int64, end: Int64)?

  init?(_ data: Data) {
    var r = BigEndianBytes(data)
    guard r.text(0, 4) == "HDMV" else { return nil }
    let sequenceStart = r.u32(8), programStart = r.u32(12), cpiStart = r.u32(16)

    var presentation: (Int64, Int64)?
    if sequenceStart > 0, r.u8(sequenceStart + 5) > 0, r.u8(sequenceStart + 10) > 0 {
      // The first ATC sequence's first STC sequence.
      let stc = sequenceStart + 12
      presentation = (Int64(r.u32(stc + 6)), Int64(r.u32(stc + 10)))
    }
    self.presentation = r.failed ? nil : presentation

    var streams: [(Int, Int)] = []
    if programStart > 0, r.u8(programStart + 5) > 0 {
      let count = r.u8(programStart + 6 + 6)
      var i = programStart + 6 + 8
      for _ in 0..<count {
        let pid = r.u16(i)
        let length = r.u8(i + 2)
        streams.append((pid, r.u8(i + 3)))
        i += 3 + length
      }
    }
    self.streams = streams

    var points: [Int: [EntryPoint]] = [:]
    if cpiStart > 0, r.u32(cpiStart) > 0, r.u16(cpiStart + 4) & 0x0F == 1 {
      let map = cpiStart + 6
      let pids = r.u8(map + 1)
      for p in 0..<pids {
        let e = map + 2 + p * 12
        let pid = r.u16(e)
        let coarseCount = (r.u8(e + 3) & 0x03) << 14 | r.u16(e + 4) >> 2
        let fineCount = (r.u8(e + 5) & 0x03) << 16 | r.u16(e + 6)
        let table = map + r.u32(e + 8)
        let fineTable = table + r.u32(table)
        var coarse: [(fine: Int, pts: Int64, packet: Int64)] = []
        for c in 0..<coarseCount {
          let at = table + 4 + c * 8
          let word = r.u32(at)
          coarse.append((word >> 14, Int64(word & 0x3FFF), Int64(r.u32(at + 4))))
        }
        var list: [EntryPoint] = []
        list.reserveCapacity(fineCount)
        for (ci, c) in coarse.enumerated() {
          let end = ci + 1 < coarse.count ? coarse[ci + 1].fine : fineCount
          guard c.fine <= end, end <= fineCount else { break }
          for f in c.fine..<end {
            let word = r.u32(fineTable + f * 4)
            let ptsFine = Int64((word >> 17) & 0x7FF), packetFine = Int64(word & 0x1FFFF)
            let pts = (c.pts & ~1) << 19 | ptsFine << 9
            let packet = (c.packet & ~0x1FFFF) | packetFine
            list.append(EntryPoint(pts: pts, packet: packet))
          }
        }
        if !r.failed { points[pid] = list }
      }
    }
    entryPoints = points
  }
}
