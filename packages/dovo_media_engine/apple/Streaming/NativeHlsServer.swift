// OWNER: NAT-05
//
// Dovo's own HTTP/1.1 server for the HLS packager (AirPlay to a TV, docs/v1.2/player/NATIVE_ENGINE.md
// step 4), on Network.framework. The TV fetches playlists and segments from the phone, so the URL
// carries the phone's Wi-Fi address (never localhost) and a random path token, so nothing else on
// the network can guess it. GET and HEAD only, persistent connections, byte ranges.
//
// It runs only while a cast is on: the cast starts it and stops it. Requests are answered on a
// concurrent queue (a segment may take a moment to make); nothing is logged (rule 30).

import Foundation
import Network
import Security

public final class NativeHlsServer {
  /// Answers a path below the token (nil: 404).
  public typealias Handler = (String) -> NativeHlsPackager.Response?

  private let handler: Handler
  private let token: String
  private let queue = DispatchQueue(label: "dovo.hls.server", qos: .userInitiated)
  private let answerQueue = DispatchQueue(label: "dovo.hls.answer", qos: .userInitiated, attributes: .concurrent)
  private var listener: NWListener?
  private var connections: [ObjectIdentifier: NWConnection] = [:]

  public init(handler: @escaping Handler) {
    self.handler = handler
    var bytes = [UInt8](repeating: 0, count: 16)
    if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
      bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
    }
    token = bytes.map { String(format: "%02x", $0) }.joined()
  }

  /// Starts listening; [completion] gets the stream's base URL (ending in "/"), or nil when no
  /// local network address or port is available. Called on the main queue.
  public func start(_ completion: @escaping (URL?) -> Void) {
    let parameters = NWParameters.tcp
    parameters.allowLocalEndpointReuse = true
    #if os(iOS)
    // The TV is on the Wi-Fi (or Ethernet) network; never listen on cellular.
    parameters.prohibitedInterfaceTypes = [.cellular]
    #endif
    guard let listener = try? NWListener(using: parameters, on: .any) else {
      DispatchQueue.main.async { completion(nil) }
      return
    }
    self.listener = listener
    var reported = false
    listener.stateUpdateHandler = { [weak self] state in
      guard let self, !reported else { return }
      switch state {
      case .ready:
        reported = true
        let url = listener.port.flatMap { port in
          Self.lanAddress().flatMap { URL(string: "http://\($0):\(port.rawValue)/\(self.token)/") }
        }
        DispatchQueue.main.async { completion(url) }
      case .failed, .cancelled:
        reported = true
        DispatchQueue.main.async { completion(nil) }
      default:
        break
      }
    }
    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    listener.start(queue: queue)
  }

  public func stop() {
    queue.async {
      self.listener?.cancel()
      self.listener = nil
      for connection in self.connections.values { connection.cancel() }
      self.connections.removeAll()
    }
  }

  // MARK: - Connections

  private func accept(_ connection: NWConnection) {
    let id = ObjectIdentifier(connection)
    connections[id] = connection
    connection.stateUpdateHandler = { [weak self] state in
      switch state {
      case .failed, .cancelled:
        self?.queue.async { self?.connections[id] = nil }
      default:
        break
      }
    }
    connection.start(queue: queue)
    receive(connection, buffer: Data())
  }

  /// Reads one request head (up to the blank line), answers it, then waits for the next one.
  private func receive(_ connection: NWConnection, buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] content, _, complete, error in
      guard let self else { return }
      var data = buffer
      if let content { data.append(content) }
      if let end = data.range(of: Data("\r\n\r\n".utf8)) {
        let head = data.subdata(in: data.startIndex..<end.lowerBound)
        let rest = data.subdata(in: end.upperBound..<data.endIndex)
        self.answer(head, on: connection, then: rest)
        return
      }
      if error != nil || complete || data.count > 64 * 1024 {
        connection.cancel()
        return
      }
      self.receive(connection, buffer: data)
    }
  }

  private func answer(_ head: Data, on connection: NWConnection, then rest: Data) {
    guard let request = HttpRequest(head) else {
      send(connection, status: 400, headers: [:], body: nil, keepAlive: false, rest: rest)
      return
    }
    guard request.method == "GET" || request.method == "HEAD" else {
      send(connection, status: 405, headers: ["Allow": "GET, HEAD"], body: nil, keepAlive: request.keepAlive, rest: rest)
      return
    }
    let prefix = "/\(token)/"
    guard request.path.hasPrefix(prefix) else {
      send(connection, status: 404, headers: [:], body: nil, keepAlive: request.keepAlive, rest: rest)
      return
    }
    let path = String(request.path.dropFirst(prefix.count))
    answerQueue.async { [weak self] in
      guard let self else { return }
      guard let response = self.handler(path) else {
        self.queue.async { self.send(connection, status: 404, headers: [:], body: nil, keepAlive: request.keepAlive, rest: rest) }
        return
      }
      var headers = ["Content-Type": response.mime, "Accept-Ranges": "bytes", "Cache-Control": "no-cache"]
      let total = response.body.count
      var status = 200
      var body = response.body
      if let range = request.range {
        guard let (from, to) = range.resolve(total) else {
          headers["Content-Range"] = "bytes */\(total)"
          self.queue.async { self.send(connection, status: 416, headers: headers, body: nil, keepAlive: request.keepAlive, rest: rest) }
          return
        }
        status = 206
        headers["Content-Range"] = "bytes \(from)-\(to)/\(total)"
        body = response.body.subdata(in: (response.body.startIndex + from)..<(response.body.startIndex + to + 1))
      }
      headers["Content-Length"] = "\(body.count)"
      let payload = request.method == "HEAD" ? nil : body
      self.queue.async { self.send(connection, status: status, headers: headers, body: payload, keepAlive: request.keepAlive, rest: rest) }
    }
  }

  private func send(_ connection: NWConnection, status: Int, headers: [String: String], body: Data?, keepAlive: Bool, rest: Data) {
    var all = headers
    if all["Content-Length"] == nil { all["Content-Length"] = "\(body?.count ?? 0)" }
    all["Connection"] = keepAlive ? "keep-alive" : "close"
    var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
    for (name, value) in all.sorted(by: { $0.key < $1.key }) { text += "\(name): \(value)\r\n" }
    text += "\r\n"
    var out = Data(text.utf8)
    if let body { out.append(body) }
    connection.send(content: out, completion: .contentProcessed { [weak self] error in
      guard let self, error == nil, keepAlive else {
        connection.cancel()
        return
      }
      if rest.range(of: Data("\r\n\r\n".utf8)) != nil {
        // A pipelined request is already here.
        if let end = rest.range(of: Data("\r\n\r\n".utf8)) {
          self.answer(rest.subdata(in: rest.startIndex..<end.lowerBound), on: connection,
                      then: rest.subdata(in: end.upperBound..<rest.endIndex))
        }
      } else {
        self.receive(connection, buffer: rest)
      }
    })
  }

  private static func reason(_ status: Int) -> String {
    switch status {
    case 200: return "OK"
    case 206: return "Partial Content"
    case 400: return "Bad Request"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 416: return "Range Not Satisfiable"
    default: return "Error"
    }
  }

  // MARK: - Address

  /// The phone's IPv4 address on the local network: Wi-Fi (en0) first, then any other private
  /// address that is up (Ethernet, a hotspot bridge); loopback only on a Mac with nothing else.
  static func lanAddress() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    var candidates: [(name: String, address: String)] = []
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = cursor {
      defer { cursor = entry.pointee.ifa_next }
      let flags = Int32(entry.pointee.ifa_flags)
      guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let address = entry.pointee.ifa_addr,
            address.pointee.sa_family == UInt8(AF_INET) else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
      else { continue }
      candidates.append((String(cString: entry.pointee.ifa_name), String(cString: host)))
    }
    if let wifi = candidates.first(where: { $0.name == "en0" && !$0.address.hasPrefix("169.254.") }) { return wifi.address }
    let isPrivate: (String) -> Bool = { a in
      if a.hasPrefix("10.") || a.hasPrefix("192.168.") { return true }
      let parts = a.split(separator: ".").compactMap { Int($0) }
      return parts.count == 4 && parts[0] == 172 && (16...31).contains(parts[1])
    }
    // Cellular interfaces (pdp_ip*) never qualify.
    if let other = candidates.first(where: { !$0.name.hasPrefix("pdp_ip") && !$0.name.hasPrefix("lo") && isPrivate($0.address) }) {
      return other.address
    }
    #if os(macOS)
    return candidates.first { $0.name.hasPrefix("lo") }?.address
    #else
    return nil
    #endif
  }
}

