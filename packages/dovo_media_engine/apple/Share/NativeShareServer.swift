// OWNER: SHR-01, SHR-02, SHR-06
//
// Share on Wi-Fi (docs/v1.2/BUILD_PLAN.md §1C): Dovo's own HTTP/1.1 server on Network.framework
// that shares one file with people on the same network.
//
// - Nearby Dovo devices find the share with Bonjour (`_dovo-share._tcp`; the TXT record carries the
//   title and duration, never a token) and ask to join with `POST /join`. The host's person allows
//   or declines; an allowed device gets its own viewer token.
// - People without Dovo scan a QR code (or open the link): it carries the link token, which serves
//   the browser page; the page opens its own session (its own viewer token) with `POST <link>/session`.
// - With a viewer token: `info` (JSON), `f/<name>` (the file as it is, byte ranges, streamed from
//   disk), `hls/…` (the HLS packager for browsers: 8-bit H.264 and stereo AAC, made on first use),
//   `thumb.jpg`, `clock` (the host's clock, for Watch together), `events` (server-sent events: the
//   host's playback state) and `POST request` (a viewer asks to play, pause or seek when the host
//   lets viewers control).
//
// Wi-Fi and Ethernet only (never cellular); a random port; tokens are 128-bit random. One queue
// owns the state; packager answers and file reads run on a concurrent queue. Nothing is logged
// (rule 30).

import Foundation
import Network
import Security

public final class NativeShareServer {
  /// The Bonjour service type.
  static let serviceType = "_dovo-share._tcp"

  /// What the share serves.
  public struct Content {
    let fileURL: URL
    let title: String
    let durationMs: Int
    let thumbnail: Data?

    public init(fileURL: URL, title: String, durationMs: Int, thumbnail: Data?) {
      self.fileURL = fileURL
      self.title = title
      self.durationMs = durationMs
      self.thumbnail = thumbnail
    }
  }

  /// A person watching: a Dovo device that joined, or a browser session.
  struct Viewer {
    let id: String
    let name: String
    let kind: String // "dovo" | "browser"
  }

  /// Events for the app (on the main queue): `joinRequest` {id, name}, `viewers` {viewers},
  /// `viewerRequest` {action, position, viewer}, `stopped` {}.
  public var onEvent: (([String: Any]) -> Void)?

  private let content: Content
  private let fileName: String
  private let hostName: String
  private let queue = DispatchQueue(label: "dovo.share.server", qos: .userInitiated)
  private let work = DispatchQueue(label: "dovo.share.work", qos: .userInitiated, attributes: .concurrent)
  private var listener: NWListener?
  private var connections: [ObjectIdentifier: NWConnection] = [:]
  private(set) var linkToken = NativeShareServer.randomToken()
  /// This share's id in its Bonjour record (so this device's own Nearby list leaves it out).
  public let shareId = String(NativeShareServer.randomToken().prefix(12))
  private var viewers: [String: Viewer] = [:] // by viewer token
  private var eventClients: [ObjectIdentifier: (connection: NWConnection, token: String)] = [:]
  private var pendingJoins: [String: (connection: NWConnection, name: String, keepAlive: Bool)] = [:]
  private var base: URL?
  private var allowControl = false
  private var playback: [String: Any] = ["playing": false, "position": 0, "rate": 1.0, "seq": 0]
  private var heartbeat: DispatchSourceTimer?
  private let packagerLock = NSLock()
  private var packager: NativeHlsPackager?
  private var packagerFailed = false
  private let started = DispatchTime.now()

  public init(content: Content, hostName: String) {
    self.content = content
    self.hostName = String(hostName.prefix(60))
    fileName = content.fileURL.lastPathComponent
  }

  // MARK: - Lifecycle

