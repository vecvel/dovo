// OWNER: AIS-11
//
// The Pigeon host API of danaview_secure_keys on iOS: every call runs on one serial background
// queue (Keychain calls block on securityd) and replies on the main thread. Errors become
// SecureKeysPigeonError with the codes of pigeons/secure_keys_api.dart; messages carry no account
// and no secret (rule 30). The Keychain never loses its keys the way the Android Keystore can, so
// status() is always ok here.

import Flutter
import Foundation

final class SecureKeysHostApiImpl: SecureKeysHostApi {
  private let store: KeychainKeyStore
  private let queue = DispatchQueue(label: "com.vecvel.danaview.securekeys", qos: .userInitiated)

  init(store: KeychainKeyStore = KeychainKeyStore()) {
    self.store = store
  }

  func set(account: String, secret: FlutterStandardTypedData, completion: @escaping (Result<Void, Error>) -> Void) {
    let data = secret.data
    run(completion) { try self.store.set(account: account, secret: data) }
  }

  func get(account: String, completion: @escaping (Result<FlutterStandardTypedData?, Error>) -> Void) {
    run(completion) { try self.store.get(account: account).map { FlutterStandardTypedData(bytes: $0) } }
  }

  func delete(account: String, completion: @escaping (Result<Void, Error>) -> Void) {
    run(completion) { try self.store.delete(account: account) }
  }

  func list(completion: @escaping (Result<[KeyInfoMsg], Error>) -> Void) {
    run(completion) {
      try self.store.list().map { KeyInfoMsg(account: $0.account, last4: $0.last4, updatedAtMs: $0.updatedAtMs) }
    }
  }

  func status(completion: @escaping (Result<SecureKeysStatusMsg, Error>) -> Void) {
    run(completion) { .ok }
  }

  private func run<T>(_ completion: @escaping (Result<T, Error>) -> Void, _ work: @escaping () throws -> T) {
    queue.async {
      let result: Result<T, Error>
      do {
        result = .success(try work())
      } catch {
        result = .failure(Self.pigeonError(error))
      }
      DispatchQueue.main.async { completion(result) }
    }
  }

  /// The Pigeon error of a store failure.
  static func pigeonError(_ error: Error) -> SecureKeysPigeonError {
    switch error {
    case SecureKeysError.invalidArgument(let rule):
      return SecureKeysPigeonError(code: "invalidArgument", message: rule, details: nil)
    case SecureKeysError.locked:
      return SecureKeysPigeonError(code: "locked", message: "the device is locked", details: nil)
    case SecureKeysError.keychain(let status):
      return SecureKeysPigeonError(code: "internal", message: "keychain status \(status)", details: nil)
    default:
      return SecureKeysPigeonError(code: "internal", message: "unexpected error", details: nil)
    }
  }
}
