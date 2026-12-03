// OWNER: LNK-02
//
// The Flutter-free core of the link downloads (docs/v1.2/player/LINK_VIDEOS.md): one URLSession (a
// background session in the app, any configuration in the XCTests) that downloads links into the
// destination the caller names, reports progress (at most every quarter second), completion and
// failure, cancels on request, and keeps the resume data of a failed download so the next start
// of the same id continues where it stopped. Server errors (4xx/5xx) and write failures leave
// nothing at the destination. Nothing here logs (rule 30): links and paths stay in the calls.

// iOS only: macOS builds the rest of the plugin without it.
#if os(iOS)
import Foundation

/// One event of a download, as the plugin sends it to Dart.
public enum LinkDownloadEvent: Equatable {
  /// Bytes arrived; [total] is -1 when the size is unknown.
  case progress(id: String, received: Int64, total: Int64)
  /// The file is complete at [path].
  case done(id: String, path: String)
  /// The download failed: `network`, `server` (with [status]), `disk`, `insecure` or `unknown`.
  case failed(id: String, reason: String, status: Int)
  /// The download was cancelled.
  case cancelled(id: String)

  /// The download id.
  public var id: String {
    switch self {
    case .progress(let id, _, _), .done(let id, _), .failed(let id, _, _), .cancelled(let id): return id
    }
  }

  /// True for done, failed and cancelled.
  public var isTerminal: Bool {
    if case .progress = self { return false }
    return true
  }

  /// The event-channel map.
  public var payload: [String: Any] {
    switch self {
    case .progress(let id, let received, let total):
      return ["type": "progress", "id": id, "received": received, "total": total]
    case .done(let id, let path):
      return ["type": "done", "id": id, "path": path]
    case .failed(let id, let reason, let status):
      return ["type": "failed", "id": id, "reason": reason, "status": status]
    case .cancelled(let id):
      return ["type": "cancelled", "id": id]
    }
  }
}

/// What a task carries in its `taskDescription`, so a relaunched app knows its downloads.
struct LinkTaskInfo: Codable, Equatable {
  let id: String
  let dest: String
  let title: String?

  init(id: String, dest: String, title: String? = nil) {
    self.id = id
    self.dest = dest
    self.title = title
  }

  var resolvedTitle: String {
    if let t = title, !t.isEmpty { return t }
    return URL(fileURLWithPath: dest).lastPathComponent
  }

  var encoded: String? {
    guard let data = try? JSONEncoder().encode(self) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func decode(_ text: String?) -> LinkTaskInfo? {
    guard let text = text, let data = text.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(LinkTaskInfo.self, from: data)
  }
}

/// Downloads links in one URLSession and reports [LinkDownloadEvent]s to a sink.
public final class LinkDownloadCore: NSObject, URLSessionDownloadDelegate {
  /// Receives every event, on the session's delegate queue.
  public typealias Sink = (LinkDownloadEvent) -> Void

  /// The minimum time between two progress events of one download.
  public static let progressInterval: TimeInterval = 0.25

  private let resumeDirectory: URL
  private let sink: Sink
  private let lock = NSLock()
  private var cancelledIds = Set<String>()
  private var outcomes = [Int: LinkDownloadEvent]()
  private var lastProgress = [Int: TimeInterval]()
  private var session: URLSession!

  /// Called when a background session finished its events (UIKit's completion handler).
  public var backgroundCompletion: (() -> Void)?

  /// A core over a session with [configuration]; resume data lives in [resumeDirectory].
  public init(configuration: URLSessionConfiguration, resumeDirectory: URL, sink: @escaping Sink) {
    self.resumeDirectory = resumeDirectory
    self.sink = sink
    super.init()
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    queue.name = "dovo_downloads.delegate"
    session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
  }

  /// The background configuration the app uses: it goes on when the app leaves, may use mobile
  /// data (the user agreed in Dovo first) and relaunches the app when it is done.
  public static func backgroundConfiguration(identifier: String) -> URLSessionConfiguration {
    let config = URLSessionConfiguration.background(withIdentifier: identifier)
    config.isDiscretionary = false
    config.sessionSendsLaunchEvents = true
    config.allowsCellularAccess = true
    config.allowsExpensiveNetworkAccess = true
    config.allowsConstrainedNetworkAccess = true
    return config
  }

