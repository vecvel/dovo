// Synthetic Blu-ray and DVD discs for the harness (tests only, never shipped): BDAV clips built
// from the seed transport streams, the BDMV navigation files that describe them (index,
// movie objects, playlists, clip information with EP maps), a UDF image writer (2.50 with a
// metadata partition, or 1.02 with one physical partition), and the disc checks `selfcheck` runs.
// Everything is written from the published structure of each format, in our own layout.

import Foundation

// MARK: - Byte writing

/// A growable big-endian / little-endian byte buffer.
struct ByteWriter {
  var b: [UInt8] = []
  var count: Int { b.count }
  mutating func u8(_ v: Int) { b.append(UInt8(truncatingIfNeeded: v)) }
  mutating func u16(_ v: Int) { u8(v >> 8); u8(v) }
  mutating func u32(_ v: Int) { u16(v >> 16); u16(v) }
  mutating func text(_ s: String, _ n: Int) {
    let bytes = Array(s.utf8.prefix(n))
    b += bytes + [UInt8](repeating: 0, count: n - bytes.count)
  }
  mutating func zeros(_ n: Int) { b += [UInt8](repeating: 0, count: n) }
  mutating func put32(_ at: Int, _ v: Int) { for i in 0..<4 { b[at + i] = UInt8(truncatingIfNeeded: v >> (24 - 8 * i)) } }
  mutating func put16(_ at: Int, _ v: Int) { b[at] = UInt8(truncatingIfNeeded: v >> 8); b[at + 1] = UInt8(truncatingIfNeeded: v) }
}

// MARK: - BDAV clips

enum TestClips {
  /// A clip made of [copies] of a 192-byte-packet seed, its times shifted to start at [start]
  /// (90 kHz) and run on; returns the bytes, the keyframes (PTS, source packet number) and the
  /// clip's first and end time.
  static func make(seed: [UInt8], copies: Int, start: Int64) -> (data: [UInt8], keys: [(pts: Int64, spn: Int)], first: Int64, end: Int64) {
    let (lo, span) = span(seed)
    var out: [UInt8] = []
    out.reserveCapacity(seed.count * copies)
    var keys: [(Int64, Int)] = []
    for c in 0..<copies {
      let shift = start + Int64(c) * span - lo
      let base = out.count / 192
      var copy = seed
      var i = 0
      while i + 192 <= copy.count {
        defer { i += 192 }
        let p = i + 4
        guard copy[p] == 0x47, copy[p + 1] & 0x40 != 0 else { continue }
        var at = p + 4
        let adaptation = copy[p + 3] & 0x20 != 0
        if adaptation { at += 1 + Int(copy[p + 4]) }
        guard at + 14 <= p + 188, copy[at] == 0, copy[at + 1] == 0, copy[at + 2] == 1, copy[at + 7] & 0x80 != 0 else { continue }
        let pts = rewrite(&copy, at + 9, shift)
        if copy[at + 7] & 0x40 != 0 { _ = rewrite(&copy, at + 14, shift) }
        let pid = Int(copy[p + 1] & 0x1F) << 8 | Int(copy[p + 2])
        if pid == 0x1011, adaptation, copy[p + 4] > 0, copy[p + 5] & 0x40 != 0 { keys.append((pts, base + i / 192)) }
      }
      out += copy
    }
    return (out, keys, start, start + Int64(copies) * span)
  }

  /// The seed's first PES time and its length (last time + one frame − first).
  static func span(_ data: [UInt8]) -> (first: Int64, span: Int64) {
    var lo = Int64.max, hi = Int64.min
    var i = 0
    while i + 192 <= data.count {
      defer { i += 192 }
      let p = i + 4
      guard data[p] == 0x47, data[p + 1] & 0x40 != 0 else { continue }
      var at = p + 4
      if data[p + 3] & 0x20 != 0 { at += 1 + Int(data[p + 4]) }
      guard at + 14 <= p + 188, data[at] == 0, data[at + 1] == 0, data[at + 2] == 1, data[at + 7] & 0x80 != 0 else { continue }
      let v = time(data, at + 9)
      lo = min(lo, v)
      hi = max(hi, v)
    }
    return (lo, hi - lo + 6000)
  }

