// A link read as a random-access byte source, tuned for playback that starts at once and never
// waits once it has started (streaming services' approach on top of plain HTTP range requests).
//
// - Fast start: the first answer is a small range, and the file's tail (where MP4, Matroska cues
//   and AVI indexes often live) is fetched in parallel, so a reader has its header and index
//   after two round trips.
// - Read-ahead by need, not by a fixed count: the source measures how fast playback consumes
//   bytes and keeps about [aheadSeconds] of them fetched beyond the read position (never less than
//   [minAheadBytes]), with up to [maxParallel] range requests in flight, nearest first. Chunks grow
//   from 256 KB to 2 MB as the measured throughput allows, so a fast network pays few round trips
//   and a slow one never waits on a big chunk.
// - Seeks: a read far from the window moves the window; fetches that no longer help are cancelled
//   and the new position is fetched first.
// - Memory stays bounded ([maxCachedBytes]): chunks far behind the read position go first, the
//   head and tail chunks stay.
// - Servers without range support (200 instead of 206) are read progressively from one request
//   into a temporary file; reads past what has arrived wait for it.
// - Failures retry with backoff; request headers given for the link (cookies, referer, user
//   agent, authorization) go with every request ([HttpLinkHeaders]).
//
// Nothing here logs a URL or a header (rule 30).

import Foundation

/// Request headers for links, registered by the player before it opens one, read by every byte
/// source (playback, thumbnails, the AirPlay cast) that opens that link.
public enum HttpLinkHeaders {
  private static let lock = NSLock()
  private static var byURL: [URL: [String: String]] = [:]

  public static func register(_ headers: [String: String]?, for url: URL) {
    lock.lock()
    defer { lock.unlock() }
    if let headers, !headers.isEmpty { byURL[url] = headers } else { byURL.removeValue(forKey: url) }
  }

  static func headers(for url: URL) -> [String: String] {
    lock.lock()
    defer { lock.unlock() }
    return byURL[url] ?? [:]
  }
}

final class HttpByteSource: MediaByteSource {
  private(set) var size: Int64 = 0

  // Tuning.
  private static let firstChunk: Int64 = 256 << 10
  private static let minChunk: Int64 = 256 << 10
  private static let maxChunk: Int64 = 2 << 20
  private static let aheadSeconds: Double = 45
  private static let minAheadBytes: Int64 = 6 << 20
  private static let maxAheadBytes: Int64 = 96 << 20
  private static let keepBehindBytes: Int64 = 8 << 20
  private static let maxCachedBytes: Int64 = 160 << 20
  private static let maxParallel = 4
  private static let requestTimeout: TimeInterval = 15
  private static let readTimeout: TimeInterval = 30
  private static let retries = 3

