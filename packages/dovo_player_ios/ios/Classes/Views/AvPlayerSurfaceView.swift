// OWNER: HYB-01
//
// The `dovo/avplayer_surface` platform view (creation params {playerId: int, gravity: String}): a
// black view whose layer is an AVPlayerLayer bound to that player, which also makes it the
// player's Picture in Picture source. It takes no touches (the Flutter controls lie above it).
// When Flutter drops the view the player lives on; an unknown id shows black.

import AVFoundation
import Flutter
import UIKit
import DovoMediaEngine

final class AvPlayerSurfaceView: NSObject, FlutterPlatformView {
  private let layerView: AvPlayerLayerView
  private weak var session: AvPlayerSession?

  init(frame: CGRect, session: AvPlayerSession?, gravity: String) {
    layerView = AvPlayerLayerView(frame: frame)
    self.session = session
    super.init()
    layerView.backgroundColor = .black
    layerView.isUserInteractionEnabled = false
    layerView.playerLayer.backgroundColor = UIColor.black.cgColor
    layerView.playerLayer.videoGravity = AvPlayerSession.gravity(gravity)
    session?.attach(layerView, gravityName: gravity)
  }

  func view() -> UIView { layerView }

  deinit {
    let view = layerView
    let session = self.session
    nativeOnMain { session?.detach(view) }
  }
}

final class AvPlayerSurfaceFactory: NSObject, FlutterPlatformViewFactory {
  static let viewType = "dovo/avplayer_surface"

  private let lookup: (Int64) -> AvPlayerSession?

  init(lookup: @escaping (Int64) -> AvPlayerSession?) {
    self.lookup = lookup
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let params = args as? [String: Any] ?? [:]
    let playerId = (params["playerId"] as? NSNumber)?.int64Value ?? -1
    let gravity = params["gravity"] as? String ?? "aspect"
    return AvPlayerSurfaceView(frame: frame, session: lookup(playerId), gravity: gravity)
  }
}