  static func time(_ b: [UInt8], _ o: Int) -> Int64 {
    Int64((b[o] >> 1) & 7) << 30 | Int64(b[o + 1]) << 22 | Int64(b[o + 2] >> 1) << 15 | Int64(b[o + 3]) << 7 | Int64(b[o + 4] >> 1)
  }

  private static func rewrite(_ out: inout [UInt8], _ o: Int, _ shift: Int64) -> Int64 {
    let v = (time(out, o) + shift) & ((1 << 33) - 1)
    out[o] = (out[o] & 0xF0) | UInt8((v >> 29) & 0x0E) | 1
    out[o + 1] = UInt8((v >> 22) & 0xFF)
    out[o + 2] = UInt8((v >> 14) & 0xFE) | 1
    out[o + 3] = UInt8((v >> 7) & 0xFF)
    out[o + 4] = UInt8((v << 1) & 0xFE) | 1
    return v
  }

  /// [data] as an AACS-encrypted stream would look: every aligned unit's copy-permission bits set
  /// and everything after its first 16 bytes scrambled.
  static func scrambled(_ data: [UInt8]) -> [UInt8] {
    var out = data
    var state: UInt32 = 0x1234_5678
    var unit = 0
    while unit + 6144 <= out.count {
      out[unit] |= 0xC0
      for i in (unit + 16)..<(unit + 6144) {
        state = state &* 1_664_525 &+ 1_013_904_223
        out[i] ^= UInt8(truncatingIfNeeded: state >> 24)
      }
      unit += 6144
    }
    return out
  }
}

// MARK: - BDMV navigation files

enum TestBdmv {
  struct Item {
    var clip: String
    var inTime: Int64 // 45 kHz
    var outTime: Int64
    var connection = 1
    var angles: [String] = []
  }

  struct Stream {
    var kind: Int // 0 video, 1 audio, 2 PG, 3 IG
    var pid: Int
    var coding: Int
    var language = ""
  }

  static func playlist(_ items: [Item], streams: [Stream], marks: [(item: Int, time: Int64)]) -> Data {
    var w = ByteWriter()
    w.text("MPLS0200", 8)
    w.u32(0); w.u32(0); w.u32(0) // PlayList, PlayListMark, extension addresses (filled below)
    w.zeros(20)
    // AppInfoPlayList.
    w.u32(14); w.u8(0); w.u8(1); w.u16(0); w.zeros(8); w.u16(0x4000)
    let listStart = w.count
    w.put32(8, listStart)
    w.u32(0) // length, filled below
    w.u16(0); w.u16(items.count); w.u16(0)
    for (index, item) in items.enumerated() {
      var p = ByteWriter()
      p.text(item.clip, 5); p.text("M2TS", 4)
      p.u8(0); p.u8((item.angles.isEmpty ? 0 : 0x10) | item.connection)
      p.u8(0)
      p.u32(Int(item.inTime)); p.u32(Int(item.outTime))
      p.zeros(8); p.u8(0); p.u8(0); p.u16(0)
      if !item.angles.isEmpty {
        p.u8(item.angles.count + 1); p.u8(0)
        for a in item.angles { p.text(a, 5); p.text("M2TS", 4); p.u8(0) }
      }
      // STN table (every item gets the same).
      _ = index
      var s = ByteWriter()
      s.u16(0); s.u16(0) // length (filled below), reserved
      for kind in 0..<4 { s.u8(streams.filter { $0.kind == kind }.count) }
      s.u8(0); s.u8(0); s.u8(0); s.zeros(5)
      for kind in 0..<4 {
        for st in streams where st.kind == kind {
          s.u8(9); s.u8(1); s.u16(st.pid); s.zeros(6)
          switch kind {
          case 0: s.u8(5); s.u8(st.coding); s.u8(0x63); s.zeros(3)
          case 1: s.u8(5); s.u8(st.coding); s.u8(0x31); s.text(st.language, 3)
          default: s.u8(5); s.u8(st.coding); s.text(st.language, 3); s.u8(0)
          }
        }
      }
      s.put16(0, s.count - 2)
      p.b += s.b
      w.u16(p.count)
      w.b += p.b
    }
    w.put32(listStart, w.count - listStart - 4)
    let markStart = w.count
    w.put32(12, markStart)
    w.u32(2 + marks.count * 14)
    w.u16(marks.count)
    for m in marks { w.u8(0); w.u8(1); w.u16(m.item); w.u32(Int(m.time)); w.u16(0xFFFF); w.u32(0) }
    return Data(w.b)
  }

