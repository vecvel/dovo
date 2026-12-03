import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  // A cold start by a link or a file ("Open in Dovo" from the Share Extension, Open with from Files)
  // delivers it here, in the connection options, not through openURLContexts or the launch options.
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    if let url = connectionOptions.urlContexts.first?.url {
      AppDelegate.handleIncomingUrl(url)
    }
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    super.scene(scene, openURLContexts: URLContexts)
    if let url = URLContexts.first?.url {
      AppDelegate.handleIncomingUrl(url)
    }
  }
}