  /// Starts listening and advertising; [completion] gets the browser link (ending in "/"), or nil
  /// when there is no local network address or port. Called on the main queue.
  ///
  /// The listener is watched after it starts: when iOS stops it (the app was suspended, or local
  /// network access isn't allowed, which makes the Bonjour record fail), it opens again on the same
  /// port, without the Bonjour record when that was the cause, so the link and QR code keep
  /// working. A new port reaches the app as a `link` event.
  public func start(_ completion: @escaping (URL?) -> Void) {
    queue.async { self.open(port: .any, advertise: true, first: completion) }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 5, repeating: 5)
    timer.setEventHandler { [weak self] in self?.broadcast(": keep-alive\n\n") }
    timer.resume()
    heartbeat = timer
  }

  /// Opens the listener again if iOS stopped it (on return to the foreground).
  public func revive() {
    queue.async {
      guard !self.stopped else { return }
      if let listener = self.listener, case .ready = listener.state { return }
      self.reopen()
    }
  }

  private var stopped = false
  private var advertising = true
  private var port: NWEndpoint.Port?

  /// On [queue].
  private func open(port: NWEndpoint.Port, advertise: Bool, first: ((URL?) -> Void)?) {
    guard !stopped else { return }
    let parameters = NWParameters.tcp
    parameters.allowLocalEndpointReuse = true
    #if os(iOS)
    parameters.prohibitedInterfaceTypes = [.cellular]
    #endif
    guard let listener = try? NWListener(using: parameters, on: port) else {
      // The port is taken (another app had it while we were away): any free one.
      if port != .any { return open(port: .any, advertise: advertise, first: first) }
      if let first { DispatchQueue.main.async { first(nil) } }
      return
    }
    advertising = advertise
    if advertise {
      var txt = NWTXTRecord()
      txt["v"] = "1"
      txt["i"] = shareId
      txt["t"] = String(content.title.prefix(80))
      txt["d"] = String(content.durationMs)
      listener.service = NWListener.Service(name: hostName.isEmpty ? "Dovo" : hostName, type: Self.serviceType,
                                            domain: nil, txtRecord: txt)
    }
    self.listener = listener
    var first = first
    listener.stateUpdateHandler = { [weak self, weak listener] state in
      guard let self, let listener, listener === self.listener, !self.stopped else { return }
      switch state {
      case .ready:
        let previous = self.port
        self.port = listener.port
        let url = listener.port.flatMap { port in
          NativeHlsServer.lanAddress().flatMap { URL(string: "http://\($0):\(port.rawValue)/") }
        }
        self.base = url
        let link = url.flatMap { URL(string: "\(self.linkToken)/", relativeTo: $0)?.absoluteURL }
        if let done = first {
          first = nil
          DispatchQueue.main.async { done(link) }
        } else if let link, previous != listener.port {
          self.emit(["type": "link", "link": link.absoluteString])
        }
      case .failed(let error), .waiting(let error):
        listener.cancel()
        // A Bonjour failure (no local network access for advertising): the link still works.
        if case .dns = error, self.advertising {
          self.open(port: self.port ?? .any, advertise: false, first: first)
          self.emit(["type": "nearbyUnavailable"])
        } else if let done = first {
          first = nil
          DispatchQueue.main.async { done(nil) }
        } else {
          self.queue.asyncAfter(deadline: .now() + 1) { self.reopen() }
        }
      default:
        break
      }
    }
    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    listener.start(queue: queue)
  }

  /// On [queue].
  private func reopen() {
    guard !stopped else { return }
    listener?.cancel()
    listener = nil
    open(port: port ?? .any, advertise: advertising, first: nil)
  }

  public func stop() {
    queue.async {
      self.stopped = true
      self.heartbeat?.cancel()
      self.heartbeat = nil
      for (_, join) in self.pendingJoins { join.connection.cancel() }
      self.pendingJoins.removeAll()
      self.listener?.cancel()
      self.listener = nil
      for connection in self.connections.values { connection.cancel() }
      self.connections.removeAll()
      self.eventClients.removeAll()
      self.viewers.removeAll()
      self.packagerLock.lock()
      self.packager?.stop()
      self.packager = nil
      self.packagerLock.unlock()
    }
  }

  // MARK: - Host controls

  /// The host's answer to a join request.
  public func answerJoin(_ id: String, allow: Bool) {
    queue.async {
      guard let join = self.pendingJoins.removeValue(forKey: id) else { return }
      guard allow, let base = self.base else {
        return self.send(join.connection, status: 403, headers: [:], body: nil, keepAlive: false)
      }
      let token = Self.randomToken()
      self.viewers[token] = Viewer(id: id, name: join.name, kind: "dovo")
      self.publishViewers()
      let body: [String: Any] = [
        "base": "\(base.absoluteString)\(token)/",
        "file": "f/\(Self.pathComponent(self.fileName))",
        "title": self.content.title,
        "durationMs": self.content.durationMs,
      ]
      self.sendJson(join.connection, body, keepAlive: join.keepAlive)
    }
  }

  /// Ends a viewer's access: their token stops working and their event stream closes.
  public func removeViewer(_ id: String) {
    queue.async {
      for (token, viewer) in self.viewers where viewer.id == id {
        self.viewers.removeValue(forKey: token)
        for (key, client) in self.eventClients where client.token == token {
          client.connection.cancel()
          self.eventClients.removeValue(forKey: key)
        }
      }
      self.publishViewers()
    }
  }

  public func setViewerControl(_ allowed: Bool) {
    queue.async {
      self.allowControl = allowed
      self.broadcastState()
    }
  }

  /// The host's playback, sent to every viewer that follows along (Watch together).
  public func updatePlayback(playing: Bool, positionMs: Int, rate: Double) {
    queue.async {
      let seq = (self.playback["seq"] as? Int ?? 0) + 1
      self.playback = ["playing": playing, "position": positionMs, "rate": rate, "seq": seq]
      self.broadcastState()
    }
  }

  // MARK: - Connections

  private func accept(_ connection: NWConnection) {
    let key = ObjectIdentifier(connection)
    connections[key] = connection
    connection.stateUpdateHandler = { [weak self, weak connection] state in
      switch state {
      case .failed, .cancelled:
        guard let self else { return }
        self.connections.removeValue(forKey: key)
        if self.eventClients.removeValue(forKey: key) != nil { self.publishViewers() }
        for (id, join) in self.pendingJoins where join.connection === connection {
          self.pendingJoins.removeValue(forKey: id)
        }
      default:
        break
      }
    }
    connection.start(queue: queue)
    receive(connection, buffer: Data())
  }

  private func receive(_ connection: NWConnection, buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
      guard let self else { return }
      var buffer = buffer
      if let data { buffer.append(data) }
      if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
        let head = buffer.subdata(in: buffer.startIndex..<end.lowerBound)
        guard let request = Request(head) else {
          return self.send(connection, status: 400, headers: [:], body: nil, keepAlive: false)
        }
        let bodyStart = end.upperBound
        let need = min(request.contentLength, 65_536)
        if buffer.count - (bodyStart - buffer.startIndex) < need {
          if complete || error != nil { connection.cancel(); return }
          return self.receive(connection, buffer: buffer)
        }
        let body = buffer.subdata(in: bodyStart..<(bodyStart + need))
        self.answer(request, body: body, on: connection)
        return
      }
      if complete || error != nil || buffer.count > 65_536 {
        connection.cancel()
        return
      }
      self.receive(connection, buffer: buffer)
    }
  }

  /// After a response on a persistent connection: read the next request.
  private func next(_ connection: NWConnection, keepAlive: Bool) {
    if keepAlive { receive(connection, buffer: Data()) } else { connection.cancel() }
  }

  // MARK: - Routing

  private func answer(_ request: Request, body: Data, on connection: NWConnection) {
    let parts = request.path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    let keepAlive = request.keepAlive
    // POST /join: a nearby Dovo device asks to watch.
    if request.method == "POST", request.path == "/join" {
      let name = (Self.json(body)?["name"] as? String).map { String($0.prefix(60)) } ?? "Dovo"
      let id = Self.randomToken()
      pendingJoins[id] = (connection, name, keepAlive)
      emit(["type": "joinRequest", "id": id, "name": name])
      queue.asyncAfter(deadline: .now() + 60) { [weak self] in
        guard let self, let join = self.pendingJoins.removeValue(forKey: id) else { return }
        self.emit(["type": "joinExpired", "id": id])
        self.send(join.connection, status: 408, headers: [:], body: nil, keepAlive: false)
      }
      return
    }
    guard parts.count >= 2, parts[0].isEmpty else {
      return send(connection, status: 404, headers: [:], body: nil, keepAlive: keepAlive)
    }
    let token = parts[1]
    let rest = parts.dropFirst(2).joined(separator: "/")
    // The link token: the browser page and opening a session.
    if token == linkToken {
      if request.method == "POST", rest == "session" {
        let name = (Self.json(body)?["name"] as? String).map { String($0.prefix(60)) } ?? "Guest"
        let viewerToken = Self.randomToken()
        viewers[viewerToken] = Viewer(id: Self.randomToken(), name: name.isEmpty ? "Guest" : name, kind: "browser")
        publishViewers()
        return sendJson(connection, ["token": viewerToken], keepAlive: keepAlive)
      }
      if rest.isEmpty, request.method == "GET" || request.method == "HEAD" {
        return send(connection, status: 200, headers: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store"],
                    body: Data(NativeSharePage.html(title: content.title).utf8), keepAlive: keepAlive, head: request.method == "HEAD")
      }
      return send(connection, status: 404, headers: [:], body: nil, keepAlive: keepAlive)
    }
    guard let viewer = viewers[token] else {
      return send(connection, status: 403, headers: [:], body: nil, keepAlive: false)
    }
    switch (request.method, rest) {
    case ("GET", "info"):
      sendJson(connection, [
        "title": content.title, "durationMs": content.durationMs, "file": "f/\(Self.pathComponent(fileName))",
        "hls": "hls/master.m3u8", "timelineOffset": Double(NativeHlsTimeline.offsetNs) / 1e9,
        "control": allowControl, "host": hostName, "viewer": viewer.name,
      ], keepAlive: keepAlive)
    case ("GET", "clock"):
      sendJson(connection, ["now": nowMs()], keepAlive: keepAlive)
    case ("GET", "thumb.jpg"):
      if let data = content.thumbnail {
        send(connection, status: 200, headers: ["Content-Type": "image/jpeg"], body: data, keepAlive: keepAlive)
      } else {
        send(connection, status: 404, headers: [:], body: nil, keepAlive: keepAlive)
      }
    case ("GET", "events"):
      startEvents(connection, token: token)
    case ("POST", "request"):
      let message = Self.json(body) ?? [:]
      if allowControl, let action = message["action"] as? String, ["play", "pause", "seek"].contains(action) {
        emit(["type": "viewerRequest", "action": action, "position": message["position"] as? Int ?? -1, "viewer": viewer.name])
        send(connection, status: 204, headers: [:], body: nil, keepAlive: keepAlive)
      } else {
        send(connection, status: 403, headers: [:], body: nil, keepAlive: keepAlive)
      }
    case ("GET", _), ("HEAD", _):
      let head = request.method == "HEAD"
      if rest.hasPrefix("f/") {
        serveFile(connection, range: request.range, keepAlive: keepAlive, head: head)
      } else if rest.hasPrefix("hls/") {
        serveHls(connection, path: String(rest.dropFirst(4)), range: request.range, keepAlive: keepAlive, head: head)
      } else {
        send(connection, status: 404, headers: [:], body: nil, keepAlive: keepAlive)
      }
    default:
      send(connection, status: 405, headers: ["Allow": "GET, HEAD, POST"], body: nil, keepAlive: keepAlive)
    }
  }

  // MARK: - The file, streamed

  private static let chunk = 256 * 1024

  private func serveFile(_ connection: NWConnection, range: ByteRange?, keepAlive: Bool, head: Bool) {
    let url = content.fileURL
    work.async { [weak self] in
      guard let self else { return }
      guard let handle = try? FileHandle(forReadingFrom: url),
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
      else { return self.queue.async { self.send(connection, status: 404, headers: [:], body: nil, keepAlive: keepAlive) } }
      let total = size.intValue
      var from = 0, to = total - 1, status = 200
      var headers = ["Content-Type": Self.mime(url.pathExtension), "Accept-Ranges": "bytes"]
      if let range {
        guard let resolved = range.resolve(total) else {
          try? handle.close()
          headers["Content-Range"] = "bytes */\(total)"
          return self.queue.async { self.send(connection, status: 416, headers: headers, body: nil, keepAlive: keepAlive) }
        }
        (from, to) = resolved
        status = 206
        headers["Content-Range"] = "bytes \(from)-\(to)/\(total)"
      }
      let length = max(0, to - from + 1)
      headers["Content-Length"] = String(length)
      self.queue.async {
        self.writeHead(connection, status: status, headers: headers, keepAlive: keepAlive)
        if head || length == 0 {
          try? handle.close()
          return self.next(connection, keepAlive: keepAlive)
        }
        try? handle.seek(toOffset: UInt64(from))
        self.pump(connection, handle: handle, remaining: length, keepAlive: keepAlive)
      }
    }
  }

  /// Sends the file in chunks, each after the last one left (so a slow viewer never fills memory).
  private func pump(_ connection: NWConnection, handle: FileHandle, remaining: Int, keepAlive: Bool) {
    work.async { [weak self] in
      let data = (try? handle.read(upToCount: min(Self.chunk, remaining))) ?? nil
      guard let self, let data, !data.isEmpty else {
        try? handle.close()
        self?.queue.async { connection.cancel() }
        return
      }
      let left = remaining - data.count
      self.queue.async { [weak self] in
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
          guard let self else { return }
          if error != nil || left <= 0 {
            try? handle.close()
            if error != nil { connection.cancel() } else { self.next(connection, keepAlive: keepAlive) }
            return
          }
          self.pump(connection, handle: handle, remaining: left, keepAlive: keepAlive)
        })
      }
    }
  }

  // MARK: - HLS for browsers

  private func serveHls(_ connection: NWConnection, path: String, range: ByteRange?, keepAlive: Bool, head: Bool) {
    work.async { [weak self] in
      guard let self else { return }
      guard let packager = self.browserPackager(), let response = packager.respond(path) else {
        return self.queue.async { self.send(connection, status: 404, headers: [:], body: nil, keepAlive: keepAlive) }
      }
      var body = response.body
      var status = 200
      var headers = ["Content-Type": response.mime, "Accept-Ranges": "bytes", "Cache-Control": "no-cache"]
      if let range {
        guard let (from, to) = range.resolve(body.count) else {
          headers["Content-Range"] = "bytes */\(body.count)"
          return self.queue.async { self.send(connection, status: 416, headers: headers, body: nil, keepAlive: keepAlive) }
        }
        headers["Content-Range"] = "bytes \(from)-\(to)/\(body.count)"
        body = body.subdata(in: from..<(to + 1))
        status = 206
      }
      self.queue.async { self.send(connection, status: status, headers: headers, body: body, keepAlive: keepAlive, head: head) }
    }
  }

  /// The packager for browsers, made on first use (blocking; called on the work queue).
  private func browserPackager() -> NativeHlsPackager? {
    packagerLock.lock()
    defer { packagerLock.unlock() }
    if let packager { return packager }
    if packagerFailed { return nil }
    guard let source = NativeHlsSource.open(content.fileURL)
    else {
      packagerFailed = true
      return nil
    }
    let made = NativeHlsPackager(source: source, preferredAudio: nil, preferredSubtitle: nil, receiver: .browser)
    guard made.prepare() else {
      packagerFailed = true
      return nil
    }
    packager = made
    return made
  }

  // MARK: - Watch together (server-sent events)

  private func startEvents(_ connection: NWConnection, token: String) {
    let key = ObjectIdentifier(connection)
    eventClients[key] = (connection, token)
    writeHead(connection, status: 200, headers: [
      "Content-Type": "text/event-stream", "Cache-Control": "no-store", "X-Accel-Buffering": "no",
    ], keepAlive: false)
    connection.send(content: Data(stateEvent().utf8), completion: .contentProcessed { _ in })
    publishViewers()
  }

  private func stateEvent() -> String {
    var state = playback
    state["at"] = nowMs()
    state["control"] = allowControl
    let data = (try? JSONSerialization.data(withJSONObject: state)) ?? Data("{}".utf8)
    return "event: state\ndata: \(String(decoding: data, as: UTF8.self))\n\n"
  }

  private func broadcastState() { broadcast(stateEvent()) }

  private func broadcast(_ text: String) {
    let data = Data(text.utf8)
    for (_, client) in eventClients {
      client.connection.send(content: data, completion: .contentProcessed { _ in })
    }
  }

  private func publishViewers() {
    let watching = Set(eventClients.values.map(\.token))
    let list: [[String: Any]] = viewers.map { token, viewer in
      ["id": viewer.id, "name": viewer.name, "kind": viewer.kind, "following": watching.contains(token)]
    }.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
    emit(["type": "viewers", "viewers": list])
  }

  private func emit(_ event: [String: Any]) {
    let handler = onEvent
    DispatchQueue.main.async { handler?(event) }
  }

  /// Milliseconds on the host's monotonic clock (the shared time base of Watch together).
  private func nowMs() -> Int {
    Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
  }

  // MARK: - Writing

  private func writeHead(_ connection: NWConnection, status: Int, headers: [String: String], keepAlive: Bool) {
    var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
    var all = headers
    all["Connection"] = keepAlive ? "keep-alive" : "close"
    all["Access-Control-Allow-Origin"] = "*"
    for (name, value) in all.sorted(by: { $0.key < $1.key }) { text += "\(name): \(value)\r\n" }
    text += "\r\n"
    connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
  }

  private func send(_ connection: NWConnection, status: Int, headers: [String: String], body: Data?, keepAlive: Bool,
                    head: Bool = false) {
    var all = headers
    all["Content-Length"] = String(body?.count ?? 0)
    writeHead(connection, status: status, headers: all, keepAlive: keepAlive)
    if let body, !head, !body.isEmpty {
      connection.send(content: body, completion: .contentProcessed { [weak self] _ in
        self?.queue.async { self?.next(connection, keepAlive: keepAlive) }
      })
    } else {
      next(connection, keepAlive: keepAlive)
    }
  }

  private func sendJson(_ connection: NWConnection, _ object: [String: Any], keepAlive: Bool) {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    send(connection, status: 200, headers: ["Content-Type": "application/json", "Cache-Control": "no-store"],
         body: data, keepAlive: keepAlive)
  }

  // MARK: - Helpers

  static func randomToken() -> String {
    var bytes = [UInt8](repeating: 0, count: 16)
    if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
      bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  /// [name] as one percent-encoded path component.
  static func pathComponent(_ name: String) -> String {
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/?#")
    return name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "file"
  }

  private static func json(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private static func mime(_ ext: String) -> String {
    switch ext.lowercased() {
    case "mp4", "m4v": return "video/mp4"
    case "mov": return "video/quicktime"
    case "mkv": return "video/x-matroska"
    case "webm": return "video/webm"
    case "mp3": return "audio/mpeg"
    case "m4a": return "audio/mp4"
    case "flac": return "audio/flac"
    case "wav": return "audio/wav"
    default: return "application/octet-stream"
    }
  }

  private static func reason(_ status: Int) -> String {
    switch status {
    case 200: return "OK"
    case 204: return "No Content"
    case 206: return "Partial Content"
    case 400: return "Bad Request"
    case 403: return "Forbidden"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 408: return "Request Timeout"
    case 416: return "Range Not Satisfiable"
    default: return "Error"
    }
  }

  // MARK: - Requests

  private struct Request {
    let method: String
    let path: String
    let keepAlive: Bool
    let range: ByteRange?
    let contentLength: Int

    init?(_ head: Data) {
      guard let text = String(data: head, encoding: .utf8) else { return nil }
      let lines = text.components(separatedBy: "\r\n")
      let first = lines[0].split(separator: " ")
      guard first.count >= 3 else { return nil }
      method = String(first[0])
      var target = String(first[1])
      if let q = target.firstIndex(of: "?") { target = String(target[..<q]) }
      path = target
      var headers: [String: String] = [:]
      for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      }
      let connection = headers["connection"]?.lowercased()
      keepAlive = first[2] == "HTTP/1.1" ? connection != "close" : connection == "keep-alive"
      range = headers["range"].flatMap(ByteRange.init)
      contentLength = headers["content-length"].flatMap(Int.init) ?? 0
    }
  }

  private struct ByteRange {
    let start: Int?
    let end: Int?

    init?(_ header: String) {
      guard header.hasPrefix("bytes=") else { return nil }
      let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
      let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
      guard bounds.count == 2 else { return nil }
      start = Int(bounds[0])
      end = Int(bounds[1])
      if start == nil && end == nil { return nil }
    }

    /// Inclusive bounds within [total] bytes, or nil when unsatisfiable.
    func resolve(_ total: Int) -> (Int, Int)? {
      guard total > 0 else { return nil }
      if let start {
        guard start < total else { return nil }
        return (start, min(end ?? total - 1, total - 1))
      }
      guard let end, end > 0 else { return nil }
      return (max(0, total - end), total - 1)
    }
  }
}