  static func clipInfo(keys: [(pts: Int64, spn: Int)], videoPid: Int, audioPid: Int, start: Int64, end: Int64, packets: Int) -> Data {
    var w = ByteWriter()
    w.text("HDMV0200", 8)
    for _ in 0..<5 { w.u32(0) } // sequence, program, CPI, clip mark, extension addresses
    w.zeros(12)
    // ClipInfo.
    w.u32(4 + 4 + 4 + 4 + 128); w.u16(0); w.u8(1); w.u8(1); w.u32(0); w.u32(6_000_000); w.u32(packets); w.zeros(128)
    w.put32(8, w.count)
    w.u32(22); w.u8(0); w.u8(1); w.u32(0); w.u8(1); w.u8(0)
    w.u16(0x1001); w.u32(0); w.u32(Int(start / 2)); w.u32(Int(end / 2))
    let program = w.count
    w.put32(12, program)
    w.u32(0); w.u8(0); w.u8(1); w.u32(0); w.u16(0x100); w.u8(2); w.u8(0)
    w.u16(videoPid); w.u8(5); w.u8(0x1B); w.u8(0x63); w.zeros(3)
    w.u16(audioPid); w.u8(5); w.u8(0x81); w.u8(0x31); w.text("eng", 3)
    w.put32(program, w.count - program - 4)
    let cpi = w.count
    w.put32(16, cpi)
    w.u32(0) // length, filled below
    w.u16(1) // EP map
    let map = w.count
    w.u8(0); w.u8(1)
    // Coarse entries whenever the PTS or packet number's upper bits change.
    var coarse: [(fine: Int, pts: Int, spn: Int)] = []
    for (i, k) in keys.enumerated() {
      let key = (Int(k.pts >> 19), k.spn >> 17)
      if let last = coarse.last, (last.pts, last.spn >> 17) == (key.0 & 0x3FFF, key.1) { continue }
      coarse.append((i, Int(k.pts >> 19) & 0x3FFF, k.spn))
    }
    w.u16(videoPid)
    w.u8(0); w.u8((1 << 2) | (coarse.count >> 14)); w.u8(coarse.count >> 6); w.u8(((coarse.count & 0x3F) << 2) | (keys.count >> 16)); w.u16(keys.count & 0xFFFF)
    w.u32(w.count + 4 - map)
    let table = w.count
    w.u32(4 + coarse.count * 8)
    for c in coarse { w.u32(c.fine << 14 | c.pts); w.u32(c.spn) }
    precondition(w.count == table + 4 + coarse.count * 8)
    for k in keys { w.u32(Int((k.pts >> 9) & 0x7FF) << 17 | (k.spn & 0x1FFFF)) }
    w.put32(cpi, w.count - cpi - 4)
    return Data(w.b)
  }

  /// index.bdmv: first play and title 1 both run movie object 0.
  static func index() -> Data {
    var w = ByteWriter()
    w.text("INDX0200", 8)
    w.u32(78); w.u32(0); w.zeros(24)
    w.u32(34); w.zeros(34)
    w.u32(2 + 12 + 12 + 2 + 12)
    w.u8(0x40); w.zeros(3); w.u16(0x4000); w.u16(0); w.zeros(4) // first play
    w.zeros(12) // no top menu
    w.u16(1)
    w.u8(0x40); w.zeros(3); w.u16(0x4000); w.u16(0); w.zeros(4)
    return Data(w.b)
  }

