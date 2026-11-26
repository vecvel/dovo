// Where a disc's files come from (docs/v1.2/player/NATIVE_ENGINE.md, "Blu-ray and DVD discs"): a
// folder copied from a disc (the disc root, its BDMV or VIDEO_TS folder) or a disc image read
// through its UDF file system (DiscUdf). Either way a file on the disc is a MediaByteSource, so the
// stream readers read an `.m2ts` or `.VOB` inside an image in place, seeking included, and nothing
// is ever extracted.
//
// Names on a disc are matched without regard to case: copies made on FAT or by other tools often
// change it. Nothing is logged (rule 30).

import Foundation

/// One name in a disc directory.
struct DiscEntry {
  let name: String
  let isDirectory: Bool
  let size: Int64
}

/// A disc's files by path ("BDMV/PLAYLIST/00000.mpls", "/" separated, from the disc root).
protocol DiscFileSystem: AnyObject {
  /// The entries of a directory ("" is the root), or nil when there is none.
  func entries(_ directory: String) -> [DiscEntry]?
  /// A file's bytes, opened anew for each caller (each reader gets its own source).
  func open(_ path: String) -> MediaByteSource?
  /// The disc's size in bytes (the image, or the files of a folder that matter).
  var totalBytes: Int64 { get }
}

extension DiscFileSystem {
  /// The entry [name] in [directory] (any case).
  func entry(_ directory: String, _ name: String) -> DiscEntry? {
    let wanted = name.lowercased()
    return entries(directory)?.first { $0.name.lowercased() == wanted }
  }

  /// [path] with each component spelled as the disc spells it, or nil when it doesn't exist.
  func resolve(_ path: String) -> String? {
    var resolved = ""
    for part in path.split(separator: "/") {
      guard let e = entry(resolved, String(part)) else { return nil }
      resolved = resolved.isEmpty ? e.name : resolved + "/" + e.name
    }
    return resolved
  }

  func exists(_ path: String) -> Bool { resolve(path) != nil }

  /// A small file whole (index, playlist, clip information, IFO): nil past [limit] bytes.
  func contents(_ path: String, limit: Int64 = 16 << 20) -> Data? {
    guard let resolved = resolve(path), let source = open(resolved), source.size <= limit else { return nil }
    return source.read(0, Int(source.size))
  }
}

/// A disc copied into a folder.
final class FolderDiscFileSystem: DiscFileSystem {
  let root: URL
  private let lock = NSLock()
  private var listed: [String: [DiscEntry]] = [:]

  init(root: URL) { self.root = root }

  func entries(_ directory: String) -> [DiscEntry]? {
    lock.lock()
    defer { lock.unlock() }
    if let hit = listed[directory] { return hit }
    let url = directory.isEmpty ? root : root.appendingPathComponent(directory, isDirectory: true)
    let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
    guard let urls = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys) else { return nil }
    let made = urls.map { u -> DiscEntry in
      let values = try? u.resourceValues(forKeys: Set(keys))
      return DiscEntry(name: u.lastPathComponent, isDirectory: values?.isDirectory ?? false, size: Int64(values?.fileSize ?? 0))
    }
    listed[directory] = made
    return made
  }

  func open(_ path: String) -> MediaByteSource? {
    guard let resolved = resolve(path) else { return nil }
    return FileByteSource(url: root.appendingPathComponent(resolved))
  }

  var totalBytes: Int64 {
    // The streams are what counts (a folder may hold other things next to the disc).
    func sum(_ dir: String) -> Int64 { entries(dir)?.reduce(0) { $0 + ($1.isDirectory ? 0 : $1.size) } ?? 0 }
    if let stream = resolve("BDMV/STREAM") { return sum(stream) }
    if let video = resolve("VIDEO_TS") { return sum(video) }
    return 0
  }
}

/// Part of another source: the extents of a file inside a disc image, in file order. An extent
/// without a place in the image (allocated but not recorded) reads as zeros.
final class ExtentByteSource: MediaByteSource {
  struct Extent {
    /// Where the extent starts in the image, or nil for an unrecorded extent.
    let offset: Int64?
    let length: Int64
  }

  let size: Int64
  private let base: MediaByteSource
  private let extents: [Extent]
  /// Each extent's start in the file.
  private let starts: [Int64]

  init(base: MediaByteSource, extents: [Extent], size: Int64? = nil) {
    self.base = base
    self.extents = extents
    var starts: [Int64] = []
    var at: Int64 = 0
    for e in extents {
      starts.append(at)
      at += e.length
    }
    self.starts = starts
    self.size = min(size ?? at, at)
  }

  func read(_ offset: Int64, _ count: Int) -> Data? {
    guard count >= 0, offset >= 0, offset + Int64(count) <= size else { return nil }
    if count == 0 { return Data() }
    // The extent holding [offset]: the last one starting at or before it.
    var lo = 0, hi = starts.count - 1
    while lo < hi {
      let mid = (lo + hi + 1) / 2
      if starts[mid] <= offset { lo = mid } else { hi = mid - 1 }
    }
    var out = Data()
    var at = offset
    var left = Int64(count)
    var i = lo
    while left > 0, i < extents.count {
      let e = extents[i]
      let inside = at - starts[i]
      let take = min(left, e.length - inside)
      if take > 0 {
        if let place = e.offset {
          guard let part = base.read(place + inside, Int(take)) else { return nil }
          if left == Int64(count), take == left { return part }
          out.append(part)
        } else {
          out.append(Data(count: Int(take)))
        }
        at += take
        left -= take
      }
      i += 1
    }
    return left == 0 ? out : nil
  }
}

