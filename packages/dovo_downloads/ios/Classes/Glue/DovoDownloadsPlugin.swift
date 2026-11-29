// OWNER: LNK-02
//
// The plugin class of dovo_downloads (docs/v1.2/player/LINK_VIDEOS.md): the method channel
// (`head`, `networkCost`, `start`, `cancel`, `active`), the event channel (progress, done,
// failed, cancelled) and the background-session hand-off of UIKit
// (`handleEventsForBackgroundURLSession`). The session is created at registration, so a download
// that finished while the app was not running reports to the relaunched app; terminal events that
// arrive before Dart listens are kept until it does. Nothing here logs (rule 30).

import Flutter
import Foundation
import UIKit

/// dovo_downloads' plugin.
public final class DovoDownloadsPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  /// The background session's identifier.
  static let sessionIdentifier = "com.vecvel.dovo.links"

  /// Terminal events kept while no Dart listener is attached.
  static let maxPendingEvents = 64

  private var sink: FlutterEventSink?
  private var pending = [LinkDownloadEvent]()
  private let network = LinkNetworkMonitor()
  private lazy var core: LinkDownloadCore = {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let resume = support.appendingPathComponent("dovo/link_saves/resume", isDirectory: true)
    return LinkDownloadCore(
      configuration: LinkDownloadCore.backgroundConfiguration(identifier: DovoDownloadsPlugin.sessionIdentifier),
      resumeDirectory: resume
    ) { [weak self] event in
      DispatchQueue.main.async { self?.deliver(event) }
    }
  }()

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = DovoDownloadsPlugin()
    let methods = FlutterMethodChannel(name: "dovo_downloads/methods", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: methods)
    let events = FlutterEventChannel(name: "dovo_downloads/events", binaryMessenger: registrar.messenger())
    events.setStreamHandler(instance)
    registrar.addApplicationDelegate(instance)
    NotificationCenter.default.addObserver(
      instance,
      selector: #selector(handleLiveActivityCommand(_:)),
      name: Notification.Name("DovoLiveActivityCommand"),
      object: nil
    )
    // Reconnect to the background session now, so downloads of an earlier run report here.
    _ = instance.core
  }

  @objc private func handleLiveActivityCommand(_ notification: Notification) {
    guard let info = notification.userInfo,
          let action = info["action"] as? String,
          let id = info["id"] as? String else { return }
    if action == "cancel" {
      core.cancel(id: id)
    }
    DispatchQueue.main.async { [weak self] in
      self?.sink?(["type": "action", "action": action, "id": id])
    }
  }

  // MARK: - Events

  private func deliver(_ event: LinkDownloadEvent) {
    if let sink = sink {
      sink(event.payload)
    } else if event.isTerminal {
      pending.append(event)
      if pending.count > DovoDownloadsPlugin.maxPendingEvents { pending.removeFirst() }
    }
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    let queued = pending
    pending.removeAll()
    for event in queued { events(event.payload) }
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  // MARK: - Methods

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "head":
      guard let url = DovoDownloadsPlugin.webURL(args["url"]) else {
        result(["status": 0, "size": -1, "mime": ""])
        return
      }
      LinkHead.fetch(url) { answer in DispatchQueue.main.async { result(answer) } }
    case "networkCost":
      result(network.snapshot())
    case "start":
      guard let id = args["id"] as? String, !id.isEmpty,
            let url = DovoDownloadsPlugin.webURL(args["url"]),
            let dest = args["destination"] as? String, dest.hasPrefix("/") else {
        result(FlutterError(code: "badArguments", message: "start needs an id, an http(s) link and an absolute destination", details: nil))
        return
      }
      let title = args["title"] as? String
      core.start(id: id, url: url, destination: dest, title: title) { DispatchQueue.main.async { result(nil) } }
    case "cancel":
      guard let id = args["id"] as? String else {
        result(FlutterError(code: "badArguments", message: "cancel needs an id", details: nil))
        return
      }
      core.cancel(id: id) { DispatchQueue.main.async { result(nil) } }
    case "active":
      core.active { ids in DispatchQueue.main.async { result(ids) } }
    case "beginActivity", "updateActivity":
      guard let id = args["id"] as? String else { return result(nil) }
      let phase = call.method == "beginActivity" ? "begin" : "progress"
      NotificationCenter.default.post(
        name: Notification.Name("DovoLiveActivityEvent"),
        object: nil,
        userInfo: [
          "phase": phase,
          "id": id,
          "title": args["title"] as? String ?? "Download",
          "received": (args["received"] as? NSNumber)?.int64Value ?? 0,
          "total": (args["total"] as? NSNumber)?.int64Value ?? -1,
        ]
      )
      result(nil)
    case "endActivity":
      guard let id = args["id"] as? String else { return result(nil) }
      let completed = (args["completed"] as? Bool) == true
      let cancelled = (args["cancelled"] as? Bool) == true
      let phase = cancelled ? "cancelled" : (completed ? "completed" : "failed")
      NotificationCenter.default.post(
        name: Notification.Name("DovoLiveActivityEvent"),
        object: nil,
        userInfo: [
          "phase": phase,
          "id": id,
          "title": args["title"] as? String ?? "Download",
          "received": 0,
          "total": -1,
        ]
      )
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// An http(s) URL from a channel argument, or nil.
  static func webURL(_ raw: Any?) -> URL? {
    guard let text = raw as? String, let url = URL(string: text),
          let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else { return nil }
    return url
  }

  // MARK: - UIApplicationDelegate

  public func application(
    _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) -> Bool {
    guard identifier == DovoDownloadsPlugin.sessionIdentifier else { return false }
    core.backgroundCompletion = completionHandler
    return true
  }
}
