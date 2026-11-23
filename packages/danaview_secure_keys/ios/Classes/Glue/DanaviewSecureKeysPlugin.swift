// OWNER: AIS-11
//
// The danaview_secure_keys plugin entry point on iOS: registers the Keychain-backed host API.

import Flutter
import Foundation

/// Registers `SecureKeysHostApi` (Keychain, service com.vecvel.danaview.ai) on the engine.
public final class DanaviewSecureKeysPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    SecureKeysHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: SecureKeysHostApiImpl())
    registrar.publish(DanaviewSecureKeysPlugin())
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    SecureKeysHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: nil)
  }
}
