// OWNER: NAT-02
//
// Where the native engine's readers get their bytes (docs/v1.2/player/NATIVE_ENGINE.md, foundation):
// a local file through pread, or an http(s) link through range requests. Both read by offset and
// keep a small cache, so the many tiny EBML reads cost nothing and seeking jumps straight to the
// bytes it needs. Reads are synchronous; they run on a reader's own queue, never on the main thread.
// Nothing is logged, least of all a path or a URL (rule 30).

import Foundation

/// Bytes by offset.
protocol MediaByteSource: AnyObject {
  /// The total length in bytes.
  var size: Int64 { get }

  /// [count] bytes at [offset], or nil past the end or on a read error.
  func read(_ offset: Int64, _ count: Int) -> Data?
}

enum ByteSources {
  /// A source for a `file://` or http(s) URL, or nil when it can't be opened.
  static func open(_ url: URL) -> MediaByteSource? {
    if url.isFileURL { return FileByteSource(url: url) }
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
    return HttpByteSource(url: url)
  }
}

/// A local file read by offset, with a read-ahead window.
final class FileByteSource: MediaByteSource {
  let size: Int64
  private let fd: Int32
  private var window = Data()
  private var windowStart: Int64 = 0
  private static let windowSize = 512 * 1024

  init?(url: URL) {
    let fd = Darwin.open(url.path, O_RDONLY)
    guard fd >= 0 else { return nil }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      Darwin.close(fd)
      return nil
    }
    self.fd = fd
    size = Int64(info.st_size)
  }

  deinit { Darwin.close(fd) }

  func read(_ offset: Int64, _ count: Int) -> Data? {
    guard count >= 0, offset >= 0, offset + Int64(count) <= size else { return nil }
    if count == 0 { return Data() }
    if offset >= windowStart, offset + Int64(count) <= windowStart + Int64(window.count) {
      let start = Int(offset - windowStart)
      return window.subdata(in: start..<(start + count))
    }
    if count > Self.windowSize / 2 { return readDirect(offset, count) }
    guard let fresh = readDirect(offset, Int(min(Int64(Self.windowSize), size - offset))) else { return nil }
    window = fresh
    windowStart = offset
    return window.subdata(in: 0..<count)
  }

  private func readDirect(_ offset: Int64, _ count: Int) -> Data? {
    var data = Data(count: count)
    var done = 0
    let ok = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
      guard let base = buffer.baseAddress else { return false }
      while done < count {
        let n = pread(fd, base + done, count - done, off_t(offset + Int64(done)))
        if n <= 0 { return false }
        done += n
      }
      return true
    }
    return ok ? data : nil
  }
}