  /// MovieObject.bdmv: object 0 plays [playlist].
  static func movieObjects(playlist: Int) -> Data {
    var w = ByteWriter()
    w.text("MOBJ0200", 8)
    w.u32(0); w.zeros(28)
    w.u32(4 + 2 + 4 + 12); w.u32(0); w.u16(1)
    w.u16(0); w.u16(1)
    w.u8(0x22); w.u8(0x80); w.u8(0); w.u8(0); w.u32(playlist); w.u32(0)
    return Data(w.b)
  }
}

// MARK: - UDF images

/// A UDF image writer for tests: a volume with one physical partition, and with [metadata] a
/// metadata partition (UDF 2.50) that holds the file set, every file entry and every directory.
/// File data is cut into extents of [extentBlocks] blocks so that long allocation descriptor
/// lists continue in allocation extent descriptors; files up to [embedLimit] bytes are embedded
/// in their entry.
enum TestUdf {
  struct Options {
    var metadata = true
    var extentBlocks = 8
    var embedLimit = 512
  }

  private final class Node {
    let name: String
    let url: URL
    let isDirectory: Bool
    var children: [Node] = []
    var size = 0
    var entryBlock = 0 // in the metadata (or physical) partition
    var dataBlocks: [Int] = [] // directory data blocks, same partition as the entry
    var aedBlocks: [Int] = []
    var fileStart = 0 // physical block of the file's data
    var uniqueId = 0
    weak var parent: Node?
    init(name: String, url: URL, isDirectory: Bool) {
      self.name = name
      self.url = url
      self.isDirectory = isDirectory
    }
  }

  static let blockSize = 2048
  private static let partitionStart = 272

  static func write(folder: URL, to output: URL, options: Options = Options()) -> Bool {
    let root = Node(name: "", url: folder, isDirectory: true)
    var all: [Node] = []
    func walk(_ n: Node) {
      all.append(n)
      guard n.isDirectory else { return }
      let names = ((try? FileManager.default.contentsOfDirectory(atPath: n.url.path)) ?? []).sorted()
      for name in names {
        let u = n.url.appendingPathComponent(name)
        var dir: ObjCBool = false
        FileManager.default.fileExists(atPath: u.path, isDirectory: &dir)
        let child = Node(name: name, url: u, isDirectory: dir.boolValue)
        child.parent = n
        if !dir.boolValue { child.size = ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? Int) ?? 0 }
        n.children.append(child)
        walk(child)
      }
    }
    walk(root)
    let extended = options.metadata
    let adStart = extended ? 216 : 176
    let adSize = options.metadata ? 16 : 8 // files: long (2.50) or short (1.02) descriptors

    // Metadata blocks: the file set descriptor and its terminator, then entries and directories.
    var meta = 2
    var unique = 16
    for n in all {
      n.uniqueId = n === root ? 0 : unique
      if n !== root { unique += 1 }
      n.entryBlock = meta
      meta += 1
      if n.isDirectory {
        let bytes = directoryBytes(n)
        let blocks = max(1, (bytes + blockSize - 1) / blockSize)
        n.dataBlocks = Array(meta..<(meta + blocks))
        meta += blocks
      } else if n.size > options.embedLimit {
        let extents = (n.size + options.extentBlocks * blockSize - 1) / (options.extentBlocks * blockSize)
        let inEntry = (blockSize - adStart) / adSize
        if extents > inEntry {
          var left = extents - (inEntry - 1)
          let perAed = (blockSize - 24) / adSize
          while left > 0 {
            n.aedBlocks.append(meta)
            meta += 1
            left -= left > perAed ? perAed - 1 : left
          }
        }
      }
    }
    // Physical layout: [metadata file entry, mirror entry, metadata, mirror] or [metadata], then data.
    let metaBlocks = meta
    let metaAt = options.metadata ? 2 : 0
    let mirrorAt = metaAt + metaBlocks
    var next = options.metadata ? mirrorAt + metaBlocks : metaBlocks
    for n in all where !n.isDirectory && n.size > options.embedLimit {
      n.fileStart = next
      next += (n.size + blockSize - 1) / blockSize
    }
    let partitionLength = next
    let total = partitionStart + partitionLength + 1
    var image = [UInt8](repeating: 0, count: total * blockSize)

