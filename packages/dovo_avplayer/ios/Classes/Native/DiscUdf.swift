// Disc images read through their UDF file system (ECMA-167 with the OSTA UDF profile), our own
// reader (docs/v1.2/player/NATIVE_ENGINE.md, "Blu-ray and DVD discs"). Blu-ray images are UDF 2.50
// or 2.60, whose directories and file entries live in a metadata partition (a file on the physical
// partition that holds every ICB and directory); DVD images are UDF 1.02 with one physical
// partition. Only what playback needs is read:
//
// - The anchor volume descriptor pointer (sector 256, else the last sector or 256 before it) names
//   the volume descriptor sequence: the partition descriptors (where each partition starts) and
//   the logical volume descriptor (block size, partition maps, where the file set descriptor is).
// - Partition maps: type 1 (physical) and type 2 "metadata" (its metadata file's allocation
//   descriptors map metadata blocks to physical ones; the mirror copy is used when the main one
//   can't be read). A sparable map reads as physical (pressed discs have nothing spared); a
//   virtual (VAT) map, used only by discs written incrementally, isn't read.
// - The file set descriptor names the root directory; directories are file identifier descriptors
//   read lazily, one directory at a time, on request.
// - File entries and extended file entries; short, long and extended allocation descriptors with
//   continuation extents; data embedded in the entry. Unrecorded extents read as zeros.
//
// A file is a MediaByteSource over its extents in the image (ExtentByteSource): nothing is
// extracted. Every tag is checked (identifier, checksum, location). Nothing is logged (rule 30).

import Foundation

final class DiscUdf: DiscFileSystem {
  /// A logical block address: a block in one of the partition maps.
  struct Address: Hashable {
    let block: Int64
    let partition: Int
  }

  private enum Partition {
    /// Blocks counted from [start] (a sector of the image).
    case physical(start: Int64)
    /// Blocks of the metadata file, which lies on the physical map [physical].
    case metadata(physical: Int, file: [ExtentByteSource.Extent], size: Int64)
  }

  /// A file or directory as its file entry describes it.
  private struct Entry {
    let isDirectory: Bool
    let size: Int64
    /// The data's extents in the image; nil when it is embedded ([embedded]).
    let extents: [ExtentByteSource.Extent]
    let embedded: Data?
  }

  private struct Node {
    let name: String
    let isDirectory: Bool
    let icb: Address
  }

  let totalBytes: Int64
  private let makeSource: () -> MediaByteSource?
  private let source: MediaByteSource
  private let blockSize: Int64
  private var partitions: [Partition] = []
  private var rootIcb = Address(block: 0, partition: 0)
  private let lock = NSLock()
  private var directories: [String: [(Node, DiscEntry)]] = [:]
  private var files: [String: Entry] = [:]

  private static let sector: Int64 = 2048

  /// The image at [url] (a file or an http(s) link), or nil when it holds no UDF volume the
  /// reader knows.
  static func open(_ url: URL) -> DiscUdf? {
    let make: () -> MediaByteSource? = { ByteSources.open(url) }
    guard let source = make() else { return nil }
    return DiscUdf(source: source, makeSource: make)
  }

  /// The image in [source]; each file opened gets a new source from [makeSource] (defaults to
  /// [source] itself, for images read on one queue only).
  init?(source: MediaByteSource, makeSource: (() -> MediaByteSource?)? = nil) {
    self.source = source
    self.makeSource = makeSource ?? { source }
    totalBytes = source.size
    guard let lvd = Self.readVolume(source) else { return nil }
    blockSize = lvd.blockSize
    guard lvd.blockSize == Self.sector else { return nil }
    guard let maps = buildPartitions(lvd) else { return nil }
    partitions = maps
    // The file set descriptor names the root directory.
    guard let fsd = readTagged(lvd.fileSet, expect: 256), fsd.count >= 416 else { return nil }
    guard let root = Self.longAd(fsd, 400) else { return nil }
    rootIcb = root.address
  }

  // MARK: - Volume structure

