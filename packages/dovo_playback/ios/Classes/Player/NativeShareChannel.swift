// OWNER: SHR-03, SHR-04
//
// Share on Wi-Fi's channel to Dart (docs/v1.2/BUILD_PLAN.md §1C): `dovo_playback/share` (methods)
// and `dovo_playback/share/events` (the share's and the Nearby list's events). One share and one
// Nearby browser at a time; the QR code comes from CoreImage. Main thread only.

import CoreImage
import Flutter
import UIKit
import DovoMediaEngine

final class NativeShareChannel: NSObject, FlutterStreamHandler {
  private static var instance: NativeShareChannel?

  private let methods: FlutterMethodChannel
  private let events: FlutterEventChannel
  private var sink: FlutterEventSink?
  private var server: NativeShareServer?
  /// The answer a `startShare` still waits for; a stop or a newer start answers it with nil, so
  /// no start is left waiting in Dart.
  private var pendingStart: FlutterResult?
  private let browser = NativeShareBrowser()
  private var foreground: NSObjectProtocol?
  private var background: NSObjectProtocol?
  private var bgTask: UIBackgroundTaskIdentifier = .invalid

  /// While a share is on the phone doesn't lock by itself (a locked phone stops serving).
  private var sharing = false {
    didSet { UIApplication.shared.isIdleTimerDisabled = sharing }
  }

  static func register(messenger: FlutterBinaryMessenger) {
    instance = NativeShareChannel(messenger: messenger)
  }

  static func unregister() {
    instance?.teardown()
    instance = nil
  }

  private init(messenger: FlutterBinaryMessenger) {
    methods = FlutterMethodChannel(name: "dovo_playback/share", binaryMessenger: messenger)
    events = FlutterEventChannel(name: "dovo_playback/share/events", binaryMessenger: messenger)
    super.init()
    methods.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
    events.setStreamHandler(self)
    // Keep the share server alive briefly across app switches (e.g. copying the link to another
    // app or opening Safari), and revive it on return if iOS suspended it.
    foreground = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                                        object: nil, queue: .main) { [weak self] _ in
      self?.endBackgroundTask()
      self?.server?.revive()
    }
    background = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                        object: nil, queue: .main) { [weak self] _ in
      self?.beginBackgroundTask()
    }
    browser.onChange = { [weak self] shares in
      self?.send(["type": "nearby", "shares": shares.map {
        ["id": $0.id, "host": $0.host, "title": $0.title, "durationMs": $0.durationMs, "kind": $0.kind,
         "count": $0.count] as [String: Any]
      }])
    }
  }

  private func beginBackgroundTask() {
    guard sharing, bgTask == .invalid else { return }
    bgTask = UIApplication.shared.beginBackgroundTask(withName: "dovo.wifi.share") { [weak self] in
      self?.endBackgroundTask()
    }
  }

  private func endBackgroundTask() {
    guard bgTask != .invalid else { return }
    let task = bgTask
    bgTask = .invalid
    UIApplication.shared.endBackgroundTask(task)
  }

  private func teardown() {
    if let foreground { NotificationCenter.default.removeObserver(foreground) }
    if let background { NotificationCenter.default.removeObserver(background) }
    endBackgroundTask()
    server?.stop()
    server = nil
    sharing = false
    answerPendingStart(nil)
    browser.stop()
    methods.setMethodCallHandler(nil)
    events.setStreamHandler(nil)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  private func send(_ event: [String: Any]) { sink?(event) }

  private func answerPendingStart(_ answer: Any?) {
    let pending = pendingStart
    pendingStart = nil
    pending?(answer)
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "startShare":
      let items: [NativeShareServer.Item] = (args["items"] as? [[String: Any]] ?? []).compactMap { item in
        guard let path = item["path"] as? String,
              let kind = (item["kind"] as? String).flatMap(NativeShareServer.Item.Kind.init(rawValue:)) else { return nil }
        return NativeShareServer.Item(fileURL: URL(fileURLWithPath: path), name: item["name"] as? String, kind: kind,
                                      durationMs: item["durationMs"] as? Int ?? 0)
      }
      guard !items.isEmpty else { return result(FlutterError(code: "args", message: nil, details: nil)) }
      server?.stop()
      answerPendingStart(nil)
      pendingStart = result
      let watchTogether = args["watchTogether"] as? Bool ?? false
      let content = NativeShareServer.Content(title: args["title"] as? String ?? "", items: items, watchTogether: watchTogether)
      let made = NativeShareServer(content: content, hostName: args["hostName"] as? String ?? UIDevice.current.name)
      made.onEvent = { [weak self] event in self?.send(event) }
      made.setViewerControl(args["viewerControl"] as? Bool ?? false)
      server = made
      browser.ownShareId = made.shareId
      made.start { [weak self, weak made] link in
        guard let self, let made, self.server === made else { return }
        guard let link else {
          made.stop()
          self.server = nil
          self.browser.ownShareId = nil
          return self.answerPendingStart(nil)
        }
        self.sharing = true
        self.answerPendingStart(["link": link.absoluteString, "shareId": made.shareId])
      }
    case "stopShare":
      server?.stop()
      server = nil
      sharing = false
      answerPendingStart(nil)
      endBackgroundTask()
      browser.ownShareId = nil
      result(nil)
    case "updatePlayback":
      server?.updatePlayback(playing: args["playing"] as? Bool ?? false, positionMs: args["positionMs"] as? Int ?? 0,
                             rate: args["rate"] as? Double ?? 1)
      result(nil)
    case "setWatchTogether":
      server?.setWatchTogether(args["active"] as? Bool ?? false)
      result(nil)
    case "answerJoin":
      if let id = args["id"] as? String { server?.answerJoin(id, allow: args["allow"] as? Bool ?? false) }
      result(nil)
    case "removeViewer":
      if let id = args["id"] as? String { server?.removeViewer(id) }
      result(nil)
    case "setViewerControl":
      server?.setViewerControl(args["allowed"] as? Bool ?? false)
      result(nil)
    case "startBrowsing":
      browser.start()
      result(nil)
    case "stopBrowsing":
      browser.stop()
      result(nil)
    case "join":
      guard let id = args["id"] as? String else { return result(nil) }
      browser.join(id, name: args["name"] as? String ?? UIDevice.current.name) { answer in result(answer) }
    case "qrPng":
      result((args["text"] as? String).flatMap { Self.qrPng($0, size: args["size"] as? Int ?? 512) }
        .map { FlutterStandardTypedData(bytes: $0) })
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// A QR code of [text] as a PNG [size] pixels wide (black on white, a quiet zone of 4 modules).
  private static func qrPng(_ text: String, size: Int) -> Data? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let code = filter.outputImage else { return nil }
    let modules = code.extent.width + 8
    let scale = max(1, floor(CGFloat(size) / modules))
    let quiet = code.transformed(by: CGAffineTransform(translationX: 4, y: 4))
      .composited(over: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: modules, height: modules)))
      .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let context = CIContext(options: [.useSoftwareRenderer: false])
    guard let image = context.createCGImage(quiet, from: quiet.extent) else { return nil }
    return UIImage(cgImage: image).pngData()
  }
}