  /// One session for every link: keep-alive connections and HTTP/2 multiplexing are shared
  /// across sources, so a seek or the next file reuses a warm connection.
  private static let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = requestTimeout
    config.httpMaximumConnectionsPerHost = maxParallel + 2
    config.networkServiceType = .avStreaming
    return URLSession(configuration: config)
  }()

  private let url: URL
  private let headers: [String: String]
  private let lock = NSLock()
  private var closed = false

  // Range mode: chunks keyed by start offset; every chunk boundary is a multiple of minChunk.
  private var chunks: [Int64: Data] = [:]
  private var cachedBytes: Int64 = 0
  private var inFlight: [Int64: (task: URLSessionDataTask?, length: Int64)] = [:]
  private let arrived = NSCondition()
  private var readPosition: Int64 = 0

  // Throughput and consumption estimates (bytes per second, smoothed).
  private var networkRate: Double = 0
  private var consumeRate: Double = 0
  private var lastReadEnd: Int64 = 0
  private var lastReadTime = Date()

  // Progressive mode (no range support).
  private var progressive: ProgressiveDownload?

  convenience init?(url: URL) {
    self.init(url: url, prefetch: true)
  }

  init?(url: URL, prefetch: Bool) {
    self.url = url
    headers = HttpLinkHeaders.headers(for: url)
    guard let first = fetchSync(0, prefetch ? Self.firstChunk : 64 << 10) else { return nil }
    switch first {
    case .ranged(let data, let total):
      size = total
      lock.lock()
      insert(0, data)
      lock.unlock()
      if prefetch {
        // The tail, where indexes often live, in parallel with the reader parsing the head.
        let tailStart = max(Self.align(total - Self.maxChunk), Int64(data.count))
        if tailStart < total { startFetch(tailStart, total - tailStart) }
        scheduleAhead(from: Int64(data.count))
      }
    case .whole(let download):
      progressive = download
      size = download.expectedSize
      guard size > 0 else { download.cancel(); return nil }
    }
  }

  deinit { close() }

  func close() {
    lock.lock()
    closed = true
    let tasks = inFlight.values.compactMap(\.task)
    inFlight.removeAll()
    lock.unlock()
    tasks.forEach { $0.cancel() }
    progressive?.cancel()
    wake()
  }

  // MARK: Reading

  func read(_ offset: Int64, _ count: Int) -> Data? {
    guard count >= 0, offset >= 0, offset <= size, Int64(count) <= size - offset else { return nil }
    if count == 0 { return Data() }
    if let progressive { return progressive.read(offset, count, timeout: Self.readTimeout) }
    noteRead(offset, count)
    var out = Data(capacity: count)
    var at = offset
    let end = offset + Int64(count)
    while at < end {
      guard let (start, chunk) = waitForChunk(containing: at) else { return nil }
      let from = Int(at - start)
      let take = min(chunk.count - from, Int(end - at))
      guard take > 0 else { return nil }
      out.append(chunk.subdata(in: from..<(from + take)))
      at += Int64(take)
    }
    scheduleAhead(from: end)
    return out
  }

  /// The cached chunk holding [offset], fetching it first if needed; waits for an in-flight fetch.
  private func waitForChunk(containing offset: Int64) -> (Int64, Data)? {
    let deadline = Date().addingTimeInterval(Self.readTimeout)
    arrived.lock()
    defer { arrived.unlock() }
    while true {
      lock.lock()
      if closed { lock.unlock(); return nil }
      if let hit = chunkHolding(offset) { lock.unlock(); return hit }
      let pending = inFlight.contains { offset >= $0.key && offset < $0.key + $0.value.length }
      lock.unlock()
      if !pending {
        // Nothing covers it: fetch from here, nearest first (a seek lands here).
        startFetch(Self.align(offset), chunkLength(at: Self.align(offset)), priority: URLSessionTask.highPriority)
      }
      if !arrived.wait(until: deadline) { return nil }
    }
  }

  /// Lock held.
  private func chunkHolding(_ offset: Int64) -> (Int64, Data)? {
    var start = Self.align(offset)
    // Chunks may be longer than minChunk: walk back to the one that starts at or before offset.
    while start >= 0 {
      if let data = chunks[start], offset < start + Int64(data.count) { return (start, data) }
      start -= Self.minChunk
      if offset - start > Self.maxChunk { break }
    }
    return nil
  }

  private func noteRead(_ offset: Int64, _ count: Int) {
    lock.lock()
    defer { lock.unlock() }
    let now = Date()
    let elapsed = now.timeIntervalSince(lastReadTime)
    // Only steady forward progress counts as consumption; seeks reset the estimate's base.
    if offset >= lastReadEnd, offset - lastReadEnd < Self.maxChunk, elapsed > 0.2 {
      let rate = Double(offset + Int64(count) - lastReadEnd) / elapsed
      consumeRate = consumeRate == 0 ? rate : consumeRate * 0.8 + rate * 0.2
      lastReadTime = now
      lastReadEnd = offset + Int64(count)
    } else if offset < lastReadEnd || offset - lastReadEnd >= Self.maxChunk {
      lastReadTime = now
      lastReadEnd = offset + Int64(count)
      cancelOutside(Self.align(offset))
    }
    readPosition = offset
  }

  // MARK: Read-ahead

  /// Keeps the window after [position] fetched: [aheadSeconds] of consumption, within bounds.
  private func scheduleAhead(from position: Int64) {
    lock.lock()
    let want = Int64(min(max(consumeRate * Self.aheadSeconds, Double(Self.minAheadBytes)), Double(Self.maxAheadBytes)))
    let windowEnd = min(size, position + want)
    var next = Self.align(position)
    var starts: [(Int64, Int64)] = []
    var running = inFlight.count
    while next < windowEnd, running < Self.maxParallel {
      if let data = chunks[next] {
        next += Int64(data.count)
        continue
      }
      if let flight = inFlight[next] {
        next += flight.length
        continue
      }
      let length = chunkLength(at: next)
      starts.append((next, length))
      running += 1
      next += length
    }
    lock.unlock()
    for (start, length) in starts { startFetch(start, length) }
  }

  /// A chunk length that fits the measured throughput: about half a second of transfer, aligned.
  /// Lock may or may not be held (reads one double).
  private func chunkLength(at start: Int64) -> Int64 {
    let byRate = Int64(networkRate * 0.5)
    let length = Self.align(min(max(byRate, Self.minChunk), Self.maxChunk))
    return max(Self.minChunk, min(length, size - start))
  }

  /// Cancels fetches that a seek made useless (outside the new window, not head or tail).
  /// Lock held.
  private func cancelOutside(_ position: Int64) {
    let windowEnd = position + Self.maxAheadBytes
    for (start, flight) in inFlight where start + flight.length <= position || start >= windowEnd {
      if start == 0 || start + flight.length >= size { continue }
      flight.task?.cancel()
      inFlight.removeValue(forKey: start)
    }
  }

  // MARK: Fetching

  private func startFetch(_ start: Int64, _ length: Int64, priority: Float = URLSessionTask.defaultPriority,
                          attempt: Int = 0) {
    lock.lock()
    if closed || chunks[start] != nil || (attempt == 0 && inFlight[start] != nil) {
      lock.unlock()
      return
    }
    inFlight[start] = (nil, length)
    lock.unlock()
    var request = URLRequest(url: url)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.setValue("bytes=\(start)-\(start + length - 1)", forHTTPHeaderField: "Range")
    let began = Date()
    let task = Self.session.dataTask(with: request) { [weak self] data, response, error in
      guard let self else { return }
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      if let data, status == 206, !data.isEmpty {
        self.finish(start, data, seconds: Date().timeIntervalSince(began))
      } else if (error as? URLError)?.code == .cancelled {
        self.abandon(start)
      } else if attempt + 1 < Self.retries {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25 * Double(1 << attempt)) {
          self.startFetch(start, length, priority: priority, attempt: attempt + 1)
        }
      } else {
        self.abandon(start)
      }
    }
    task.priority = priority
    lock.lock()
    if inFlight[start] != nil { inFlight[start] = (task, length) }
    lock.unlock()
    task.resume()
  }

  private func finish(_ start: Int64, _ data: Data, seconds: TimeInterval) {
    lock.lock()
    inFlight.removeValue(forKey: start)
    if !closed { insert(start, data) }
    if seconds > 0.01 {
      let rate = Double(data.count) / seconds
      networkRate = networkRate == 0 ? rate : networkRate * 0.7 + rate * 0.3
    }
    let position = readPosition
    lock.unlock()
    wake()
    scheduleAhead(from: position)
  }

  private func abandon(_ start: Int64) {
    lock.lock()
    inFlight.removeValue(forKey: start)
    lock.unlock()
    wake()
  }

  /// Wakes readers waiting for a chunk; taken under the condition's lock so a reader between its
  /// check and its wait can't miss it.
  private func wake() {
    arrived.lock()
    arrived.broadcast()
    arrived.unlock()
  }

  /// Lock held. Stores a chunk and evicts what is farthest behind the read position (head and tail
  /// chunks last) until the cache fits.
  private func insert(_ start: Int64, _ data: Data) {
    if let old = chunks[start] { cachedBytes -= Int64(old.count) }
    chunks[start] = data
    cachedBytes += Int64(data.count)
    guard cachedBytes > Self.maxCachedBytes else { return }
    let keepFrom = readPosition - Self.keepBehindBytes
    let victims = chunks.keys.filter { $0 != 0 && $0 + Int64(chunks[$0]!.count) < size }
      .sorted { a, b in
        // Behind the kept area first (farthest first), then farthest ahead.
        let da = a < keepFrom ? Int64.max - a : a - readPosition
        let db = b < keepFrom ? Int64.max - b : b - readPosition
        return da > db
      }
    for victim in victims where cachedBytes > Self.maxCachedBytes {
      cachedBytes -= Int64(chunks.removeValue(forKey: victim)?.count ?? 0)
    }
  }

  private static func align(_ offset: Int64) -> Int64 { max(0, offset / minChunk * minChunk) }

  // MARK: First request

  private enum First {
    case ranged(Data, total: Int64)
    case whole(ProgressiveDownload)
  }

  /// The first request: a small range, or (a server that ignores ranges) a progressive download.
  private func fetchSync(_ start: Int64, _ length: Int64) -> First? {
    for attempt in 0..<Self.retries {
      var request = URLRequest(url: url)
      for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
      request.setValue("bytes=\(start)-\(start + length - 1)", forHTTPHeaderField: "Range")
      let done = DispatchSemaphore(value: 0)
      var result: First?
      var retry = false
      let task = Self.session.dataTask(with: request) { data, response, error in
        defer { done.signal() }
        guard let http = response as? HTTPURLResponse else {
          retry = error != nil
          return
        }
        if http.statusCode == 206, let data, let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last.flatMap({ Int64($0) }), total > 0 {
          result = .ranged(data, total: total)
        } else if http.statusCode == 200 {
          result = .whole(ProgressiveDownload(url: self.url, headers: self.headers,
                                              expectedSize: http.expectedContentLength))
        } else {
          retry = http.statusCode >= 500
        }
      }
      task.priority = URLSessionTask.highPriority
      task.resume()
      if done.wait(timeout: .now() + Self.requestTimeout + 1) == .timedOut { task.cancel() }
      if let result { return result }
      if !retry { return nil }
      Thread.sleep(forTimeInterval: 0.25 * Double(1 << attempt))
    }
    return nil
  }
}