  private struct LogicalVolume {
    let blockSize: Int64
    let fileSet: Address
    /// The raw partition maps.
    let maps: [[UInt8]]
    /// Partition number → starting sector.
    let partitionStarts: [Int: Int64]
  }

  /// The logical volume from the anchor's volume descriptor sequence (the reserve copy when the
  /// main one is damaged).
  private static func readVolume(_ source: MediaByteSource) -> LogicalVolume? {
    let sectors = source.size / sector
    for anchor in [256, sectors - 1, sectors - 257] where anchor > 0 && anchor < sectors {
      guard let avdp = sectorData(source, anchor), tagOk(avdp, id: 2, location: anchor) else { continue }
      let main = (length: Int64(Bytes.u32le(avdp, 16)), location: Int64(Bytes.u32le(avdp, 20)))
      let reserve = (length: Int64(Bytes.u32le(avdp, 24)), location: Int64(Bytes.u32le(avdp, 28)))
      for sequence in [main, reserve] {
        if let lv = readSequence(source, start: sequence.location, length: sequence.length) { return lv }
      }
    }
    return nil
  }

  private static func readSequence(_ source: MediaByteSource, start: Int64, length: Int64) -> LogicalVolume? {
    var starts: [Int: Int64] = [:]
    var lvd: [UInt8]?
    var at = start
    var end = start + max(1, length / sector)
    var hops = 0
    while at < end, at < start + 4096 {
      guard let d = sectorData(source, at) else { break }
      let id = Bytes.u16le(d, 0)
      guard tagOk(d, id: id, location: at) else { break }
      switch id {
      case 3: // a pointer to the sequence's continuation
        hops += 1
        guard hops < 8 else { return nil }
        at = Int64(Bytes.u32le(d, 24))
        end = at + max(1, Int64(Bytes.u32le(d, 20)) / sector)
        continue
      case 5: starts[Bytes.u16le(d, 22)] = Int64(Bytes.u32le(d, 188))
      case 6: lvd = d
      case 8: at = end
        continue
      default: break
      }
      at += 1
    }
    guard let lvd, lvd.count >= 440 else { return nil }
    let tableLength = Bytes.u32le(lvd, 264)
    let mapCount = Bytes.u32le(lvd, 268)
    guard let fileSet = longAd(lvd, 248) else { return nil }
    var maps: [[UInt8]] = []
    var i = 440
    let tableEnd = min(lvd.count, 440 + tableLength)
    while maps.count < mapCount, i + 2 <= tableEnd {
      let len = Int(lvd[i + 1])
      guard len >= 6, i + len <= tableEnd else { break }
      maps.append(Array(lvd[i..<(i + len)]))
      i += len
    }
    guard !maps.isEmpty else { return nil }
    return LogicalVolume(blockSize: Int64(Bytes.u32le(lvd, 212)), fileSet: fileSet.address, maps: maps, partitionStarts: starts)
  }

  private func buildPartitions(_ lv: LogicalVolume) -> [Partition]? {
    // Physical (and sparable) maps first: a metadata map reads its file through one of them.
    var made: [Partition?] = Array(repeating: nil, count: lv.maps.count)
    var physicalByNumber: [Int: Int] = [:]
    for (index, m) in lv.maps.enumerated() {
      switch m[0] {
      case 1 where m.count >= 6:
        guard let start = lv.partitionStarts[Bytes.u16le(m, 4)] else { return nil }
        made[index] = .physical(start: start)
        physicalByNumber[Bytes.u16le(m, 4)] = index
      case 2 where m.count >= 64:
        let identifier = String(bytes: m[5..<28].prefix { $0 != 0 }, encoding: .ascii) ?? ""
        if identifier.hasPrefix("*UDF Sparable") {
          guard let start = lv.partitionStarts[Bytes.u16le(m, 38)] else { return nil }
          made[index] = .physical(start: start)
          physicalByNumber[Bytes.u16le(m, 38)] = index
        }
      default: break
      }
    }
    partitions = made.map { $0 ?? .physical(start: 0) }
    for (index, m) in lv.maps.enumerated() where m[0] == 2 && m.count >= 64 {
      let identifier = String(bytes: m[5..<28].prefix { $0 != 0 }, encoding: .ascii) ?? ""
      if identifier.hasPrefix("*UDF Metadata") {
        let number = Bytes.u16le(m, 38)
        // The metadata map's partition number names the physical partition it lies on.
        guard let physical = physicalByNumber[number] ?? lv.partitionStarts[number].map({ start -> Int in
          partitions.append(.physical(start: start))
          return partitions.count - 1
        }) else { return nil }
        let main = Int64(Bytes.u32le(m, 40)), mirror = Int64(Bytes.u32le(m, 44))
        var file: Entry?
        for location in [main, mirror] {
          if let e = readEntry(Address(block: location, partition: physical)), e.embedded == nil { file = e; break }
        }
        guard let file else { return nil }
        made[index] = .metadata(physical: physical, file: file.extents, size: file.size)
        partitions[index] = made[index]!
      } else if made[index] == nil {
        // A virtual partition (VAT): discs written incrementally, not read here.
        return nil
      }
    }
    return partitions
  }