    func put(_ sector: Int, _ block: [UInt8]) {
      image.replaceSubrange((sector * blockSize)..<(sector * blockSize + block.count), with: block)
    }
    /// A metadata block's sector (both copies when mirrored).
    func putMeta(_ block: Int, _ bytes: [UInt8]) {
      put(partitionStart + metaAt + block, bytes)
      if options.metadata { put(partitionStart + mirrorAt + block, bytes) }
    }
    let metaRef = options.metadata ? 1 : 0
    let version = options.metadata ? 3 : 2
    let revision = options.metadata ? 0x0250 : 0x0102

    // Volume recognition.
    for (i, id) in ["BEA01", options.metadata ? "NSR03" : "NSR02", "TEA01"].enumerated() {
      var w = ByteWriter()
      w.u8(0); w.text(id, 5); w.u8(1)
      put(16 + i, w.b)
    }
    // Volume descriptor sequences (main at 32, reserve at 48).
    for base in [32, 48] {
      put(base, primaryVolume(base, version: version))
      put(base + 1, implementationUse(base + 1, version: version, revision: revision))
      put(base + 2, partitionDescriptor(base + 2, version: version, length: partitionLength, metadata: options.metadata))
      put(base + 3, logicalVolume(base + 3, version: version, revision: revision, metadata: options.metadata,
                                  metaRef: metaRef, metaFile: 0, mirror: options.metadata ? 1 : 0))
      put(base + 4, unallocated(base + 4, version: version))
      put(base + 5, descriptor(8, version: version, location: base + 5, body: []))
    }
    put(64, integrity(64, version: version, revision: revision, partitions: options.metadata ? 2 : 1,
                      sizes: options.metadata ? [partitionLength, metaBlocks] : [partitionLength],
                      files: all.filter { !$0.isDirectory }.count, dirs: all.filter(\.isDirectory).count, next: unique))
    put(65, descriptor(8, version: version, location: 65, body: []))
    // Anchors.
    for sector in [256, total - 1] { put(sector, anchor(sector, version: version)) }

