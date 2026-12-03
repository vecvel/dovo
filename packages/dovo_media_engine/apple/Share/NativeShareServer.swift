// OWNER: SHR-01, SHR-02, SHR-06, SHR-09
//
// Share on Wi-Fi (docs/v1.2/BUILD_PLAN.md §1C, docs/v1.2/player/ENGINE_TODO.md §3B): Dovo's own
// HTTP/1.1 server on Network.framework that shares a set of files (one video, a photo or an album,
// a document, or a mixed selection) with people on the same network.
//
// - Nearby Dovo devices find the share with Bonjour (`_dovo-share._tcp`; the TXT record carries the
//   title, the kind, the number of items and a single video's duration, never a token) and ask to
//   join with `POST /join`. The host's person allows or declines; an allowed device gets its own
//   viewer token and the list of items.
// - People without Dovo scan a QR code (or open the link): it carries the link token, which serves
//   the browser page; the page opens its own session (its own viewer token) with `POST <link>/session`.
// - With a viewer token: `info` (JSON: the items), `i/<n>/<name>` (item n as it is: byte ranges,
//   ETag and If-Range for resumed downloads, `?dl=1` saves it under its own name), `t/<n>.jpg` (its
//   preview), `p/<n>.jpg` (a photo as a large JPEG for browsers without its format), `hls/<n>/…`
//   (a video through the HLS packager for browsers: 8-bit H.264 and stereo AAC, made on first use),
//   `z/<title>.zip` (every item in one stored zip, streamed, with ranges), and for one shared video
//   `clock`, `events` (server-sent events: the host's playback state) and `POST request` (a viewer
//   asks to play, pause or seek when the host lets viewers control): Watch together.
//
// Wi-Fi and Ethernet only (never cellular); a random port; tokens are 128-bit random. One queue
// owns the state; file reads, previews and packager answers run on a concurrent queue. Nothing is
// logged (rule 30).

import CommonCrypto
import Foundation
import Network
import Security

public final class NativeShareServer {
  /// The Bonjour service type.
  static let serviceType = "_dovo-share._tcp"

  /// One shared file.
  public struct Item {
    /// What kind of file it is: the browser page and the other Dovo pick a viewer by it.
    public enum Kind: String {
      case video, photo, document
    }

    let fileURL: URL
    /// The file's own name: what a download saves it as.
    let name: String
    let kind: Kind
    let durationMs: Int

    public init(fileURL: URL, name: String? = nil, kind: Kind, durationMs: Int = 0) {
      self.fileURL = fileURL
      let given = name?.trimmingCharacters(in: .whitespaces) ?? ""
      self.name = given.isEmpty ? fileURL.lastPathComponent : given
      self.kind = kind
      self.durationMs = durationMs
    }
  }

  /// What the share serves.
  public struct Content {
    let title: String
    let items: [Item]
    /// True only when sharing a single video actively playing in the host's player.
    let watchTogether: Bool

    public init(title: String, items: [Item], watchTogether: Bool = false) {
      self.title = title
      self.items = items
      self.watchTogether = watchTogether
    }

    /// One video actively playing on the host: viewers can watch it together.
    var watchable: Bool { watchTogether && items.count == 1 && items[0].kind == .video }

    /// The share's kind for Bonjour and joins: the kind of a single item, else "set".
    var kind: String { items.count == 1 ? items[0].kind.rawValue : "set" }
  }

  /// A person watching: a Dovo device that joined, or a browser session.
  struct Viewer {
    let id: String
    let name: String
    let kind: String // "dovo" | "browser"
  }

  /// A shared file's facts, read once when the share starts.
  private struct File {
    let item: Item
    let size: Int
    let etag: String
    let modified: String
    let mime: String

    /// The item's path below a viewer's base: `i/<index>/<name>`.
    func path(_ index: Int) -> String { "i/\(index)/\(NativeShareServer.pathComponent(item.name))" }
  }