  // MARK: - Blocks

  private static func sectorData(_ source: MediaByteSource, _ sector: Int64) -> [UInt8]? {
    source.read(sector * Self.sector, Int(Self.sector)).map { [UInt8]($0) }
  }

  /// A descriptor tag: identifier, checksum and (when given) the location it claims.
  private static func tagOk(_ d: [UInt8], id: Int, location: Int64?) -> Bool {
    guard d.count >= 16, Bytes.u16le(d, 0) == id else { return false }
    var sum = 0
    for i in 0..<16 where i != 4 { sum += Int(d[i]) }
    guard UInt8(sum & 0xFF) == d[4] else { return false }
    if let location { return Int64(Bytes.u32le(d, 12)) == location }
    return true
  }

  /// [length] bytes of a partition from block [block] on, as extents in the image.
  private func imageExtents(_ a: Address, length: Int64) -> [ExtentByteSource.Extent]? {
    guard a.partition >= 0, a.partition < partitions.count else { return nil }
    switch partitions[a.partition] {
    case .physical(let start):
      return [ExtentByteSource.Extent(offset: (start + a.block) * blockSize, length: length)]
    case .metadata(_, let file, _):
      // The metadata file's own extents, cut to the range asked for.
      var out: [ExtentByteSource.Extent] = []
      var skip = a.block * blockSize
      var left = length
      for e in file where left > 0 {
        if skip >= e.length {
          skip -= e.length
          continue
        }
        let take = min(left, e.length - skip)
        out.append(ExtentByteSource.Extent(offset: e.offset.map { $0 + skip }, length: take))
        left -= take
        skip = 0
      }
      return left == 0 ? out : nil
    }
  }

  /// [count] bytes of a partition from block [block] on.
  private func readPartition(_ a: Address, count: Int64) -> [UInt8]? {
    guard let extents = imageExtents(a, length: count) else { return nil }
    return ExtentByteSource(base: source, extents: extents).read(0, Int(count)).map { [UInt8]($0) }
  }

  /// One block holding a descriptor with tag [expect] that names its own location.
  private func readTagged(_ a: Address, expect: Int) -> [UInt8]? {
    guard let d = readPartition(a, count: blockSize), Self.tagOk(d, id: expect, location: a.block) else { return nil }
    return d
  }

  private static func longAd(_ d: [UInt8], _ i: Int) -> (length: Int64, address: Address)? {
    guard i + 16 <= d.count else { return nil }
    return (Int64(Bytes.u32le(d, i)), Address(block: Int64(Bytes.u32le(d, i + 4)), partition: Bytes.u16le(d, i + 8)))
  }

  // MARK: - File entries

