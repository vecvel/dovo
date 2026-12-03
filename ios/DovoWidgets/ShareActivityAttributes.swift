import Foundation
#if canImport(ActivityKit)
import ActivityKit

/// A Share on Wi-Fi in progress, on the Lock Screen and in the Dynamic Island.
@available(iOS 16.1, *)
public struct ShareActivityAttributes: ActivityAttributes {
  public struct ContentState: Codable, Hashable {
    /// People connected to the share.
    public var viewers: Int

    /// iOS is about to stop Dovo (it left the screen and nothing keeps it awake), so the share
    /// waits until Dovo is open again.
    public var paused: Bool

    public init(viewers: Int, paused: Bool) {
      self.viewers = viewers
      self.paused = paused
    }
  }

  public var title: String

  public init(title: String) {
    self.title = title
  }
}
#endif
