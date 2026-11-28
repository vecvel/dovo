// OWNER: SHR-09
//
// Share on Wi-Fi's "Download all" for browsers (docs/v1.2/player/ENGINE_TODO.md §3B): the share's
// files as one zip, streamed by the server as it reads them. Entries are stored (no compression:
// photos and videos are compressed already), with UTF-8 names and zip64 records wherever a size or
// an offset passes 4 GiB, so a set of any size opens in every unzip tool.
//
// The whole layout is known before a byte is sent (every size comes from the file system), so the
// response has a Content-Length and serves byte ranges: a browser resumes a dropped download where
// it stopped. Each entry's CRC-32 sits in its local header, so it is computed (dovo_crc32, the
// arm64 CRC instructions) just before that header goes out and kept for the central directory and
// for later requests. Nothing is logged (rule 30).

import Foundation
#if canImport(DovoMediaEngineKernels)
import DovoMediaEngineKernels
#endif

final class NativeShareZip {
  /// One file in the archive.
  struct Entry {
    let url: URL
    /// The name in the archive (unique, UTF-8).
    let name: Data
    let size: UInt64
    let dosTime: UInt16
    let dosDate: UInt16
    /// Where its local header starts.
    let offset: UInt64

    /// The local header carries 64-bit sizes.
    var bigSize: Bool { size >= 0xFFFF_FFFF }
    var bigOffset: Bool { offset >= 0xFFFF_FFFF }
    var headerLength: UInt64 { 30 + UInt64(name.count) + (bigSize ? 20 : 0) }
    var centralLength: UInt64 {
      let fields = (bigSize ? 2 : 0) + (bigOffset ? 1 : 0)
      return 46 + UInt64(name.count) + (fields > 0 ? 4 + UInt64(fields) * 8 : 0)
    }
  }

  private enum Part {
    case header(Int)
    case data(Int)
    case directory
  }

  let entries: [Entry]
  /// The archive's size in bytes.
  let length: UInt64
  /// A validator for If-Range: changes when any file changes.
  let etag: String
  private let directoryOffset: UInt64
  private let directoryLength: UInt64
  private let parts: [(start: UInt64, length: UInt64, part: Part)]
  private var crcs: [UInt32?]
  private let lock = NSLock()

