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
    guard count >= 0, offset >= 0, offset <= size, Int64(count) <= size - offset else { return nil }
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

/// An http(s) link read with range requests in 1 MB chunks: a small LRU cache, and the next chunks
/// fetched ahead in the background, so playback reads from memory while the network keeps ahead.
final class HttpByteSource: MediaByteSource {
  private(set) var size: Int64 = 0
  private let url: URL
  private let session: URLSession
  private let lock = NSLock()
  private var chunks: [Int64: Data] = [:]
  private var order: [Int64] = []
  private var inFlight: [Int64: [DispatchSemaphore]] = [:]
  private var closed = false
  private static let chunkSize: Int64 = 1 << 20
  private static let maxChunks = 32
  private static let readAhead: Int64 = 3
  private static let timeout: TimeInterval = 20

  init?(url: URL) {
    self.url = url
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = Self.timeout
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.httpMaximumConnectionsPerHost = 3
    session = URLSession(configuration: config)
    // The first chunk tells the total length (Content-Range); a server without ranges can't be read.
    guard let first = fetch(0), size > 0 else {
      session.invalidateAndCancel()
      return nil
    }
    store(0, first)
  }

  deinit { close() }

  func close() {
    lock.lock()
    closed = true
    lock.unlock()
    session.invalidateAndCancel()
  }

  func read(_ offset: Int64, _ count: Int) -> Data? {
    guard count >= 0, offset >= 0, offset <= size, Int64(count) <= size - offset else { return nil }
    var out = Data(capacity: count)
    var at = offset
    let end = offset + Int64(count)
    while at < end {
      let index = at / Self.chunkSize
      guard let chunk = chunk(index) else { return nil }
      let start = Int(at - index * Self.chunkSize)
      let take = min(chunk.count - start, Int(end - at))
      guard take > 0 else { return nil }
      out.append(chunk.subdata(in: start..<(start + take)))
      at += Int64(take)
    }
    prefetch(after: (end - 1) / Self.chunkSize)
    return out
  }

  private func chunk(_ index: Int64) -> Data? {
    lock.lock()
    if let data = chunks[index] {
      touch(index)
      lock.unlock()
      return data
    }
    if closed {
      lock.unlock()
      return nil
    }
    if inFlight[index] != nil {
      // Another reader (the prefetch) is already fetching it: wait for that one.
      let wait = DispatchSemaphore(value: 0)
      inFlight[index]?.append(wait)
      lock.unlock()
      _ = wait.wait(timeout: .now() + Self.timeout)
      lock.lock()
      let data = chunks[index]
      lock.unlock()
      return data
    }
    inFlight[index] = []
    lock.unlock()
    let data = fetch(index * Self.chunkSize)
    finish(index, data)
    return data
  }

  private func prefetch(after index: Int64) {
    let last = (size - 1) / Self.chunkSize
    for next in stride(from: index + 1, through: min(index + Self.readAhead, last), by: 1) {
      lock.lock()
      let needed = chunks[next] == nil && inFlight[next] == nil && !closed
      if needed { inFlight[next] = [] }
      lock.unlock()
      guard needed else { continue }
      DispatchQueue.global(qos: .utility).async { [weak self] in
        guard let self else { return }
        self.finish(next, self.fetch(next * Self.chunkSize))
      }
    }
  }

  private func finish(_ index: Int64, _ data: Data?) {
    lock.lock()
    if let data { insert(index, data) }
    let waiters = inFlight.removeValue(forKey: index) ?? []
    lock.unlock()
    for w in waiters { w.signal() }
  }

  private func store(_ index: Int64, _ data: Data) {
    lock.lock()
    insert(index, data)
    lock.unlock()
  }

  /// Lock held.
  private func insert(_ index: Int64, _ data: Data) {
    chunks[index] = data
    touch(index)
    while order.count > Self.maxChunks, let oldest = order.first {
      order.removeFirst()
      chunks.removeValue(forKey: oldest)
    }
  }

  /// Lock held.
  private func touch(_ index: Int64) {
    order.removeAll { $0 == index }
    order.append(index)
  }

  /// One chunk from [offset]; learns the total size from the first answer.
  private func fetch(_ offset: Int64) -> Data? {
    var request = URLRequest(url: url)
    let last = size > 0 ? min(offset + Self.chunkSize, size) - 1 : offset + Self.chunkSize - 1
    request.setValue("bytes=\(offset)-\(last)", forHTTPHeaderField: "Range")
    let done = DispatchSemaphore(value: 0)
    var result: Data?
    session.dataTask(with: request) { [weak self] data, response, _ in
      defer { done.signal() }
      guard let self, let http = response as? HTTPURLResponse, http.statusCode == 206, let data else { return }
      if self.size == 0, let range = http.value(forHTTPHeaderField: "Content-Range"),
         let total = range.split(separator: "/").last.flatMap({ Int64($0) }) {
        self.size = total
      }
      result = data
    }.resume()
    _ = done.wait(timeout: .now() + Self.timeout + 1)
    return result
  }
}