  // MARK: - Commands

  /// Starts [url] into [destination] as [id], from the saved resume data when there is some. A
  /// download of [id] that is already running is left alone.
  public func start(id: String, url: URL, destination: String, title: String? = nil, completion: @escaping () -> Void = {}) {
    session.getAllTasks { [weak self] tasks in
      guard let self = self else { return }
      let running = tasks.contains { task in
        LinkTaskInfo.decode(task.taskDescription)?.id == id && (task.state == .running || task.state == .suspended)
      }
      if running {
        completion()
        return
      }
      self.lock.lock()
      self.cancelledIds.remove(id)
      self.lock.unlock()
      let task: URLSessionDownloadTask
      if let data = self.takeResumeData(id: id) {
        task = self.session.downloadTask(withResumeData: data)
      } else {
        task = self.session.downloadTask(with: url)
      }
      let info = LinkTaskInfo(id: id, dest: destination, title: title)
      task.taskDescription = info.encoded
      NotificationCenter.default.post(
        name: Notification.Name("DovoLiveActivityEvent"),
        object: nil,
        userInfo: ["phase": "begin", "id": id, "title": info.resolvedTitle, "received": 0, "total": -1]
      )
      task.resume()
      completion()
    }
  }

  /// Cancels [id] and drops its resume data.
  public func cancel(id: String, completion: @escaping () -> Void = {}) {
    removeResumeData(id: id)
    session.getAllTasks { [weak self] tasks in
      guard let self = self else { return }
      for task in tasks where LinkTaskInfo.decode(task.taskDescription)?.id == id {
        self.lock.lock()
        self.cancelledIds.insert(id)
        self.lock.unlock()
        task.cancel()
      }
      completion()
    }
  }

  /// The ids of the running downloads.
  public func active(completion: @escaping ([String]) -> Void) {
    session.getAllTasks { tasks in
      let ids = tasks.compactMap { task -> String? in
        guard task.state == .running || task.state == .suspended else { return nil }
        return LinkTaskInfo.decode(task.taskDescription)?.id
      }
      completion(ids)
    }
  }

  /// Ends the session (tests).
  public func invalidate() {
    session.invalidateAndCancel()
  }

  // MARK: - Resume data

  private func resumeFile(id: String) -> URL {
    let safe = String(id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "_" })
    return resumeDirectory.appendingPathComponent("\(safe).resume")
  }

  /// Whether resume data is kept for [id].
  public func hasResumeData(id: String) -> Bool {
    FileManager.default.fileExists(atPath: resumeFile(id: id).path)
  }

  private func takeResumeData(id: String) -> Data? {
    let file = resumeFile(id: id)
    guard let data = try? Data(contentsOf: file) else { return nil }
    try? FileManager.default.removeItem(at: file)
    return data
  }

  private func saveResumeData(_ data: Data, id: String) {
    let fm = FileManager.default
    try? fm.createDirectory(at: resumeDirectory, withIntermediateDirectories: true)
    var file = resumeFile(id: id)
    if (try? data.write(to: file, options: .atomic)) != nil {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? file.setResourceValues(values)
    }
  }

  private func removeResumeData(id: String) {
    try? FileManager.default.removeItem(at: resumeFile(id: id))
  }

  // MARK: - Failure reasons