  /// The archive of [files] (each with the name it should have); files that can't be read are
  /// left out.
  init(files: [(url: URL, name: String)]) {
    var entries: [Entry] = []
    var used = Set<String>()
    var offset: UInt64 = 0
    var tag = Hasher()
    for file in files {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.url.path),
            let size = (attributes[.size] as? NSNumber)?.uint64Value else { continue }
      let modified = attributes[.modificationDate] as? Date ?? Date()
      let name = Self.unique(Self.clean(file.name), in: &used)
      let (time, date) = Self.dos(modified)
      let entry = Entry(url: file.url, name: Data(name.utf8), size: size, dosTime: time, dosDate: date, offset: offset)
      entries.append(entry)
      offset += entry.headerLength + size
      tag.combine(name)
      tag.combine(size)
      tag.combine(modified.timeIntervalSince1970)
    }
    self.entries = entries
    directoryOffset = offset
    var directory: UInt64 = entries.reduce(0) { $0 + $1.centralLength }
    let big = entries.count >= 0xFFFF || offset >= 0xFFFF_FFFF || directory >= 0xFFFF_FFFF
    directory += (big ? 56 + 20 : 0) + 22
    directoryLength = directory
    length = offset + directory
    var parts: [(UInt64, UInt64, Part)] = []
    for (i, entry) in entries.enumerated() {
      parts.append((entry.offset, entry.headerLength, .header(i)))
      parts.append((entry.offset + entry.headerLength, entry.size, .data(i)))
    }
    parts.append((offset, directory, .directory))
    self.parts = parts
    crcs = Array(repeating: nil, count: entries.count)
    etag = "\"z\(String(UInt64(bitPattern: Int64(tag.finalize())), radix: 16))-\(String(length, radix: 16))\""
  }

  // MARK: - Reading

  /// Reads the archive from [from] through [to] (inclusive) in pieces of at most [chunk] bytes:
  /// each call of the returned closure gives the next piece, nil at the end or when a file can't
  /// be read. Call it from one thread at a time.
  func reader(from: UInt64, to: UInt64, chunk: Int) -> () -> Data? {
    var cursor = from
    var open: (index: Int, handle: FileHandle)?
    var slot = 0
    return { [self] in
      // The part under the cursor (parts are contiguous; empty files have empty data parts).
      while slot < parts.count && cursor >= parts[slot].start + parts[slot].length { slot += 1 }
      guard cursor <= to, slot < parts.count else {
        try? open?.handle.close()
        open = nil
        return nil
      }
      let (start, partLength, part) = parts[slot]
      let within = cursor - start
      let wanted = Int(min(UInt64(chunk), partLength - within, to - cursor + 1))
      var piece: Data?
      switch part {
      case .header(let i):
        piece = header(i).map { $0.subdata(in: Int(within)..<(Int(within) + wanted)) }
      case .directory:
        piece = directory().map { $0.subdata(in: Int(within)..<(Int(within) + wanted)) }
      case .data(let i):
        if open?.index != i {
          try? open?.handle.close()
          open = (try? FileHandle(forReadingFrom: entries[i].url)).map { (i, $0) }
        }
        if let handle = open?.handle {
          try? handle.seek(toOffset: within)
          piece = try? handle.read(upToCount: wanted)
        }
      }
      guard let piece, piece.count == wanted else {
        try? open?.handle.close()
        open = nil
        return nil
      }
      cursor += UInt64(wanted)
      return piece
    }
  }

  // MARK: - Records

  /// Entry [i]'s CRC-32 (read from its file once, then kept); nil when the file can't be read.
  func crc(_ i: Int) -> UInt32? {
    lock.lock()
    if let known = crcs[i] {
      lock.unlock()
      return known
    }
    lock.unlock()
    guard let handle = try? FileHandle(forReadingFrom: entries[i].url) else { return nil }
    defer { try? handle.close() }
    var crc: UInt32 = 0
    var total: UInt64 = 0
    while true {
      let block = autoreleasepool { (try? handle.read(upToCount: 1 << 20)) ?? nil }
      guard let block, !block.isEmpty else { break }
      crc = block.withUnsafeBytes { dovo_crc32(crc, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
      total += UInt64(block.count)
    }
    guard total == entries[i].size else { return nil }
    lock.lock()
    crcs[i] = crc
    lock.unlock()
    return crc
  }

  private func header(_ i: Int) -> Data? {
    guard let crc = crc(i) else { return nil }
    let e = entries[i]
    var d = Data(capacity: Int(e.headerLength))
    d.le32(0x0403_4B50)
    d.le16(e.bigSize ? 45 : 20)
    d.le16(0x0800) // UTF-8 names
    d.le16(0) // stored
    d.le16(e.dosTime)
    d.le16(e.dosDate)
    d.le32(crc)
    d.le32(e.bigSize ? 0xFFFF_FFFF : UInt32(e.size))
    d.le32(e.bigSize ? 0xFFFF_FFFF : UInt32(e.size))
    d.le16(UInt16(e.name.count))
    d.le16(e.bigSize ? 20 : 0)
    d.append(e.name)
    if e.bigSize {
      d.le16(0x0001)
      d.le16(16)
      d.le64(e.size)
      d.le64(e.size)
    }
    return d
  }

  private func directory() -> Data? {
    var d = Data(capacity: Int(directoryLength))
    for (i, e) in entries.enumerated() {
      guard let crc = crc(i) else { return nil }
      let fields = (e.bigSize ? 2 : 0) + (e.bigOffset ? 1 : 0)
      d.le32(0x0201_4B50)
      d.le16(0x0300 | 45) // made on Unix, zip 4.5
      d.le16(e.bigSize || e.bigOffset ? 45 : 20)
      d.le16(0x0800)
      d.le16(0)
      d.le16(e.dosTime)
      d.le16(e.dosDate)
      d.le32(crc)
      d.le32(e.bigSize ? 0xFFFF_FFFF : UInt32(e.size))
      d.le32(e.bigSize ? 0xFFFF_FFFF : UInt32(e.size))
      d.le16(UInt16(e.name.count))
      d.le16(fields > 0 ? UInt16(4 + fields * 8) : 0)
      d.le16(0) // comment
      d.le16(0) // disk
      d.le16(0) // internal attributes
      d.le32(0o100644 << 16) // a plain file, rw-r--r--
      d.le32(e.bigOffset ? 0xFFFF_FFFF : UInt32(e.offset))
      d.append(e.name)
      if fields > 0 {
        d.le16(0x0001)
        d.le16(UInt16(fields * 8))
        if e.bigSize {
          d.le64(e.size)
          d.le64(e.size)
        }
        if e.bigOffset { d.le64(e.offset) }
      }
    }
    let size = UInt64(d.count)
    let count = UInt64(entries.count)
    let big = count >= 0xFFFF || directoryOffset >= 0xFFFF_FFFF || size >= 0xFFFF_FFFF
    if big {
      let record = directoryOffset + size
      d.le32(0x0606_4B50)
      d.le64(44)
      d.le16(0x0300 | 45)
      d.le16(45)
      d.le32(0)
      d.le32(0)
      d.le64(count)
      d.le64(count)
      d.le64(size)
      d.le64(directoryOffset)
      d.le32(0x0706_4B50)
      d.le32(0)
      d.le64(record)
      d.le32(1)
    }
    d.le32(0x0605_4B50)
    d.le16(0)
    d.le16(0)
    d.le16(big ? 0xFFFF : UInt16(count))
    d.le16(big ? 0xFFFF : UInt16(count))
    d.le32(big ? 0xFFFF_FFFF : UInt32(size))
    d.le32(big ? 0xFFFF_FFFF : UInt32(directoryOffset))
    d.le16(0)
    return d.count == Int(directoryLength) ? d : nil
  }

  // MARK: - Names and dates

  /// [name] without path separators or control characters ("file" when nothing is left).
  static func clean(_ name: String) -> String {
    let kept = name.unicodeScalars.map { scalar -> String in
      scalar.value < 0x20 || scalar == "/" || scalar == "\\" || scalar == ":" ? "_" : String(scalar)
    }.joined().trimmingCharacters(in: .whitespaces)
    let trimmed = String(kept.drop(while: { $0 == "." }))
    return trimmed.isEmpty ? "file" : String(trimmed.prefix(200))
  }

  /// [name], or "name (2).ext", "name (3).ext"… when an earlier entry has it (case-insensitively).
  static func unique(_ name: String, in used: inout Set<String>) -> String {
    if used.insert(name.lowercased()).inserted { return name }
    let ext = (name as NSString).pathExtension
    let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
    var n = 2
    while true {
      let candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
      if used.insert(candidate.lowercased()).inserted { return candidate }
      n += 1
    }
  }

  /// [date] in MS-DOS time and date fields (local time, 2-second steps, 1980…2107).
  static func dos(_ date: Date) -> (UInt16, UInt16) {
    let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    let year = min(max((c.year ?? 1980) - 1980, 0), 127)
    let time = UInt16((c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2)
    let day = UInt16(year << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
    return (time, day)
  }
}

private extension Data {
  mutating func le16(_ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
  mutating func le32(_ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
  mutating func le64(_ v: UInt64) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
}
