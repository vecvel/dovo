// OWNER: SHR-02, SHR-04, SHR-09
//
// Share on Wi-Fi, the watching side (docs/v1.2/BUILD_PLAN.md §1C): finds the shares on the network
// with Bonjour (`_dovo-share._tcp`) and asks a host to join (`POST /join`, answered once the host's
// person allows or declines, or after a minute). An allowed join returns the viewer's own base URL
// and the shared items; the app then plays `<base><file>` with the native engine and follows
// `<base>events` for Watch together (one video), or lists the items to open and save (photos,
// documents and sets). Main queue in and out; nothing is logged (rule 30).

import Foundation
import Network

public final class NativeShareBrowser {
  public struct Share {
    public let id: String
    public let host: String
    public let title: String
    public let durationMs: Int
    /// "video", "photo", "document" or "set".
    public let kind: String
    public let count: Int
  }

  public init() {}

  /// The shares found (main queue), this device's own share left out.
  public var onChange: (([Share]) -> Void)?
  /// The id of this device's own share, if it shares now.
  public var ownShareId: String? { didSet { publish() } }

  private var browser: NWBrowser?
  private var results: [String: NWBrowser.Result] = [:]
  private let queue = DispatchQueue(label: "dovo.share.browse", qos: .userInitiated)

  public func start() {
    guard browser == nil else { return }
    let parameters = NWParameters.tcp
    #if os(iOS)
    parameters.prohibitedInterfaceTypes = [.cellular]
    #endif
    let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NativeShareServer.serviceType, domain: nil), using: parameters)
    browser.browseResultsChangedHandler = { [weak self] results, _ in
      DispatchQueue.main.async {
        guard let self else { return }
        self.results = [:]
        for result in results {
          if case .service(let name, _, _, _) = result.endpoint { self.results[name] = result }
        }
        self.publish()
      }
    }
    browser.start(queue: queue)
    self.browser = browser
  }

  public func stop() {
    browser?.cancel()
    browser = nil
    results = [:]
  }

  private func publish() {
    let shares: [Share] = results.compactMap { name, result in
      var txt: [String: String] = [:]
      if case .bonjour(let record) = result.metadata { txt = record.dictionary }
      if let own = ownShareId, txt["i"] == own { return nil }
      return Share(id: name, host: name, title: txt["t"] ?? "", durationMs: Int(txt["d"] ?? "") ?? 0,
                   kind: txt["k"] ?? "video", count: Int(txt["n"] ?? "") ?? 1)
    }.sorted { $0.host < $1.host }
    onChange?(shares)
  }

  /// Asks the host of share [id] to let [name] watch; [completion] gets the host's answer (base URL,
  /// title, kind and items; a single video's file path and duration), or nil when declined, timed
  /// out or unreachable.
  public func join(_ id: String, name: String, completion: @escaping ([String: Any]?) -> Void) {
    guard let endpoint = results[id]?.endpoint else { return completion(nil) }
    let connection = NWConnection(to: endpoint, using: .tcp)
    let body = (try? JSONSerialization.data(withJSONObject: ["name": name])) ?? Data()
    var request = Data("POST /join HTTP/1.1\r\nHost: dovo\r\nContent-Type: application/json\r\n".utf8)
    request.append(Data("Content-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8))
    request.append(body)
    var buffer = Data()
    var finished = false
    let finish: ([String: Any]?) -> Void = { result in
      guard !finished else { return }
      finished = true
      connection.cancel()
      DispatchQueue.main.async { completion(result) }
    }
    func read() {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
        if let data { buffer.append(data) }
        if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
          let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
          let status = head.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
          let length = head.components(separatedBy: "\r\n").compactMap { line -> Int? in
            line.lowercased().hasPrefix("content-length:") ? Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) : nil
          }.first ?? 0
          let bodyData = buffer[end.upperBound...]
          if status != 200 { return finish(nil) }
          if bodyData.count >= length {
            let json = (try? JSONSerialization.jsonObject(with: Data(bodyData.prefix(length)))) as? [String: Any]
            return finish(json)
          }
        }
        if complete || error != nil { return finish(nil) }
        read()
      }
    }
    connection.stateUpdateHandler = { state in
      switch state {
      case .ready:
        connection.send(content: request, completion: .contentProcessed { _ in read() })
      case .failed, .cancelled:
        finish(nil)
      default:
        break
      }
    }
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + 75) { finish(nil) }
  }
}
