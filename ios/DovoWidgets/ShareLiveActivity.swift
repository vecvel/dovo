import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Stop on the share's Live Activity: the app stops the share (at once when it is running, else
/// the next time it opens) through the App Group and a Darwin notification.
@available(iOS 17.0, *)
struct StopShareIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Stop Sharing"
  static var openAppWhenRun: Bool = false

  init() {}

  func perform() async throws -> some IntentResult {
    let defaults = UserDefaults(suiteName: DovoLiveActivityIPC.appGroup)
    defaults?.set(true, forKey: ShareActivityIPC.stopKey)
    defaults?.synchronize()
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName(ShareActivityIPC.stopNotification),
      nil,
      nil,
      true
    )
    return .result()
  }
}

enum ShareActivityIPC {
  static let stopKey = "dovo.live_activity.stop_share"
  static let stopNotification = "com.vecvel.dovo.liveActivity.stopShare" as CFString
}

private let shareRed = Color(red: 0.90, green: 0.22, blue: 0.21)

@available(iOS 16.1, *)
struct ShareLiveActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: ShareActivityAttributes.self) { context in
      LockScreenShareView(title: context.attributes.title, state: context.state)
        .activityBackgroundTint(Color(red: 0.09, green: 0.09, blue: 0.11).opacity(0.92))
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 8) {
            ShareBadge(paused: context.state.paused, size: 22)
            Text(context.attributes.title)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
          }
        }
        DynamicIslandExpandedRegion(.trailing) {
          Text("\(context.state.viewers)")
            .font(.subheadline.monospacedDigit().weight(.semibold))
            .foregroundStyle(.white)
        }
        DynamicIslandExpandedRegion(.bottom) {
          HStack {
            Text(shareLine(context.state))
              .font(.caption)
              .foregroundStyle(.white.opacity(0.75))
              .lineLimit(1)
            Spacer()
            StopShareButton()
          }
        }
      } compactLeading: {
        ShareBadge(paused: context.state.paused, size: 18)
      } compactTrailing: {
        Text("\(context.state.viewers)")
          .font(.system(size: 12, weight: .semibold).monospacedDigit())
          .foregroundStyle(context.state.paused ? .orange : .white)
      } minimal: {
        ShareBadge(paused: context.state.paused, size: 18)
      }
      .keylineTint(shareRed)
    }
  }
}

@available(iOS 16.1, *)
private func shareLine(_ state: ShareActivityAttributes.ContentState) -> String {
  if state.paused { return "Paused · open Dovo to keep sharing" }
  switch state.viewers {
  case 0: return "Sharing on Wi-Fi · waiting for people"
  case 1: return "Sharing on Wi-Fi · 1 person connected"
  default: return "Sharing on Wi-Fi · \(state.viewers) people connected"
  }
}

@available(iOS 16.1, *)
private struct LockScreenShareView: View {
  let title: String
  let state: ShareActivityAttributes.ContentState

  var body: some View {
    HStack(spacing: 10) {
      ShareBadge(paused: state.paused, size: 32)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.white)
          .lineLimit(1)
        Text(shareLine(state))
          .font(.caption)
          .foregroundStyle(.white.opacity(0.72))
          .lineLimit(1)
      }
      Spacer()
      StopShareButton()
    }
    .padding(14)
  }
}

@available(iOS 16.1, *)
private struct ShareBadge: View {
  let paused: Bool
  let size: CGFloat

  var body: some View {
    ZStack {
      Circle().fill(paused ? Color.orange.opacity(0.22) : shareRed.opacity(0.25))
      Image(systemName: paused ? "pause.fill" : "wifi")
        .font(.system(size: size * 0.46, weight: .bold))
        .foregroundStyle(paused ? .orange : .white)
    }
    .frame(width: size, height: size)
  }
}

@available(iOS 16.1, *)
private struct StopShareButton: View {
  var body: some View {
    if #available(iOS 17.0, *) {
      Button(intent: StopShareIntent()) {
        Label("Stop", systemImage: "stop.fill")
          .font(.caption.weight(.semibold))
      }
      .buttonStyle(.borderedProminent)
      .tint(shareRed)
    }
  }
}