/// A whole-file download into a temporary file, for servers that don't answer range requests.
/// Reads wait until the bytes they need have arrived (or the download ended).
private final class ProgressiveDownload: NSObject, URLSessionDataDelegate {
  let expectedSize: Int64
  private let file: URL
  private let handle: FileHandle?
  private let condition = NSCondition()
  private var received: Int64 = 0
  private var ended = false
  private var session: URLSession?

  init(url: URL, headers: [String: String], expectedSize: Int64) {
    self.expectedSize = expectedSize
    file = FileManager.default.temporaryDirectory.appendingPathComponent("dovo-stream-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: file.path, contents: nil)
    handle = try? FileHandle(forUpdating: file)
    super.init()
    guard expectedSize > 0 else { return }
    let config = URLSessionConfiguration.default
    config.urlCache = nil
    config.networkServiceType = .avStreaming
    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    self.session = session
    var request = URLRequest(url: url)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    session.dataTask(with: request).resume()
  }

  func cancel() {
    session?.invalidateAndCancel()
    session = nil
    condition.lock()
    ended = true
    condition.broadcast()
    condition.unlock()
    try? handle?.close()
    try? FileManager.default.removeItem(at: file)
  }

  func read(_ offset: Int64, _ count: Int, timeout: TimeInterval) -> Data? {
    let deadline = Date().addingTimeInterval(timeout)
    condition.lock()
    while received < offset + Int64(count), !ended {
      if !condition.wait(until: deadline) { break }
    }
    let ready = received >= offset + Int64(count)
    condition.unlock()
    guard ready, let reader = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? reader.close() }
    try? reader.seek(toOffset: UInt64(offset))
    return try? reader.read(upToCount: count)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    handle?.seekToEndOfFile()
    handle?.write(data)
    condition.lock()
    received += Int64(data.count)
    condition.broadcast()
    condition.unlock()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    condition.lock()
    ended = true
    condition.broadcast()
    condition.unlock()
  }
}
