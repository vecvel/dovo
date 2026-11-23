// OWNER: LNK-02
//
// The mobile-data check of dovo_downloads (docs/v1.2/player/LINK_VIDEOS.md): a NWPathMonitor
// started once, read when Dovo asks whether a save would use mobile data (`isExpensive`) or Low
// Data Mode (`isConstrained`). No network traffic of its own.

import Foundation
import Network

/// The current network path.
public final class LinkNetworkMonitor {
  private let monitor = NWPathMonitor()
  private let queue = DispatchQueue(label: "dovo_downloads.path")

  /// Starts monitoring.
  public init() {
    monitor.start(queue: queue)
  }

  deinit {
    monitor.cancel()
  }

  /// `reachable`, `expensive` and `constrained` of the current path.
  public func snapshot() -> [String: Any] {
    let path = monitor.currentPath
    return [
      "reachable": path.status == .satisfied,
      "expensive": path.isExpensive,
      "constrained": path.isConstrained,
    ]
  }
}
