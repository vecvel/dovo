// OWNER: HYB-01
//
// The `dovo/airplay_button` platform view (creation params {tint: int ARGB}): an AVRoutePickerView
// listing video devices first, drawn in the tint while idle and in the theme red (Cinema B
// #B20710) while a route is active. iOS shows its own route picker on tap.

import AVKit
import Flutter
import UIKit
import DovoMediaEngine

final class AirPlayButtonView: NSObject, FlutterPlatformView {
  /// Cinema B red (DovoColors.primary).
  static let activeTint = UIColor(red: 0xB2 / 255.0, green: 0x07 / 255.0, blue: 0x10 / 255.0, alpha: 1)

  private let picker: AVRoutePickerView

  init(frame: CGRect, tint: UIColor) {
    picker = AVRoutePickerView(frame: frame)
    super.init()
    picker.backgroundColor = .clear
    picker.prioritizesVideoDevices = true
    picker.tintColor = tint
    picker.activeTintColor = AirPlayButtonView.activeTint
  }

  func view() -> UIView { picker }

  /// [value] (an ARGB int) as a colour, else white.
  static func color(_ value: Any?) -> UIColor {
    guard let argb = (value as? NSNumber)?.uint32Value else { return .white }
    return UIColor(
      red: CGFloat((argb >> 16) & 0xFF) / 255,
      green: CGFloat((argb >> 8) & 0xFF) / 255,
      blue: CGFloat(argb & 0xFF) / 255,
      alpha: CGFloat((argb >> 24) & 0xFF) / 255
    )
  }
}

final class AirPlayButtonFactory: NSObject, FlutterPlatformViewFactory {
  static let viewType = "dovo/airplay_button"

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let params = args as? [String: Any] ?? [:]
    return AirPlayButtonView(frame: frame, tint: AirPlayButtonView.color(params["tint"]))
  }
}