/// Several sources end to end (a DVD title set's VOB files, which split one program stream).
final class ConcatByteSource: MediaByteSource {
  let size: Int64
  private let parts: [MediaByteSource]
  private let starts: [Int64]

  init(_ parts: [MediaByteSource]) {
    self.parts = parts
    var starts: [Int64] = []
    var at: Int64 = 0
    for p in parts {
      starts.append(at)
      at += p.size
    }
    self.starts = starts
    size = at
  }

  func read(_ offset: Int64, _ count: Int) -> Data? {
    guard count >= 0, offset >= 0, offset + Int64(count) <= size else { return nil }
    if count == 0 { return Data() }
    var out = Data()
    var at = offset
    var left = Int64(count)
    var i = (starts.lastIndex { $0 <= offset }) ?? 0
    while left > 0, i < parts.count {
      let inside = at - starts[i]
      let take = min(left, parts[i].size - inside)
      if take > 0 {
        guard let part = parts[i].read(inside, Int(take)) else { return nil }
        if left == Int64(count), take == left { return part }
        out.append(part)
        at += take
        left -= take
      }
      i += 1
    }
    return left == 0 ? out : nil
  }
}

/// A disc a URL points at.
struct DiscLocation {
  enum Kind { case bluRay, dvd }
  let kind: Kind
  let files: DiscFileSystem
  /// The disc's own place, for caching what was read from it.
  let key: String

  /// The extensions that open as a disc: an image, a Blu-ray `index.bdmv`, a DVD `VIDEO_TS.IFO`.
  static let extensions: Set<String> = ["iso", "bdmv", "ifo"]

  /// Whether [url] may be a disc, without reading it (an image or `index.bdmv` by extension, or a
  /// local folder).
  static func isCandidate(_ url: URL) -> Bool {
    if extensions.contains(url.pathExtension.lowercased()) { return url.isFileURL || isLink(url) }
    guard url.isFileURL else { return false }
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
  }

  private static func isLink(_ url: URL) -> Bool {
    let scheme = url.scheme?.lowercased()
    return (scheme == "http" || scheme == "https") && url.pathExtension.lowercased() == "iso"
  }

  /// The disc at [url]: an image (`.iso`), a disc root folder, its BDMV or VIDEO_TS folder, a
  /// Blu-ray `index.bdmv` or a DVD `VIDEO_TS.IFO`; nil when [url] is none of these.
  static func find(_ url: URL) -> DiscLocation? {
    let ext = url.pathExtension.lowercased()
    if ext == "iso" {
      guard let image = DiscUdf.open(url) else { return nil }
      return locate(image, key: url.absoluteString)
    }
    guard url.isFileURL else { return nil }
    if ext == "bdmv" {
      // BDMV/index.bdmv (or MovieObject.bdmv): the disc root is the BDMV folder's parent.
      let root = url.deletingLastPathComponent().deletingLastPathComponent()
      let files = FolderDiscFileSystem(root: root)
      return files.exists("BDMV/index.bdmv") ? DiscLocation(kind: .bluRay, files: files, key: root.path) : nil
    }
    if ext == "ifo" {
      // VIDEO_TS/VIDEO_TS.IFO: the disc root is the VIDEO_TS folder's parent.
      guard url.lastPathComponent.uppercased() == "VIDEO_TS.IFO" else { return nil }
      let root = url.deletingLastPathComponent().deletingLastPathComponent()
      return locate(FolderDiscFileSystem(root: root), key: root.path)
    }
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else { return nil }
    let name = url.lastPathComponent.uppercased()
    if name == "BDMV" || name == "VIDEO_TS" {
      let parent = url.deletingLastPathComponent()
      if let found = locate(FolderDiscFileSystem(root: parent), key: parent.path) { return found }
    }
    return locate(FolderDiscFileSystem(root: url), key: url.path)
  }

  /// What kind of disc [files] holds at its root.
  private static func locate(_ files: DiscFileSystem, key: String) -> DiscLocation? {
    if files.exists("BDMV/index.bdmv") { return DiscLocation(kind: .bluRay, files: files, key: key) }
    if files.exists("VIDEO_TS/VIDEO_TS.IFO") || (files.entries(files.resolve("VIDEO_TS") ?? "-") ?? []).contains(where: {
      $0.name.uppercased().hasSuffix(".VOB")
    }) {
      return DiscLocation(kind: .dvd, files: files, key: key)
    }
    return nil
  }
}

/// Why a disc doesn't open.
public enum DiscError: Error, Equatable {
  /// AACS / BD+ or CSS protected content: never played, never worked around.
  case encrypted
  /// No title worth playing (every playlist shorter than a minute, or none readable).
  case noTitle

  /// The message the player shows (no path in it).
  public var message: String {
    switch self {
    case .encrypted: return "encrypted disc"
    case .noTitle: return "no playable title on the disc"
    }
  }
}