  /// The reason code for [error].
  static func reason(for error: Error) -> String {
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain {
      switch ns.code {
      case NSURLErrorAppTransportSecurityRequiresSecureConnection:
        return "insecure"
      case NSURLErrorCannotCreateFile, NSURLErrorCannotWriteToFile, NSURLErrorCannotMoveFile,
           NSURLErrorCannotOpenFile, NSURLErrorCannotRemoveFile:
        return "disk"
      default:
        return "network"
      }
    }
    if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) { return "disk" }
    if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileWriteOutOfSpaceError || ns.code == NSFileWriteVolumeReadOnlyError
      || ns.code == NSFileWriteNoPermissionError || ns.code == NSFileWriteUnknownError) {
      return "disk"
    }
    return "unknown"
  }

  // MARK: - URLSessionDownloadDelegate

  public func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    guard let info = LinkTaskInfo.decode(downloadTask.taskDescription) else { return }
    let now = Date().timeIntervalSince1970
    let key = downloadTask.taskIdentifier
    lock.lock()
    let last = lastProgress[key] ?? 0
    let due = now - last >= LinkDownloadCore.progressInterval
      || (totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite)
    if due { lastProgress[key] = now }
    lock.unlock()
    guard due else { return }
    let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : -1
    NotificationCenter.default.post(
      name: Notification.Name("DovoLiveActivityEvent"),
      object: nil,
      userInfo: [
        "phase": "progress",
        "id": info.id,
        "title": info.resolvedTitle,
        "received": totalBytesWritten,
        "total": total,
      ]
    )
    sink(.progress(id: info.id, received: totalBytesWritten, total: total))
  }

  public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let info = LinkTaskInfo.decode(downloadTask.taskDescription) else { return }
    let outcome: LinkDownloadEvent
    if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
      // An error page, not the video: nothing goes to the destination.
      outcome = .failed(id: info.id, reason: "server", status: http.statusCode)
    } else {
      let fm = FileManager.default
      let dest = URL(fileURLWithPath: info.dest)
      do {
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: location, to: dest)
        var file = dest
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
        outcome = .done(id: info.id, path: dest.path)
      } catch {
        try? fm.removeItem(at: dest)
        outcome = .failed(id: info.id, reason: "disk", status: 0)
      }
    }
    lock.lock()
    outcomes[downloadTask.taskIdentifier] = outcome
    lock.unlock()
  }

  public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let info = LinkTaskInfo.decode(task.taskDescription) else { return }
    lock.lock()
    let outcome = outcomes.removeValue(forKey: task.taskIdentifier)
    lastProgress.removeValue(forKey: task.taskIdentifier)
    let userCancelled = cancelledIds.remove(info.id) != nil
    lock.unlock()
    if let error = error {
      let ns = error as NSError
      if userCancelled || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
        && ns.userInfo[NSURLSessionDownloadTaskResumeData] == nil) {
        removeResumeData(id: info.id)
        try? FileManager.default.removeItem(atPath: info.dest)
        postActivity(phase: "cancelled", info: info, received: 0, total: -1)
        sink(.cancelled(id: info.id))
        return
      }
      if let data = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
        saveResumeData(data, id: info.id)
      }
      postActivity(phase: "failed", info: info, received: 0, total: -1)
      sink(.failed(id: info.id, reason: LinkDownloadCore.reason(for: error), status: 0))
      return
    }
    let event = outcome ?? .failed(id: info.id, reason: "unknown", status: 0)
    if case .done = event {
      removeResumeData(id: info.id)
      let bytes = (try? FileManager.default.attributesOfItem(atPath: info.dest)[.size] as? Int64) ?? 0
      postActivity(phase: "completed", info: info, received: bytes, total: bytes)
    } else {
      removeResumeData(id: info.id)
      try? FileManager.default.removeItem(atPath: info.dest)
      postActivity(phase: "failed", info: info, received: 0, total: -1)
    }
    sink(event)
  }

  private func postActivity(phase: String, info: LinkTaskInfo, received: Int64, total: Int64) {
    NotificationCenter.default.post(
      name: Notification.Name("DovoLiveActivityEvent"),
      object: nil,
      userInfo: [
        "phase": phase,
        "id": info.id,
        "title": info.resolvedTitle,
        "received": received,
        "total": total,
      ]
    )
  }

  public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    DispatchQueue.main.async { [weak self] in
      self?.backgroundCompletion?()
      self?.backgroundCompletion = nil
    }
  }
}

/// A HEAD request for a link's size and type (10 s timeout, an ephemeral session).
public enum LinkHead {
  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 15
    return URLSession(configuration: config)
  }()

  /// Asks [url] with HEAD; the answer map has `status` (0: unreachable), `size` (-1: unknown) and
  /// `mime` (empty: unknown).
  public static func fetch(_ url: URL, completion: @escaping ([String: Any]) -> Void) {
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.timeoutInterval = 10
    session.dataTask(with: request) { _, response, error in
      guard error == nil, let http = response as? HTTPURLResponse else {
        completion(["status": 0, "size": -1, "mime": ""])
        return
      }
      completion([
        "status": http.statusCode,
        "size": http.expectedContentLength >= 0 ? http.expectedContentLength : -1,
        "mime": http.mimeType ?? "",
      ])
    }.resume()
  }
}
#endif