/// The head of one HTTP/1.1 request.
private struct HttpRequest {
  let method: String
  let path: String
  let keepAlive: Bool
  let range: ByteRange?

  public init?(_ head: Data) {
    guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return nil }
    let lines = text.components(separatedBy: "\r\n")
    let parts = lines.first?.split(separator: " ") ?? []
    guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return nil }
    method = String(parts[0])
    let target = String(parts[1])
    path = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
      .removingPercentEncoding ?? target
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    let connection = headers["connection"]?.lowercased()
    keepAlive = parts[2] == "HTTP/1.1" ? connection != "close" : connection == "keep-alive"
    range = headers["range"].flatMap(ByteRange.init)
  }
}

/// A single `bytes=` range (first-last, first- or -suffix).
private struct ByteRange {
  let first: Int?
  let last: Int?

  public init?(_ header: String) {
    guard header.hasPrefix("bytes="), !header.contains(",") else { return nil }
    let spec = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
    guard spec.count == 2 else { return nil }
    first = Int(spec[0].trimmingCharacters(in: .whitespaces))
    last = Int(spec[1].trimmingCharacters(in: .whitespaces))
    if first == nil && last == nil { return nil }
  }

  /// The inclusive byte span within [total] bytes, nil when unsatisfiable.
  func resolve(_ total: Int) -> (Int, Int)? {
    guard total > 0 else { return nil }
    if let first {
      let end = min(last ?? total - 1, total - 1)
      guard first < total, first <= end else { return nil }
      return (first, end)
    }
    guard let suffix = last, suffix > 0 else { return nil }
    return (max(0, total - suffix), total - 1)
  }
}
