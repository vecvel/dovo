import Flutter
import Foundation
import UIKit
import UserNotifications
#if canImport(ActivityKit)
import ActivityKit
#endif

/// What a Share on Wi-Fi shows outside the app (`dovo/share_status`): a Live Activity with the
/// number of people connected and a Stop button, and, when Dovo leaves the screen with nothing
/// keeping it running, a "Sharing paused" note just before iOS stops it. Playing sound (the shared
/// video, with background play) keeps Dovo running; iOS allows nothing else to, so without it the
/// share waits until Dovo is open again and then carries on.
final class ShareStatusBridge: NSObject {
  static let shared = ShareStatusBridge()

  private static let noteId = "dovo.share.paused"
  private static let appGroup = "group.com.vecvel.dovo"
  private static let stopKey = "dovo.live_activity.stop_share"
  private static let stopNotification = "com.vecvel.dovo.liveActivity.stopShare" as CFString
  /// How long before iOS's limit the share counts as paused.
  private static let margin: TimeInterval = 5

  private var channel: FlutterMethodChannel?
  private var active = false
  private var title = ""
  private var viewers = 0
  /// Something keeps Dovo running in the background (sound playing).
  private var awake = false
  private var inBackground = false
  private var paused = false
  private var bgTask: UIBackgroundTaskIdentifier = .invalid
  private var pauseWork: DispatchWorkItem?
  private var activityId: String?

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "dovo/share_status", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      if call.method == "askForNotes" {
        self.askForNotes { result(nil) }
      } else {
        self.handle(call)
        result(nil)
      }
    }
    self.channel = channel
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(entered), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(returned), name: UIApplication.willEnterForegroundNotification, object: nil)
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(),
      Unmanaged.passUnretained(self).toOpaque(),
      { _, observer, _, _, _ in
        guard let observer else { return }
        let bridge = Unmanaged<ShareStatusBridge>.fromOpaque(observer).takeUnretainedValue()
        DispatchQueue.main.async { bridge.consumeStop() }
      },
      Self.stopNotification,
      nil,
      .deliverImmediately
    )
    // No share runs at launch: a Stop tapped while Dovo was closed, and a card left behind, go.
    consumeStop()
    endActivities()
  }

  private func handle(_ call: FlutterMethodCall) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "show":
      show(
        title: args["title"] as? String ?? "",
        viewers: args["viewers"] as? Int ?? 0,
        awake: args["awake"] as? Bool ?? false
      )
    case "hide":
      hide()
    default:
      break
    }
  }

  private func show(title: String, viewers: Int, awake: Bool) {
    let starting = !active
    active = true
    self.title = title.isEmpty ? "Share on Wi-Fi" : title
    self.viewers = viewers
    self.awake = awake
    if starting {
      startActivity()
    } else {
      updateActivity()
    }
    guard inBackground else { return }
    if awake {
      cancelPause()
    } else {
      schedulePause()
    }
  }

  private func hide() {
    active = false
    paused = false
    cancelPause()
    endBackgroundTask()
    endActivities()
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.noteId])
  }

  @objc private func entered() {
    inBackground = true
    guard active, !awake else { return }
    schedulePause()
  }

  @objc private func returned() {
    inBackground = false
    cancelPause()
    endBackgroundTask()
    consumeStop()
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.noteId])
    if paused {
      paused = false
      updateActivity()
    }
  }

  /// Marks the share paused a little before iOS would stop Dovo.
  private func schedulePause() {
    guard pauseWork == nil, !paused else { return }
    if bgTask == .invalid {
      bgTask = UIApplication.shared.beginBackgroundTask(withName: "dovo.share.status") { [weak self] in
        self?.endBackgroundTask()
      }
    }
    let remaining = UIApplication.shared.backgroundTimeRemaining
    let delay = remaining < 600 ? max(1, remaining - Self.margin) : 25
    let work = DispatchWorkItem { [weak self] in self?.pauseNow() }
    pauseWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func cancelPause() {
    pauseWork?.cancel()
    pauseWork = nil
  }

  private func pauseNow() {
    pauseWork = nil
    guard active, inBackground, !awake else { return }
    paused = true
    updateActivity()
    postPausedNote()
    // Time for the card and the note to go out before iOS stops Dovo.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.endBackgroundTask() }
  }

  private func endBackgroundTask() {
    guard bgTask != .invalid else { return }
    let task = bgTask
    bgTask = .invalid
    UIApplication.shared.endBackgroundTask(task)
  }

  private func consumeStop() {
    guard let defaults = UserDefaults(suiteName: Self.appGroup), defaults.bool(forKey: Self.stopKey) else { return }
    defaults.removeObject(forKey: Self.stopKey)
    defaults.synchronize()
    if active {
      channel?.invokeMethod("stop", arguments: nil)
    } else {
      endActivities()
    }
  }

  // MARK: The note

  /// Asked before a share starts, so the prompt never covers the share sheet; [done] runs on the
  /// main queue once the person has answered (at once when they answered before), whatever the answer.
  private func askForNotes(_ done: @escaping () -> Void) {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
      DispatchQueue.main.async(execute: done)
    }
  }

  private func postPausedNote() {
    let content = UNMutableNotificationContent()
    content.title = "Sharing paused"
    content.body = "\(title) · Open Dovo to keep sharing"
    content.threadIdentifier = "dovo.share"
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.noteId, content: content, trigger: nil))
  }

  // MARK: The Live Activity

  private func startActivity() {
    #if canImport(ActivityKit)
    guard #available(iOS 16.2, *), ActivityAuthorizationInfo().areActivitiesEnabled else { return }
    endActivities()
    let content = ActivityContent(state: ShareActivityAttributes.ContentState(viewers: viewers, paused: paused), staleDate: nil)
    activityId = try? Activity.request(attributes: ShareActivityAttributes(title: title), content: content, pushType: nil).id
    #endif
  }

  private func updateActivity() {
    #if canImport(ActivityKit)
    guard #available(iOS 16.2, *), let id = activityId else { return }
    let content = ActivityContent(state: ShareActivityAttributes.ContentState(viewers: viewers, paused: paused), staleDate: nil)
    for activity in Activity<ShareActivityAttributes>.activities where activity.id == id {
      Task { await activity.update(content) }
    }
    #endif
  }

  private func endActivities() {
    activityId = nil
    #if canImport(ActivityKit)
    guard #available(iOS 16.2, *) else { return }
    for activity in Activity<ShareActivityAttributes>.activities {
      Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
    #endif
  }
}
