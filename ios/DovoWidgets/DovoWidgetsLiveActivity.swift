import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

// Shared App Group command queue so Cancel / Open actions on Lock Screen & Expanded
// Dynamic Island wake the host app reliably via Darwin notification + defaults.
enum DovoLiveActivityIPC {
  static let appGroup = "group.com.vecvel.dovo"
  static let pendingActionKey = "dovo.live_activity.pending_action"
  static let cancelNotification = "com.vecvel.dovo.liveActivity.cancel" as CFString
  static let openNotification = "com.vecvel.dovo.liveActivity.open" as CFString

  static func post(action: String, downloadId: String) {
    let defaults = UserDefaults(suiteName: appGroup)
    defaults?.set(["action": action, "id": downloadId], forKey: pendingActionKey)
    defaults?.synchronize()
    let name = action == "cancel" ? cancelNotification : openNotification
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName(name),
      nil,
      nil,
      true
    )
  }
}

@available(iOS 17.0, *)
struct CancelDownloadIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Cancel Download"
  static var openAppWhenRun: Bool = false

  @Parameter(title: "Download ID")
  var downloadId: String

  init() {}

  init(downloadId: String) {
    self.downloadId = downloadId
  }

  func perform() async throws -> some IntentResult {
    DovoLiveActivityIPC.post(action: "cancel", downloadId: downloadId)
    return .result()
  }
}

@available(iOS 17.0, *)
struct OpenDownloadIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Open in Dovo"
  static var openAppWhenRun: Bool = true

  @Parameter(title: "Download ID")
  var downloadId: String

  init() {}

  init(downloadId: String) {
    self.downloadId = downloadId
  }

  func perform() async throws -> some IntentResult {
    DovoLiveActivityIPC.post(action: "open", downloadId: downloadId)
    return .result()
  }
}

@available(iOS 16.1, *)
struct DownloadLiveActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
      LockScreenDownloadView(
        fileName: context.attributes.fileName,
        downloadId: context.attributes.downloadId,
        state: context.state
      )
      .widgetURL(URL(string: "dovo://downloads?id=\(context.attributes.downloadId)"))
      .activityBackgroundTint(Color(red: 0.09, green: 0.09, blue: 0.11).opacity(0.92))
      .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 8) {
            LockScreenRingBadge(state: context.state, size: 22, showPercent: false)
            Text(context.attributes.fileName)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.white)
              .lineLimit(1)
          }
        }
        DynamicIslandExpandedRegion(.trailing) {
          if let frac = context.state.progressFraction, context.state.status == .downloading {
            Text("\(Int((frac * 100).rounded()))%")
              .font(.subheadline.monospacedDigit().weight(.semibold))
              .foregroundStyle(.white)
          } else if context.state.status == .completed {
            Image(systemName: "checkmark.circle.fill")
              .foregroundStyle(.green)
          }
        }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 8) {
            if context.state.status == .downloading {
              if let frac = context.state.progressFraction {
                ProgressView(value: frac)
                  .tint(Color(red: 0.90, green: 0.22, blue: 0.21))
              } else {
                ProgressView()
                  .tint(Color(red: 0.90, green: 0.22, blue: 0.21))
              }
            }
            HStack {
              Text(bytesSummary(context.state))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
              Spacer()
              ActionButtonsRow(
                downloadId: context.attributes.downloadId,
                status: context.state.status
              )
            }
          }
        }
      } compactLeading: {
        CompactLeadingPercent(state: context.state)
      } compactTrailing: {
        if context.state.status == .completed {
          Image(systemName: "checkmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.green)
            .frame(width: 18, height: 18)
        } else if let frac = context.state.progressFraction {
          CompactProgressRing(fraction: frac)
            .frame(width: 18, height: 18)
        } else {
          ProgressView()
            .tint(Color(red: 0.90, green: 0.22, blue: 0.21))
            .scaleEffect(0.75)
            .frame(width: 18, height: 18)
        }
      } minimal: {
        if context.state.status == .completed {
          Image(systemName: "checkmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.green)
            .frame(width: 18, height: 18)
        } else if let frac = context.state.progressFraction {
          CompactProgressRing(fraction: frac)
            .frame(width: 18, height: 18)
        } else {
          ProgressView()
            .tint(Color(red: 0.90, green: 0.22, blue: 0.21))
            .scaleEffect(0.75)
            .frame(width: 18, height: 18)
        }
      }
      .widgetURL(URL(string: "dovo://downloads?id=\(context.attributes.downloadId)"))
      .keylineTint(Color(red: 0.90, green: 0.22, blue: 0.21))
    }
  }
}