  /// The file entry (or extended file entry) at [icb], with its data's extents in the image.
  private func readEntry(_ icb: Address, depth: Int = 0) -> Entry? {
    guard depth < 4, let d = readPartition(icb, count: blockSize), d.count >= 176 else { return nil }
    let id = Bytes.u16le(d, 0)
    guard Self.tagOk(d, id: id, location: icb.block) else { return nil }
    if id == 259 { // an indirect entry: the real one is elsewhere
      guard let next = Self.longAd(d, 36) else { return nil }
      return readEntry(next.address, depth: depth + 1)
    }
    let extended = id == 266
    guard id == 261 || extended else { return nil }
    let fileType = Int(d[27])
    let flags = Bytes.u16le(d, 34)
    let size = Int64(Bytes.u32le(d, 56)) | Int64(Bytes.u32le(d, 60)) << 32
    let eaLength = Bytes.u32le(d, extended ? 208 : 168)
    let adLength = Bytes.u32le(d, extended ? 212 : 172)
    let adStart = (extended ? 216 : 176) + eaLength
    guard adStart + adLength <= d.count else { return nil }
    let area = Array(d[adStart..<(adStart + adLength)])
    let isDirectory = fileType == 4
    if flags & 7 == 3 {
      return Entry(isDirectory: isDirectory, size: min(size, Int64(area.count)), extents: [], embedded: Data(area))
    }
    guard let extents = allocation(area, type: flags & 7, icb: icb, isDirectory: isDirectory) else { return nil }
    return Entry(isDirectory: isDirectory, size: size, extents: extents, embedded: nil)
  }

  /// The extents an allocation descriptor area lists (following continuation extents).
  private func allocation(_ area: [UInt8], type: Int, icb: Address, isDirectory: Bool) -> [ExtentByteSource.Extent]? {
    var out: [ExtentByteSource.Extent] = []
    var area = area
    var hops = 0
    let step = type == 0 ? 8 : type == 1 ? 16 : 20
    guard type <= 2 else { return nil }
    var i = 0
    while i + step <= area.count {
      let raw = Bytes.u32le(area, i)
      let length = Int64(raw & 0x3FFF_FFFF)
      let kind = raw >> 30
      let address: Address
      switch type {
      case 0: address = shortAdAddress(Int64(Bytes.u32le(area, i + 4)), length: length, icb: icb, isDirectory: isDirectory)
      case 1: address = Address(block: Int64(Bytes.u32le(area, i + 4)), partition: Bytes.u16le(area, i + 8))
      default: address = Address(block: Int64(Bytes.u32le(area, i + 12)), partition: Bytes.u16le(area, i + 16))
      }
      if length == 0 { break }
      if kind == 3 {
        // The descriptors go on in an allocation extent descriptor.
        hops += 1
        guard hops < 4096, let next = readTagged(address, expect: 258) else { return nil }
        let count = Bytes.u32le(next, 20)
        guard 24 + count <= next.count else { return nil }
        area = Array(next[24..<(24 + count)])
        i = 0
        continue
      }
      if kind == 0 {
        guard let parts = imageExtents(address, length: length) else { return nil }
        out.append(contentsOf: parts)
      } else {
        out.append(ExtentByteSource.Extent(offset: nil, length: length))
      }
      i += step
    }
    return out
  }

  /// The partition a short allocation descriptor points into: the ICB's own, except that a file's
  /// data under an ICB in the metadata partition lies on the physical partition beneath it when it
  /// can't be inside the metadata file.
  private func shortAdAddress(_ block: Int64, length: Int64, icb: Address, isDirectory: Bool) -> Address {
    if !isDirectory, icb.partition < partitions.count, case .metadata(let physical, _, let size) = partitions[icb.partition],
       block * blockSize + length > size {
      return Address(block: block, partition: physical)
    }
    return Address(block: block, partition: icb.partition)
  }

  private func data(_ e: Entry) -> Data? {
    if let embedded = e.embedded { return embedded }
    return ExtentByteSource(base: source, extents: e.extents, size: e.size).read(0, Int(e.size))
  }

  // MARK: - Directories