    // The metadata file and its mirror (on the physical partition).
    if options.metadata {
      for (block, type, start) in [(0, 250, metaAt), (1, 251, mirrorAt)] {
        var ads = ByteWriter()
        ads.u32le(metaBlocks * blockSize); ads.u32le(start)
        put(partitionStart + block, entry(location: block, version: version, extended: true, type: type, size: metaBlocks * blockSize,
                                         adType: 0, ads: ads.b, unique: 0, links: 1))
      }
    }
    // File set descriptor.
    putMeta(0, fileSet(location: 0, version: version, revision: revision, root: root.entryBlock, ref: metaRef))
    putMeta(1, descriptor(8, version: version, location: 1, body: []))
    for n in all {
      if n.isDirectory {
        let bytes = directoryData(n, version: version, ref: metaRef)
        for (i, block) in n.dataBlocks.enumerated() {
          var chunk = Array(bytes[min(bytes.count, i * blockSize)..<min(bytes.count, (i + 1) * blockSize)])
          chunk += [UInt8](repeating: 0, count: blockSize - chunk.count)
          putMeta(block, chunk)
        }
        var ads = ByteWriter()
        ads.u32le(bytes.count); ads.u32le(n.dataBlocks[0])
        putMeta(n.entryBlock, entry(location: n.entryBlock, version: version, extended: extended, type: 4, size: bytes.count,
                                    adType: 0, ads: ads.b, unique: n.uniqueId, links: 1 + n.children.filter(\.isDirectory).count))
        continue
      }
      guard let data = FileManager.default.contents(atPath: n.url.path) else { return false }
      if n.size <= options.embedLimit {
        putMeta(n.entryBlock, entry(location: n.entryBlock, version: version, extended: extended, type: 5, size: n.size,
                                    adType: 3, ads: [UInt8](data), unique: n.uniqueId, links: 1))
        continue
      }
      put(partitionStart + n.fileStart, [UInt8](data))
      // Its extents, then how they split over the entry and the allocation extent descriptors.
      var extents: [[UInt8]] = []
      var at = 0
      while at < n.size {
        let length = min(options.extentBlocks * blockSize, n.size - at)
        var a = ByteWriter()
        a.u32le(length)
        a.u32le(n.fileStart + at / blockSize)
        if options.metadata { a.u16le(0); a.zeros(6) }
        extents.append(a.b)
        at += length
      }
      func continuation(_ block: Int) -> [UInt8] {
        var a = ByteWriter()
        a.u32le(3 << 30 | blockSize)
        a.u32le(block)
        if options.metadata { a.u16le(metaRef); a.zeros(6) }
        return a.b
      }
      let inEntry = (blockSize - adStart) / adSize
      var first: [UInt8] = []
      var rest = extents[...]
      if extents.count <= inEntry {
        first = extents.flatMap { $0 }
        rest = []
      } else {
        first = rest.prefix(inEntry - 1).flatMap { $0 } + continuation(n.aedBlocks[0])
        rest = rest.dropFirst(inEntry - 1)
      }
      let perAed = (blockSize - 24) / adSize
      for (k, block) in n.aedBlocks.enumerated() {
        let last = k == n.aedBlocks.count - 1
        let take = last ? rest.count : perAed - 1
        var list = rest.prefix(take).flatMap { $0 }
        rest = rest.dropFirst(take)
        if !last { list += continuation(n.aedBlocks[k + 1]) }
        var body = ByteWriter()
        body.u32le(k == 0 ? n.entryBlock : n.aedBlocks[k - 1]); body.u32le(list.count)
        putMeta(block, descriptor(258, version: version, location: block, body: body.b + list))
      }
      putMeta(n.entryBlock, entry(location: n.entryBlock, version: version, extended: extended, type: 5, size: n.size,
                                  adType: options.metadata ? 1 : 0, ads: first, unique: n.uniqueId, links: 1))
    }
    return FileManager.default.createFile(atPath: output.path, contents: Data(image))
  }

  // MARK: Directories

  private static func fidLength(_ nameBytes: Int) -> Int { (38 + nameBytes + 3) & ~3 }

  private static func directoryBytes(_ n: Node) -> Int {
    fidLength(0) + n.children.reduce(0) { $0 + fidLength(1 + $1.name.utf8.count) }
  }

  private static func directoryData(_ n: Node, version: Int, ref: Int) -> [UInt8] {
    var out: [UInt8] = []
    func fid(_ characteristics: Int, _ name: [UInt8], _ icb: Int, unique: Int) {
      var body = ByteWriter()
      body.u16le(1); body.u8(characteristics); body.u8(name.count)
      body.u32le(blockSize); body.u32le(icb); body.u16le(ref)
      body.u16le(0); body.u32le(unique) // implementation use: flags, unique id
      body.u16le(0)
      body.b += name
      let total = fidLength(name.count)
      body.zeros(total - 16 - body.count)
      out += descriptor(257, version: version, location: n.dataBlocks[out.count / blockSize], body: body.b)
    }
    fid(0x0A, [], n.parent?.entryBlock ?? n.entryBlock, unique: n.parent?.uniqueId ?? 0)
    for c in n.children { fid(c.isDirectory ? 0x02 : 0, [8] + Array(c.name.utf8), c.entryBlock, unique: c.uniqueId) }
    return out
  }

  // MARK: Descriptors

  /// A tag plus [body], with checksum and CRC.
  static func descriptor(_ id: Int, version: Int, location: Int, body: [UInt8]) -> [UInt8] {
    var w = ByteWriter()
    w.u16le(id); w.u16le(version); w.u8(0); w.u8(0); w.u16le(1)
    var crc = 0
    for byte in body {
      crc ^= Int(byte) << 8
      for _ in 0..<8 { crc = crc & 0x8000 != 0 ? ((crc << 1) ^ 0x1021) & 0xFFFF : (crc << 1) & 0xFFFF }
    }
    w.u16le(crc); w.u16le(body.count); w.u32le(location)
    var sum = 0
    for i in 0..<16 where i != 4 { sum += Int(w.b[i]) }
    w.b[4] = UInt8(sum & 0xFF)
    return w.b + body
  }

  private static func charspec() -> [UInt8] {
    var w = ByteWriter()
    w.u8(0); w.text("OSTA Compressed Unicode", 63)
    return w.b
  }

  private static func dstring(_ s: String, _ n: Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: n)
    let bytes = [8] + Array(s.utf8.prefix(n - 2))
    out.replaceSubrange(0..<bytes.count, with: bytes)
    out[n - 1] = UInt8(bytes.count)
    return out
  }

  private static func regid(_ id: String, suffix: [UInt8] = []) -> [UInt8] {
    var w = ByteWriter()
    w.u8(0); w.text(id, 23)
    w.b += suffix + [UInt8](repeating: 0, count: 8 - suffix.count)
    return w.b
  }

  private static func domain(_ revision: Int) -> [UInt8] { regid("*OSTA UDF Compliant", suffix: [UInt8(revision & 0xFF), UInt8(revision >> 8), 0]) }
  private static func implementation() -> [UInt8] { regid("*Dovo test image") }

  private static func timestamp() -> [UInt8] {
    var w = ByteWriter()
    w.u16le(0x1000); w.u16le(2026); w.u8(1); w.u8(1); w.u8(12); w.u8(0); w.u8(0); w.u8(0); w.u8(0); w.u8(0)
    return w.b
  }

  private static func anchor(_ sector: Int, version: Int) -> [UInt8] {
    var w = ByteWriter()
    w.u32le(16 * blockSize); w.u32le(32); w.u32le(16 * blockSize); w.u32le(48)
    return descriptor(2, version: version, location: sector, body: w.b)
  }

  private static func primaryVolume(_ sector: Int, version: Int) -> [UInt8] {
    var w = ByteWriter()
    w.u32le(1); w.u32le(0)
    w.b += dstring("DOVO_TEST", 32)
    w.u16le(1); w.u16le(1); w.u16le(2); w.u16le(3); w.u32le(1); w.u32le(1)
    w.b += dstring("0000DOVO DOVO_TEST", 128)
    w.b += charspec() + charspec()
    w.zeros(16)
    w.b += regid("*Dovo test image")
    w.b += timestamp()
    w.b += implementation()
    w.zeros(64)
    w.u32le(0); w.u16le(0); w.zeros(22)
    return descriptor(1, version: version, location: sector, body: w.b)
  }

  private static func implementationUse(_ sector: Int, version: Int, revision: Int) -> [UInt8] {
    var w = ByteWriter()
    w.u32le(2)
    w.b += regid("*UDF LV Info", suffix: [UInt8(revision & 0xFF), UInt8(revision >> 8), 0])
    w.b += charspec()
    w.b += dstring("DOVO_TEST", 128)
    w.zeros(36 * 3)
    w.b += implementation()
    w.zeros(128)
    return descriptor(4, version: version, location: sector, body: w.b)
  }

  private static func partitionDescriptor(_ sector: Int, version: Int, length: Int, metadata: Bool) -> [UInt8] {
    var w = ByteWriter()
    w.u32le(3); w.u16le(1); w.u16le(0)
    w.b += regid(metadata ? "+NSR03" : "+NSR02")
    w.zeros(128)
    w.u32le(1); w.u32le(partitionStart); w.u32le(length)
    w.b += implementation()
    w.zeros(128 + 156)
    return descriptor(5, version: version, location: sector, body: w.b)
  }

  private static func logicalVolume(_ sector: Int, version: Int, revision: Int, metadata: Bool, metaRef: Int, metaFile: Int, mirror: Int) -> [UInt8] {
    var maps = ByteWriter()
    maps.u8(1); maps.u8(6); maps.u16le(1); maps.u16le(0)
    if metadata {
      maps.u8(2); maps.u8(64); maps.u16le(0)
      maps.b += regid("*UDF Metadata Partition", suffix: [UInt8(revision & 0xFF), UInt8(revision >> 8), 0])
      maps.u16le(1); maps.u16le(0); maps.u32le(metaFile); maps.u32le(mirror); maps.u32le(0xFFFF_FFFF)
      maps.u32le(32); maps.u16le(1); maps.u8(0); maps.zeros(5)
    }
    var w = ByteWriter()
    w.u32le(4)
    w.b += charspec()
    w.b += dstring("DOVO_TEST", 128)
    w.u32le(blockSize)
    w.b += domain(revision)
    // The file set descriptor (long_ad).
    w.u32le(blockSize); w.u32le(0); w.u16le(metaRef); w.zeros(6)
    w.u32le(maps.count); w.u32le(metadata ? 2 : 1)
    w.b += implementation()
    w.zeros(128)
    w.u32le(2 * blockSize); w.u32le(64)
    w.b += maps.b
    return descriptor(6, version: version, location: sector, body: w.b)
  }

  private static func unallocated(_ sector: Int, version: Int) -> [UInt8] {
    var w = ByteWriter()
    w.u32le(5); w.u32le(0)
    return descriptor(7, version: version, location: sector, body: w.b)
  }

  private static func integrity(_ sector: Int, version: Int, revision: Int, partitions: Int, sizes: [Int], files: Int, dirs: Int, next: Int) -> [UInt8] {
    var w = ByteWriter()
    w.b += timestamp()
    w.u32le(1); w.zeros(8)
    w.u32le(next); w.u32le(0); w.zeros(24)
    w.u32le(partitions); w.u32le(46)
    for _ in 0..<partitions { w.u32le(0) }
    for s in sizes { w.u32le(s) }
    w.b += implementation()
    w.u32le(files); w.u32le(dirs); w.u16le(revision); w.u16le(revision); w.u16le(revision)
    return descriptor(9, version: version, location: sector, body: w.b)
  }

  private static func fileSet(location: Int, version: Int, revision: Int, root: Int, ref: Int) -> [UInt8] {
    var w = ByteWriter()
    w.b += timestamp()
    w.u16le(3); w.u16le(3); w.u32le(1); w.u32le(1); w.u32le(0); w.u32le(0)
    w.b += charspec()
    w.b += dstring("DOVO_TEST", 128)
    w.b += charspec()
    w.b += dstring("DOVO_TEST", 32)
    w.zeros(64)
    w.u32le(blockSize); w.u32le(root); w.u16le(ref); w.zeros(6)
    w.b += domain(revision)
    w.zeros(16 + 16 + 32)
    return descriptor(256, version: version, location: location, body: w.b)
  }

  /// A file entry (or extended file entry) at [location] with allocation descriptors [ads].
  private static func entry(location: Int, version: Int, extended: Bool, type: Int, size: Int, adType: Int, ads: [UInt8],
                            unique: Int, links: Int) -> [UInt8] {
    var w = ByteWriter()
    // ICB tag: strategy 4, one entry.
    w.u32le(0); w.u16le(4); w.u16le(0); w.u16le(1); w.u8(0); w.u8(type); w.zeros(6); w.u16le(adType)
    w.u32le(0xFFFF_FFFF); w.u32le(0xFFFF_FFFF); w.u32le(type == 4 ? 0x14A5 : 0x1084)
    w.u16le(links); w.u8(0); w.u8(0); w.u32le(0)
    w.u32le(size); w.u32le(0)
    let blocks = adType == 3 ? 0 : (size + blockSize - 1) / blockSize
    if extended { w.u32le(size); w.u32le(0) }
    w.u32le(blocks); w.u32le(0)
    w.b += timestamp() + timestamp()
    if extended { w.b += timestamp() }
    w.b += timestamp()
    w.u32le(1)
    if extended { w.u32le(0) }
    w.zeros(16)
    if extended { w.zeros(16) }
    w.b += implementation()
    w.u32le(unique); w.u32le(0)
    w.u32le(0); w.u32le(ads.count)
    w.b += ads
    return descriptor(extended ? 266 : 261, version: version, location: location, body: w.b)
  }
}

extension ByteWriter {
  mutating func u16le(_ v: Int) { u8(v); u8(v >> 8) }
  mutating func u32le(_ v: Int) { u16le(v & 0xFFFF); u16le(v >> 16) }
}