  /// Events for the app (on the main queue): `joinRequest` {id, name}, `viewers` {viewers},
  /// `viewerRequest` {action, position, viewer}, `stopped` {}.
  public var onEvent: (([String: Any]) -> Void)?

  private let content: Content
  private let files: [File]
  private let hostName: String
  private let queue = DispatchQueue(label: "dovo.share.server", qos: .userInitiated)
  private let work = DispatchQueue(label: "dovo.share.work", qos: .userInitiated, attributes: .concurrent)
  private var listener: NWListener?
  private var connections: [ObjectIdentifier: NWConnection] = [:]
  private(set) var linkToken: String
  private let preferredPort: UInt16
  /// This share's id in its Bonjour record (so this device's own Nearby list leaves it out).
  public let shareId = String(NativeShareServer.randomToken().prefix(12))
  private var viewers: [String: Viewer] = [:] // by viewer token
  private var eventClients: [ObjectIdentifier: (connection: NWConnection, token: String)] = [:]
  private var pendingJoins: [String: (connection: NWConnection, name: String, keepAlive: Bool)] = [:]
  private var base: URL?
  private var watchTogetherActive: Bool
  private var allowControl = false
  private var playback: [String: Any] = ["playing": false, "position": 0, "rate": 1.0, "seq": 0]
  private var heartbeat: DispatchSourceTimer?
  /// The HLS packager of the video a browser watches (one at a time) and the videos it can't stream.
  private let packagerLock = NSLock()
  private var packager: (index: Int, packager: NativeHlsPackager)?
  private var packagerFailed = Set<Int>()
  private let zipLock = NSLock()
  private var zipArchive: NativeShareZip?
  private let previews = NSCache<NSNumber, NSData>()
  private let started = DispatchTime.now()

