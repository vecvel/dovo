import SwiftUI
import WidgetKit

@available(iOS 16.1, *)
@main
struct DovoWidgetsBundle: WidgetBundle {
  var body: some Widget {
    DownloadLiveActivityWidget()
    ShareLiveActivityWidget()
  }
}