  /// The directory at [icb]: its file identifier descriptors, without the parent and deleted ones.
  private func readDirectory(_ icb: Address) -> [Node]? {
    guard let entry = readEntry(icb), entry.isDirectory, entry.size < 64 << 20, let bytes = data(entry).map({ [UInt8]($0) }) else {
      return nil
    }
    var nodes: [Node] = []
    var i = 0
    while i + 38 <= bytes.count {
      guard Bytes.u16le(bytes, i) == 257 else { break }
      let characteristics = bytes[i + 18]
      let nameLength = Int(bytes[i + 19])
      let iuLength = Bytes.u16le(bytes, i + 36)
      let total = (38 + iuLength + nameLength + 3) & ~3
      guard i + 38 + iuLength + nameLength <= bytes.count, let ad = Self.longAd(bytes, i + 20) else { break }
      let deleted = characteristics & 0x04 != 0, parent = characteristics & 0x08 != 0
      if !deleted, !parent, nameLength > 0 {
        let start = i + 38 + iuLength
        let name = Self.name(Array(bytes[start..<(start + nameLength)]))
        if !name.isEmpty { nodes.append(Node(name: name, isDirectory: characteristics & 0x02 != 0, icb: ad.address)) }
      }
      i += total
    }
    return nodes
  }

  /// An OSTA compressed Unicode name: 8 (one byte per character) or 16 (UTF-16, big-endian).
  private static func name(_ b: [UInt8]) -> String {
    guard let id = b.first else { return "" }
    let body = b.dropFirst()
    switch id {
    case 8, 254: return String(decoding: body.map { UInt16($0) }, as: UTF16.self)
    case 16, 255:
      let units = stride(from: body.startIndex, to: body.endIndex - 1, by: 2).map { UInt16(b[$0]) << 8 | UInt16(b[$0 + 1]) }
      return String(decoding: units, as: UTF16.self)
    default: return ""
    }
  }

  /// The listing of [path] (resolved, "" the root), loading each directory on the way once.
  private func listing(_ path: String) -> [(Node, DiscEntry)]? {
    if let hit = directories[path] { return hit }
    let icb: Address
    if path.isEmpty {
      icb = rootIcb
    } else {
      let parentPath = path.split(separator: "/").dropLast().joined(separator: "/")
      let last = String(path.split(separator: "/").last ?? "")
      guard let parent = listing(parentPath), let node = parent.first(where: { $0.0.name == last })?.0, node.isDirectory else {
        return nil
      }
      icb = node.icb
    }
    guard let nodes = readDirectory(icb) else { return nil }
    let made = nodes.map { n -> (Node, DiscEntry) in
      let size = n.isDirectory ? 0 : (fileEntry(n, in: path)?.size ?? 0)
      return (n, DiscEntry(name: n.name, isDirectory: n.isDirectory, size: size))
    }
    directories[path] = made
    return made
  }

  private func fileEntry(_ n: Node, in directory: String) -> Entry? {
    let path = directory.isEmpty ? n.name : directory + "/" + n.name
    if let hit = files[path] { return hit }
    let e = readEntry(n.icb)
    files[path] = e
    return e
  }

  // MARK: - DiscFileSystem

  func entries(_ directory: String) -> [DiscEntry]? {
    lock.lock()
    defer { lock.unlock() }
    return listing(directory)?.map(\.1)
  }

  func open(_ path: String) -> MediaByteSource? {
    guard let resolved = resolve(path) else { return nil }
    lock.lock()
    let parts = resolved.split(separator: "/").map(String.init)
    let directory = parts.dropLast().joined(separator: "/")
    let entry = listing(directory)?.first { $0.0.name == parts.last }.flatMap { fileEntry($0.0, in: directory) }
    lock.unlock()
    guard let entry, !entry.isDirectory else { return nil }
    if let embedded = entry.embedded { return DataByteSource(embedded) }
    guard let base = makeSource() else { return nil }
    return ExtentByteSource(base: base, extents: entry.extents, size: entry.size)
  }
}

/// Bytes held in memory.
final class DataByteSource: MediaByteSource {
  private let data: Data
  var size: Int64 { Int64(data.count) }

  init(_ data: Data) { self.data = data }

  func read(_ offset: Int64, _ count: Int) -> Data? {
    guard count >= 0, offset >= 0, offset <= size, Int64(count) <= size - offset else { return nil }
    let start = data.startIndex + Int(offset)
    return data.subdata(in: start..<(start + count))
  }
}
