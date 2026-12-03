import Foundation
import UIKit
import UserNotifications
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Bridges download progress & completion notifications from `dovo_library`'s link downloads
/// into iOS Dynamic Island & Lock Screen Live Activities + completion alerts,
/// and relays Cancel / Open taps from the Lock Screen via App Group Darwin IPC.
final class DownloadLiveActivityBridge: NSObject, UNUserNotificationCenterDelegate {
  static let shared = DownloadLiveActivityBridge()

  private static let eventNotification = Notification.Name("DovoLiveActivityEvent")
  static let commandNotification = Notification.Name("DovoLiveActivityCommand")

  private static let appGroup = "group.com.vecvel.dovo"
  private static let pendingActionKey = "dovo.live_activity.pending_action"
  private static let darwinCancelName = "com.vecvel.dovo.liveActivity.cancel" as CFString
  private static let darwinOpenName = "com.vecvel.dovo.liveActivity.open" as CFString

  private var started = false
  private var lastUpdateAt: [String: TimeInterval] = [:]
  private let lock = NSLock()

  func startObserving() {
    lock.lock()
    if started {
      lock.unlock()
      return
    }
    started = true
    lock.unlock()

    UNUserNotificationCenter.current().delegate = self
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleDownloadEvent(_:)),
      name: DownloadLiveActivityBridge.eventNotification,
      object: nil
    )

    let center = CFNotificationCenterGetDarwinNotifyCenter()
    let observerPtr = Unmanaged.passUnretained(self).toOpaque()
    CFNotificationCenterAddObserver(
      center,
      observerPtr,
      { _, observer, _, _, _ in
        guard let observer = observer else { return }
        let bridge = Unmanaged<DownloadLiveActivityBridge>.fromOpaque(observer).takeUnretainedValue()
        bridge.consumePendingIPC()
      },
      DownloadLiveActivityBridge.darwinCancelName,
      nil,
      .deliverImmediately
    )
    CFNotificationCenterAddObserver(
      center,
      observerPtr,
      { _, observer, _, _, _ in
        guard let observer = observer else { return }
        let bridge = Unmanaged<DownloadLiveActivityBridge>.fromOpaque(observer).takeUnretainedValue()
        bridge.consumePendingIPC()
      },
      DownloadLiveActivityBridge.darwinOpenName,
      nil,
      .deliverImmediately
    )

    // Pick up any action fired right before launch.
    consumePendingIPC()
  }

  private func consumePendingIPC() {
    guard let defaults = UserDefaults(suiteName: DownloadLiveActivityBridge.appGroup),
          let dict = defaults.dictionary(forKey: DownloadLiveActivityBridge.pendingActionKey),
          let action = dict["action"] as? String,
          let id = dict["id"] as? String else {
      return
    }
    defaults.removeObject(forKey: DownloadLiveActivityBridge.pendingActionKey)
    defaults.synchronize()

    DispatchQueue.main.async {
      NotificationCenter.default.post(
        name: DownloadLiveActivityBridge.commandNotification,
        object: nil,
        userInfo: ["action": action, "id": id]
      )
      if action == "cancel" {
        self.endLiveActivity(id: id, title: "Download", received: 0, total: -1, status: .cancelled)
      }
    }
  }

  @objc private func handleDownloadEvent(_ notification: Notification) {
    guard let info = notification.userInfo,
          let phase = info["phase"] as? String,
          let id = info["id"] as? String else {
      return
    }
    let title = (info["title"] as? String)?.isEmpty == false ? (info["title"] as! String) : "Download"
    let received = (info["received"] as? NSNumber)?.int64Value ?? 0
    let total = (info["total"] as? NSNumber)?.int64Value ?? -1

    switch phase {
    case "begin":
      requestNotificationPermissionIfNeeded()
      beginOrUpdateLiveActivity(id: id, title: title, received: received, total: total)
    case "progress":
      beginOrUpdateLiveActivity(id: id, title: title, received: received, total: total)
    case "completed":
      endLiveActivity(id: id, title: title, received: total > 0 ? total : received, total: total, status: .completed)
      postCompletionNotification(id: id, title: title)
    case "failed":
      endLiveActivity(id: id, title: title, received: received, total: total, status: .failed)
    case "cancelled":
      endLiveActivity(id: id, title: title, received: received, total: total, status: .cancelled)
    default:
      break
    }
  }

  private enum ActivityTerminalStatus {
    case completed
    case failed
    case cancelled
  }

  private func beginOrUpdateLiveActivity(id: String, title: String, received: Int64, total: Int64) {
    #if canImport(ActivityKit)
    guard #available(iOS 16.1, *),
          ActivityAuthorizationInfo().areActivitiesEnabled else {
      return
    }

    let existing = Activity<DownloadActivityAttributes>.activities.first { $0.attributes.downloadId == id }
    let state = DownloadActivityAttributes.ContentState(
      receivedBytes: received,
      totalBytes: total,
      status: .downloading
    )

    if let activity = existing {
      let now = Date().timeIntervalSince1970
      lock.lock()
      let last = lastUpdateAt[id] ?? 0
      let due = now - last >= 0.4 || (total > 0 && received >= total)
      if due { lastUpdateAt[id] = now }
      lock.unlock()
      guard due else { return }

      Task {
        if #available(iOS 16.2, *) {
          await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(30), relevanceScore: 100.0))
        } else {
          await activity.update(using: state)
        }
      }
    } else {
      lock.lock()
      lastUpdateAt[id] = Date().timeIntervalSince1970
      lock.unlock()

      let attributes = DownloadActivityAttributes(downloadId: id, fileName: title)
      do {
        if #available(iOS 16.2, *) {
          _ = try Activity.request(
            attributes: attributes,
            content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(60), relevanceScore: 100.0),
            pushType: nil
          )
        } else {
          _ = try Activity.request(attributes: attributes, contentState: state, pushType: nil)
        }
      } catch {
        // Live Activities unavailable or limit reached.
      }
    }
    #endif
  }

  private func endLiveActivity(
    id: String,
    title: String,
    received: Int64,
    total: Int64,
    status: ActivityTerminalStatus
  ) {
    lock.lock()
    lastUpdateAt.removeValue(forKey: id)
    lock.unlock()

    #if canImport(ActivityKit)
    guard #available(iOS 16.1, *) else { return }
    let mappedStatus: DownloadActivityAttributes.ContentState.Status
    let policy: ActivityUIDismissalPolicy
    switch status {
    case .completed:
      mappedStatus = .completed
      policy = .after(Date().addingTimeInterval(15))
    case .failed:
      mappedStatus = .failed
      policy = .after(Date().addingTimeInterval(8))
    case .cancelled:
      mappedStatus = .cancelled
      policy = .immediate
    }

    guard let activity = Activity<DownloadActivityAttributes>.activities.first(where: {
      $0.attributes.downloadId == id
    }) else {
      return
    }
    let state = DownloadActivityAttributes.ContentState(
      receivedBytes: received,
      totalBytes: total,
      status: mappedStatus
    )
    Task {
      if #available(iOS 16.2, *) {
        await activity.end(ActivityContent(state: state, staleDate: nil, relevanceScore: 100.0), dismissalPolicy: policy)
      } else {
        await activity.end(using: state, dismissalPolicy: policy)
      }
    }
    #endif
  }

  private func requestNotificationPermissionIfNeeded() {
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      guard settings.authorizationStatus == .notDetermined else { return }
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
  }

  private func makeRingCompleteBadgeAttachment(id: String) -> UNNotificationAttachment? {
    let size = CGSize(width: 96, height: 96)
    let renderer = UIGraphicsImageRenderer(size: size)
    let image = renderer.image { _ in
      let rect = CGRect(origin: .zero, size: size)
      UIColor(red: 0.12, green: 0.12, blue: 0.15, alpha: 1.0).setFill()
      UIBezierPath(roundedRect: rect, cornerRadius: 24).fill()

      let center = CGPoint(x: size.width / 2.0, y: size.height / 2.0)
      let ring = UIBezierPath(
        arcCenter: center,
        radius: size.width * 0.31,
        startAngle: -.pi / 2.0,
        endAngle: 1.5 * .pi,
        clockwise: true
      )
      ring.lineWidth = 7.5
      ring.lineCapStyle = .round
      UIColor.systemGreen.setStroke()
      ring.stroke()

      let scale = size.width / 36.0
      func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * scale, y: y * scale) }
      let check = UIBezierPath()
      check.move(to: pt(13.5, 18.2))
      check.addLine(to: pt(16.5, 21.2))
      check.addLine(to: pt(22.5, 15.2))
      check.lineWidth = 6.4
      check.lineCapStyle = .round
      check.lineJoinStyle = .round
      UIColor.white.setStroke()
      check.stroke()
    }
    guard let png = image.pngData() else { return nil }
    let safeId = id.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("dovo_dl_badge_\(safeId)_\(Int(Date().timeIntervalSince1970)).png")
    do {
      try png.write(to: fileURL, options: .atomic)
      return try UNNotificationAttachment(identifier: "dovo-download-badge", url: fileURL, options: nil)
    } catch {
      try? FileManager.default.removeItem(at: fileURL)
      return nil
    }
  }

  private func postCompletionNotification(id: String, title: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = "Download complete"
    content.sound = .default
    content.userInfo = ["downloadId": id]
    if let badge = makeRingCompleteBadgeAttachment(id: id) {
      content.attachments = [badge]
    }
    if #available(iOS 15.0, *) {
      content.interruptionLevel = .timeSensitive
    }
    let request = UNNotificationRequest(
      identifier: "dovo.download.\(id)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(request) { _ in }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .sound])
    } else {
      completionHandler([.alert, .sound])
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    var downloadId = userInfo["downloadId"] as? String
    if downloadId == nil {
      let ident = response.notification.request.identifier
      let prefix = "dovo.download."
      if ident.hasPrefix(prefix) {
        downloadId = String(ident.dropFirst(prefix.count))
      }
    }
    if let id = downloadId,
       let deepLink = URL(string: "dovo://downloads?id=\(id)") {
      DispatchQueue.main.async {
        AppDelegate.handleIncomingUrl(deepLink)
        NotificationCenter.default.post(
          name: DownloadLiveActivityBridge.commandNotification,
          object: nil,
          userInfo: ["action": "open", "id": id]
        )
      }
    }
    completionHandler()
  }
}