  public init(content: Content, hostName: String) {
    self.content = content
    self.watchTogetherActive = content.watchable
    self.hostName = String(hostName.prefix(60))
    let (stableToken, stablePort) = Self.stableIdentity(for: content.items)
    self.linkToken = stableToken
    self.preferredPort = stablePort
    files = content.items.map { item in
      let attributes = try? FileManager.default.attributesOfItem(atPath: item.fileURL.path)
      let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
      let date = attributes?[.modificationDate] as? Date ?? Date()
      let stamp = Int(date.timeIntervalSince1970 * 1000)
      return File(item: item, size: size, etag: "\"\(String(size, radix: 16))-\(String(stamp, radix: 16))\"",
                  modified: Self.httpDate(date), mime: Self.mime((item.name as NSString).pathExtension))
    }
    previews.countLimit = 400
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
    let initialPort = NWEndpoint.Port(rawValue: preferredPort) ?? .any
    queue.async { self.open(port: initialPort, advertise: true, first: completion) }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 5, repeating: 5)
    // A named event, not a comment: browsers only show events to the page, which watches for them.
    timer.setEventHandler { [weak self] in self?.broadcast("event: ping\ndata: 1\n\n") }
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
      txt["v"] = "2"
      txt["i"] = shareId
      txt["t"] = String(content.title.prefix(80))
      txt["k"] = content.kind
      txt["n"] = String(content.items.count)
      if content.watchable { txt["d"] = String(content.items[0].durationMs) }
      txt["w"] = watchTogetherActive ? "1" : "0"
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
          self.open(port: self.port ?? port, advertise: false, first: first)
          self.emit(["type": "nearbyUnavailable"])
        } else if port != .any, first != nil {
          // Preferred port was busy or rejected: retry immediately on any free port.
          self.open(port: .any, advertise: self.advertising, first: first)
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
      self.packager?.packager.stop()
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
      var body = self.summary()
      body["base"] = "\(base.absoluteString)\(token)/"
      body["watch"] = self.watchTogetherActive
      if self.content.items.count == 1 && self.content.items[0].kind == .video {
        body["file"] = self.files[0].path(0)
        body["durationMs"] = self.content.items[0].durationMs
      }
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

  /// Turns Watch together on or off while keeping the file share running (e.g. when the host exits
  /// the player).
  public func setWatchTogether(_ active: Bool) {
    queue.async {
      let next = active && self.content.items.count == 1 && self.content.items[0].kind == .video
      guard next != self.watchTogetherActive else { return }
      self.watchTogetherActive = next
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

  // MARK: - The items as JSON

  /// The share's title, kind and items (the paths below a viewer's base).
  private func summary() -> [String: Any] {
    [
      "title": content.title,
      "kind": content.kind,
      "host": hostName,
      "items": files.enumerated().map { index, file in itemJson(index, file) },
      "zip": "z/\(Self.pathComponent(NativeShareZip.clean(content.title))).zip",
    ]
  }

  private func itemJson(_ index: Int, _ file: File) -> [String: Any] {
    let item = file.item
    let ext = (item.name as NSString).pathExtension.lowercased()
    var json: [String: Any] = [
      "index": index, "name": item.name, "kind": item.kind.rawValue, "mime": file.mime, "size": file.size,
      "file": file.path(index), "thumb": "t/\(index).jpg",
    ]
    switch item.kind {
    case .video:
      json["durationMs"] = item.durationMs
      json["hls"] = "hls/\(index)/master.m3u8"
    case .photo:
      // What a browser shows: the file itself in the formats every browser reads, else a JPEG.
      json["show"] = Self.webImages.contains(ext) ? file.path(index) : "p/\(index).jpg"
    case .document:
      if Self.inlineDocuments.contains(ext) { json["show"] = file.path(index) }
    }
    return json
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
    if keepAlive { return receive(connection, buffer: Data()) }
    // Closes once what was queued has gone out (a bare cancel could drop a 403 not yet sent).
    connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { _ in connection.cancel() })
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
    let rest = Array(parts.dropFirst(2))
    let path = rest.joined(separator: "/")
    // The link token: the browser page and opening a session.
    if token == linkToken {
      if request.method == "POST", path == "session" {
        let name = (Self.json(body)?["name"] as? String).map { String($0.prefix(60)) } ?? "Guest"
        let viewerToken = Self.randomToken()
        viewers[viewerToken] = Viewer(id: Self.randomToken(), name: name.isEmpty ? "Guest" : name, kind: "browser")
        publishViewers()
        return sendJson(connection, ["token": viewerToken], keepAlive: keepAlive)
      }
      if path.isEmpty, request.method == "GET" || request.method == "HEAD" {
        return send(connection, status: 200, headers: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store"],
                    body: Data(NativeSharePage.html(title: content.title).utf8), keepAlive: keepAlive, head: request.method == "HEAD")
      }
      return send(connection, status: 404, headers: [:], body: nil, keepAlive: keepAlive)
    }
    guard let viewer = viewers[token] else {
      return send(connection, status: 403, headers: [:], body: nil, keepAlive: false)
    }
    let head = request.method == "HEAD"
    switch (request.method, rest.first ?? "") {
    case ("GET", "info"):
      var info = summary()
      info["watch"] = watchTogetherActive
      info["control"] = allowControl
      info["viewer"] = viewer.name
      info["timelineOffset"] = Double(NativeHlsTimeline.offsetNs) / 1e9
      sendJson(connection, info, keepAlive: keepAlive)
    case ("GET", "clock"):
      sendJson(connection, ["now": nowMs()], keepAlive: keepAlive)
    case ("GET", "events"):
      startEvents(connection, token: token)
    case ("POST", "request"):
      let message = Self.json(body) ?? [:]
      if allowControl, watchTogetherActive, let action = message["action"] as? String, ["play", "pause", "seek"].contains(action) {
        emit(["type": "viewerRequest", "action": action, "position": message["position"] as? Int ?? -1, "viewer": viewer.name])
        send(connection, status: 204, headers: [:], body: nil, keepAlive: keepAlive)
      } else {
        send(connection, status: 403, headers: [:], body: nil, keepAlive: keepAlive)
      }
    case ("GET", "i"), ("HEAD", "i"):
      guard rest.count >= 3, let index = Int(rest[1]), files.indices.contains(index) else { return notFound(connection, keepAlive) }
      serveFile(connection, index: index, request: request, head: head)
    case ("GET", "t"), ("HEAD", "t"), ("GET", "p"), ("HEAD", "p"):
      guard rest.count == 2, let index = Int(rest[1].replacingOccurrences(of: ".jpg", with: "")), files.indices.contains(index)
      else { return notFound(connection, keepAlive) }
      servePicture(connection, index: index, large: rest[0] == "p", keepAlive: keepAlive, head: head)
    case ("GET", "hls"), ("HEAD", "hls"):
      guard rest.count >= 3, let index = Int(rest[1]), files.indices.contains(index), files[index].item.kind == .video
      else { return notFound(connection, keepAlive) }
      serveHls(connection, index: index, path: rest.dropFirst(2).joined(separator: "/"), range: request.range,
               keepAlive: keepAlive, head: head)
    case ("GET", "z"), ("HEAD", "z"):
      serveZip(connection, request: request, head: head)
    case ("GET", _), ("HEAD", _):
      notFound(connection, keepAlive)
    default:
      send(connection, status: 405, headers: ["Allow": "GET, HEAD, POST"], body: nil, keepAlive: keepAlive)
    }
  }

  private func notFound(_ connection: NWConnection, _ keepAlive: Bool) {
    send(connection, status: 404, headers: [:], body: nil, keepAlive: keepAlive)
  }

  // MARK: - Files, streamed

  private static let chunk = 256 * 1024

  private func serveFile(_ connection: NWConnection, index: Int, request: Request, head: Bool) {
    let file = files[index]
    let keepAlive = request.keepAlive
    let download = request.query["dl"] == "1"
    let ext = (file.item.name as NSString).pathExtension.lowercased()
    var headers = ["Content-Type": file.mime, "Accept-Ranges": "bytes", "ETag": file.etag,
                   "Last-Modified": file.modified, "Cache-Control": "private, max-age=3600"]
    if download {
      headers["Content-Disposition"] = Self.attachment(file.item.name)
    } else if Self.textDocuments.contains(ext) {
      // Shown in the page as text, whatever the format's own type would make the browser do.
      headers["Content-Type"] = "text/plain; charset=utf-8"
    } else if Self.scriptableDocuments.contains(ext) {
      // A shared web page or drawing shows, but its scripts never run on the share's origin.
      headers["Content-Security-Policy"] = "sandbox"
    }
    headers["X-Content-Type-Options"] = "nosniff"
    let range = request.ifRange.map { $0 == file.etag || $0 == file.modified } ?? true ? request.range : nil
    stream(connection, total: file.size, range: range, headers: headers, keepAlive: keepAlive, head: head) { from, to in
      guard let handle = try? FileHandle(forReadingFrom: file.item.fileURL) else { return nil }
      try? handle.seek(toOffset: UInt64(from))
      var left = to - from + 1
      return {
        guard left > 0, let data = try? handle.read(upToCount: min(Self.chunk, left)), !data.isEmpty else {
          try? handle.close()
          return nil
        }
        left -= data.count
        if left == 0 { try? handle.close() }
        return data
      }
    }
  }

  /// Every item in one zip (Download all in the browser).
  private func serveZip(_ connection: NWConnection, request: Request, head: Bool) {
    work.async { [weak self] in
      guard let self else { return }
      let zip = self.archive()
      var headers = ["Content-Type": "application/zip", "Accept-Ranges": "bytes", "ETag": zip.etag,
                     "Content-Disposition": Self.attachment("\(NativeShareZip.clean(self.content.title)).zip"),
                     "Cache-Control": "no-store"]
      headers["X-Content-Type-Options"] = "nosniff"
      let range = request.ifRange.map { $0 == zip.etag } ?? true ? request.range : nil
      self.queue.async {
        self.stream(connection, total: Int(zip.length), range: range, headers: headers, keepAlive: request.keepAlive,
                    head: head) { from, to in
          zip.reader(from: UInt64(from), to: UInt64(to), chunk: Self.chunk)
        }
      }
    }
  }

  private func archive() -> NativeShareZip {
    zipLock.lock()
    defer { zipLock.unlock() }
    if let zipArchive { return zipArchive }
    let made = NativeShareZip(files: content.items.map { ($0.fileURL, $0.name) })
    zipArchive = made
    return made
  }

  /// Answers with [total] bytes (or the [range] of them) that [open] reads: `open(from, to)` gives
  /// a reader that returns the next piece on each call and nil at the end. On [queue].
  private func stream(_ connection: NWConnection, total: Int, range: ByteRange?, headers: [String: String],
                      keepAlive: Bool, head: Bool, open: @escaping (Int, Int) -> (() -> Data?)?) {
    var headers = headers
    var from = 0, to = total - 1, status = 200
    if let range {
      guard let resolved = range.resolve(total) else {
        headers["Content-Range"] = "bytes */\(total)"
        return send(connection, status: 416, headers: headers, body: nil, keepAlive: keepAlive)
      }
      (from, to) = resolved
      status = 206
      headers["Content-Range"] = "bytes \(from)-\(to)/\(total)"
    }
    let length = max(0, to - from + 1)
    headers["Content-Length"] = String(length)
    if head || length == 0 {
      writeHead(connection, status: status, headers: headers, keepAlive: keepAlive)
      return next(connection, keepAlive: keepAlive)
    }
    work.async { [weak self] in
      guard let self else { return }
      guard let read = open(from, to) else {
        return self.queue.async { self.notFound(connection, keepAlive) }
      }
      self.queue.async {
        self.writeHead(connection, status: status, headers: headers, keepAlive: keepAlive)
        self.pump(connection, read: read, remaining: length, keepAlive: keepAlive)
      }
    }
  }

  /// Sends what [read] gives, each piece after the last one left (so a slow viewer never fills
  /// memory); a short read closes the connection (the client sees a short body and resumes).
  private func pump(_ connection: NWConnection, read: @escaping () -> Data?, remaining: Int, keepAlive: Bool) {
    work.async { [weak self] in
      let data = autoreleasepool { read() }
      guard let self, let data, !data.isEmpty else {
        self?.queue.async { connection.cancel() }
        return
      }
      let left = remaining - data.count
      self.queue.async { [weak self] in
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
          guard let self else { return }
          if error != nil || left <= 0 {
            if error != nil { connection.cancel() } else { self.next(connection, keepAlive: keepAlive) }
            return
          }
          self.pump(connection, read: read, remaining: left, keepAlive: keepAlive)
        })
      }
    }
  }

  // MARK: - Pictures

  /// An item's preview ([large] false, kept in memory) or a photo as a large JPEG ([large]).
  private func servePicture(_ connection: NWConnection, index: Int, large: Bool, keepAlive: Bool, head: Bool) {
    let item = files[index].item
    work.async { [weak self] in
      guard let self else { return }
      var data: Data?
      if large {
        data = item.kind == .photo ? NativeShareImages.photo(item.fileURL, size: 2560) : nil
      } else if let kept = self.previews.object(forKey: NSNumber(value: index)) {
        data = kept as Data
      } else {
        data = NativeShareImages.preview(of: item.fileURL, kind: item.kind, size: 480)
        if let data { self.previews.setObject(data as NSData, forKey: NSNumber(value: index)) }
      }
      self.queue.async {
        guard let data else { return self.notFound(connection, keepAlive) }
        self.send(connection, status: 200, headers: ["Content-Type": "image/jpeg", "Cache-Control": "private, max-age=3600"],
                  body: data, keepAlive: keepAlive, head: head)
      }
    }
  }

  // MARK: - HLS for browsers

  private func serveHls(_ connection: NWConnection, index: Int, path: String, range: ByteRange?, keepAlive: Bool, head: Bool) {
    work.async { [weak self] in
      guard let self else { return }
      guard let packager = self.browserPackager(index), let response = packager.respond(path) else {
        return self.queue.async { self.notFound(connection, keepAlive) }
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

  /// The packager of video [index] for browsers, made on first use; the one of the video watched
  /// before stops (blocking; called on the work queue).
  private func browserPackager(_ index: Int) -> NativeHlsPackager? {
    packagerLock.lock()
    defer { packagerLock.unlock() }
    if let packager, packager.index == index { return packager.packager }
    if packagerFailed.contains(index) { return nil }
    guard let source = NativeHlsSource.open(files[index].item.fileURL) else {
      packagerFailed.insert(index)
      return nil
    }
    let made = NativeHlsPackager(source: source, preferredAudio: nil, preferredSubtitle: nil, receiver: .browser)
    guard made.prepare() else {
      packagerFailed.insert(index)
      return nil
    }
    packager?.packager.stop()
    packager = (index, made)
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
    state["watch"] = watchTogetherActive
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

  /// Derives a sticky 128-bit link token and preferred port from a persisted per-device secret
  /// and the shared items' paths/names so re-sharing the same file(s) keeps the same URL.
  private static func stableIdentity(for items: [Item]) -> (token: String, port: UInt16) {
    let key = "dovo.share.secret"
    let defaults = UserDefaults.standard
    let secret: String
    if let existing = defaults.string(forKey: key), existing.count >= 32 {
      secret = existing
    } else {
      secret = randomToken()
      defaults.set(secret, forKey: key)
    }
    var material = secret
    for item in items {
      material += "\n\(item.kind.rawValue):\(item.name):\(item.fileURL.path)"
    }
    let data = Data(material.utf8)
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBytes { raw in
      _ = CC_SHA256(raw.baseAddress, CC_LONG(data.count), &digest)
    }
    let token = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    let rawPort = UInt16(digest[16]) << 8 | UInt16(digest[17])
    let port = UInt16(49152 + Int(rawPort % 15000))
    return (token, port)
  }

  /// [name] as one percent-encoded path component.
  static func pathComponent(_ name: String) -> String {
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/?#;")
    return name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "file"
  }

  /// A Content-Disposition that saves the response as [name] (RFC 6266: an ASCII fallback and the
  /// UTF-8 name).
  static func attachment(_ name: String) -> String {
    let ascii = String(name.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 && $0 != "\"" && $0 != "\\" ? Character($0) : "_" })
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "!#$&+-.^_`|~")
    let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ascii
    return "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"
  }

  private static func json(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private static let httpDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "GMT")
    f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return f
  }()

  static func httpDate(_ date: Date) -> String { httpDateFormatter.string(from: date) }

  /// Image formats every current browser shows as they are.
  static let webImages: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "avif", "bmp", "svg"]
  /// Documents a browser shows in the page.
  static let inlineDocuments: Set<String> = ["pdf", "txt", "text", "md", "markdown", "csv", "tsv", "log", "json",
                                             "xml", "srt", "vtt", "html", "htm", "svg"]
  /// Documents shown as plain text.
  static let textDocuments: Set<String> = ["txt", "text", "md", "markdown", "csv", "tsv", "log", "json", "xml", "srt", "vtt"]
  /// Documents that could run scripts: served in a sandbox.
  static let scriptableDocuments: Set<String> = ["html", "htm", "svg", "xhtml"]

  static func mime(_ ext: String) -> String { mimeTypes[ext.lowercased()] ?? "application/octet-stream" }

  private static let mimeTypes: [String: String] = [
    "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "mkv": "video/x-matroska", "webm": "video/webm",
    "avi": "video/x-msvideo", "ts": "video/mp2t", "m2ts": "video/mp2t", "mts": "video/mp2t", "mpg": "video/mpeg",
    "mpeg": "video/mpeg", "3gp": "video/3gpp", "wmv": "video/x-ms-wmv", "flv": "video/x-flv", "ogv": "video/ogg",
    "mp3": "audio/mpeg", "m4a": "audio/mp4", "flac": "audio/flac", "wav": "audio/wav",
    "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif", "webp": "image/webp",
    "avif": "image/avif", "bmp": "image/bmp", "svg": "image/svg+xml", "heic": "image/heic", "heif": "image/heif",
    "tif": "image/tiff", "tiff": "image/tiff", "dng": "image/x-adobe-dng",
    "pdf": "application/pdf", "txt": "text/plain; charset=utf-8", "text": "text/plain; charset=utf-8",
    "md": "text/markdown; charset=utf-8", "markdown": "text/markdown; charset=utf-8", "csv": "text/csv; charset=utf-8",
    "tsv": "text/tab-separated-values; charset=utf-8", "log": "text/plain; charset=utf-8", "json": "application/json",
    "xml": "application/xml", "srt": "text/plain; charset=utf-8", "vtt": "text/vtt; charset=utf-8",
    "html": "text/html; charset=utf-8", "htm": "text/html; charset=utf-8", "xhtml": "application/xhtml+xml",
    "rtf": "application/rtf", "epub": "application/epub+zip", "zip": "application/zip",
    "doc": "application/msword", "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "xls": "application/vnd.ms-excel", "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "ppt": "application/vnd.ms-powerpoint",
    "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    "odt": "application/vnd.oasis.opendocument.text", "ods": "application/vnd.oasis.opendocument.spreadsheet",
    "odp": "application/vnd.oasis.opendocument.presentation", "pages": "application/vnd.apple.pages",
    "numbers": "application/vnd.apple.numbers", "key": "application/vnd.apple.keynote",
  ]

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

  struct Request {
    let method: String
    let path: String
    let query: [String: String]
    let keepAlive: Bool
    let range: ByteRange?
    let ifRange: String?
    let contentLength: Int

    init?(_ head: Data) {
      guard let text = String(data: head, encoding: .utf8) else { return nil }
      let lines = text.components(separatedBy: "\r\n")
      let first = lines[0].split(separator: " ")
      guard first.count >= 3 else { return nil }
      method = String(first[0])
      var target = String(first[1])
      var query: [String: String] = [:]
      if let q = target.firstIndex(of: "?") {
        for pair in target[target.index(after: q)...].split(separator: "&") {
          let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
          query[kv[0]] = kv.count > 1 ? kv[1] : ""
        }
        target = String(target[..<q])
      }
      path = target
      self.query = query
      var headers: [String: String] = [:]
      for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      }
      let connection = headers["connection"]?.lowercased()
      keepAlive = first[2] == "HTTP/1.1" ? connection != "close" : connection == "keep-alive"
      range = headers["range"].flatMap(ByteRange.init)
      ifRange = headers["if-range"]
      contentLength = headers["content-length"].flatMap(Int.init) ?? 0
    }
  }

  struct ByteRange {
    let start: Int?
    let end: Int?

    init?(_ header: String) {
      guard header.hasPrefix("bytes=") else { return nil }
      let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
      let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
      guard bounds.count == 2 else { return nil }
      start = Int(bounds[0].trimmingCharacters(in: .whitespaces))
      end = Int(bounds[1].trimmingCharacters(in: .whitespaces))
      if start == nil && end == nil { return nil }
    }

    /// Inclusive bounds within [total] bytes, or nil when unsatisfiable.
    func resolve(_ total: Int) -> (Int, Int)? {
      guard total > 0 else { return nil }
      if let start {
        guard start < total, end.map({ $0 >= start }) ?? true else { return nil }
        return (start, min(end ?? total - 1, total - 1))
      }
      guard let end, end > 0 else { return nil }
      return (max(0, total - end), total - 1)
    }
  }
}

