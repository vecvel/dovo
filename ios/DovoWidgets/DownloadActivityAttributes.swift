import Foundation
#if canImport(ActivityKit)
import ActivityKit

@available(iOS 16.1, *)
public struct DownloadActivityAttributes: ActivityAttributes {
  public struct ContentState: Codable, Hashable {
    public enum Status: String, Codable, Hashable {
      case downloading
      case completed
      case failed
      case cancelled
    }

    public var receivedBytes: Int64
    public var totalBytes: Int64
    public var status: Status
    public var progressFraction: Double?

    public init(
      receivedBytes: Int64,
      totalBytes: Int64,
      status: Status
    ) {
      self.receivedBytes = receivedBytes
      self.totalBytes = totalBytes
      self.status = status
      if status == .completed {
        self.progressFraction = 1.0
      } else if totalBytes > 0 {
        self.progressFraction = min(1.0, max(0.0, Double(receivedBytes) / Double(totalBytes)))
      } else {
        self.progressFraction = nil
      }
    }
  }

  public var downloadId: String
  public var fileName: String

  public init(downloadId: String, fileName: String) {
    self.downloadId = downloadId
    self.fileName = fileName
  }
}
#endif