@available(iOS 16.1, *)
private struct LockScreenDownloadView: View {
  let fileName: String
  let downloadId: String
  let state: DownloadActivityAttributes.ContentState

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        LockScreenRingBadge(state: state, size: 32, showPercent: true)
        VStack(alignment: .leading, spacing: 2) {
          Text(fileName)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
          Text(statusLabel)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.72))
        }
        Spacer()
      }

      ActionButtonsRow(downloadId: downloadId, status: state.status)
    }
    .padding(14)
  }

  private var statusLabel: String {
    switch state.status {
    case .downloading: return bytesSummary(state)
    case .completed: return "Download complete • Ready in Dovo"
    case .failed: return "Download failed"
    case .cancelled: return "Download cancelled"
    }
  }
}

@available(iOS 16.1, *)
private struct ActionButtonsRow: View {
  let downloadId: String
  let status: DownloadActivityAttributes.ContentState.Status

  var body: some View {
    if #available(iOS 17.0, *) {
      HStack(spacing: 8) {
        if status == .downloading {
          Button(intent: CancelDownloadIntent(downloadId: downloadId)) {
            Label("Cancel", systemImage: "xmark")
              .font(.caption.weight(.semibold))
          }
          .tint(.white.opacity(0.22))
        }
        Button(intent: OpenDownloadIntent(downloadId: downloadId)) {
          Label("Open", systemImage: "arrow.up.forward.app")
            .font(.caption.weight(.semibold))
        }
        .tint(Color(red: 0.90, green: 0.22, blue: 0.21))
      }
      .buttonStyle(.borderedProminent)
    }
  }
}

@available(iOS 16.1, *)
private struct CompactProgressRing: View {
  let fraction: Double

  var body: some View {
    let clamped = min(max(fraction, 0.02), 1.0)
    ZStack {
      Circle()
        .stroke(Color.white.opacity(0.24), lineWidth: 2.2)
      Circle()
        .trim(from: 0, to: CGFloat(clamped))
        .stroke(
          Color(red: 0.90, green: 0.22, blue: 0.21),
          style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
        )
        .rotationEffect(.degrees(-90))
    }
    .padding(1)
  }
}

@available(iOS 16.1, *)
private struct CompactLeadingPercent: View {
  let state: DownloadActivityAttributes.ContentState

  var body: some View {
    Group {
      switch state.status {
      case .downloading:
        if let frac = state.progressFraction {
          Text("\(Int((frac * 100).rounded()))%")
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
        } else {
          Text("…")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
        }
      case .completed:
        Text("Done")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.green)
      case .failed:
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.orange)
      case .cancelled:
        Image(systemName: "xmark.circle.fill")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.secondary)
      }
    }
    .lineLimit(1)
    .minimumScaleFactor(0.8)
  }
}

@available(iOS 16.1, *)
private struct LockScreenRingBadge: View {
  let state: DownloadActivityAttributes.ContentState
  let size: CGFloat
  let showPercent: Bool

  var body: some View {
    ZStack {
      switch state.status {
      case .downloading:
        let frac = min(max(state.progressFraction ?? 0.02, 0.02), 1.0)
        Circle()
          .stroke(Color.white.opacity(0.20), lineWidth: lineWidth)
        Circle()
          .trim(from: 0, to: CGFloat(frac))
          .stroke(
            Color(red: 0.90, green: 0.22, blue: 0.21),
            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
          )
          .rotationEffect(.degrees(-90))
        if showPercent, let raw = state.progressFraction {
          Text("\(Int((raw * 100).rounded()))")
            .font(.system(size: size * 0.29, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
        }
      case .completed:
        Circle()
          .stroke(Color.green, lineWidth: lineWidth)
        Image(systemName: "checkmark")
          .font(.system(size: size * 0.42, weight: .bold))
          .foregroundStyle(.white)
      case .failed:
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: size * 0.56, weight: .semibold))
          .foregroundStyle(.orange)
      case .cancelled:
        Image(systemName: "xmark.circle.fill")
          .font(.system(size: size * 0.56, weight: .semibold))
          .foregroundStyle(.secondary)
      }
    }
    .frame(width: size, height: size)
  }

  private var lineWidth: CGFloat {
    max(2.2, size * 0.1)
  }
}

@available(iOS 16.1, *)
private func bytesSummary(_ state: DownloadActivityAttributes.ContentState) -> String {
  let f = ByteCountFormatter()
  f.allowedUnits = [.useMB, .useKB, .useGB]
  f.countStyle = .file
  let got = f.string(fromByteCount: state.receivedBytes)
  if state.totalBytes > 0 {
    return "\(got) of \(f.string(fromByteCount: state.totalBytes))"
  }
  return got
}
