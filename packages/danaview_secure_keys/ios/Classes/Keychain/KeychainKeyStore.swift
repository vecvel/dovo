// OWNER: AIS-11
//
// The iOS key store (AIS plan D-46, ARCH v1.2 V2-202), free of Flutter so XCTest drives it directly:
// one kSecClassGenericPassword item per account under the service com.vecvel.danaview.ai,
// kSecAttrAccessibleWhenUnlockedThisDeviceOnly and kSecAttrSynchronizable = false, so a key never
// syncs to iCloud, is never part of an iTunes / iCloud backup that restores onto another device and
// can only be read while the device is unlocked. The item's kSecAttrGeneric holds a small JSON
// record {"l4": last4, "u": updatedAtMs}, so list() never reads a secret.
//
// Calls block on securityd: the plugin glue runs them on its own serial queue, never on the main
// thread. Nothing here logs (rule 30); errors carry only an OSStatus.

import Foundation
import Security

/// A key store failure, mapped to the Pigeon error codes by the glue.
enum SecureKeysError: Error, Equatable {
  /// The account or the secret is not acceptable (the message names the rule, never the value).
  case invalidArgument(String)
  /// The device is locked (errSecInteractionNotAllowed): the keys cannot be read yet.
  case locked
  /// Any other Keychain status.
  case keychain(OSStatus)
}

/// One saved key without its secret.
struct SecureKeyRecord: Equatable {
  let account: String
  let last4: String
  let updatedAtMs: Int64
}

/// The Keychain-backed key store.
final class KeychainKeyStore {
  /// The Keychain service of every AI provider key (D-46).
  static let defaultService = "com.vecvel.danaview.ai"
  /// The longest accepted secret, in bytes (the Dart side checks the same limit).
  static let maxSecretBytes = 4096
  /// The longest accepted account (provider id).
  static let maxAccountLength = 64

  let service: String

  init(service: String = KeychainKeyStore.defaultService) {
    self.service = service
  }

  // MARK: Rules shared with Dart

  /// 1-64 characters of [a-z0-9._-].
  static func isValidAccount(_ account: String) -> Bool {
    guard !account.isEmpty, account.utf8.count <= maxAccountLength else { return false }
    return account.utf8.allSatisfy { b in
      (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2E || b == 0x5F || b == 0x2D
    }
  }

  /// The last four Unicode scalars of the secret's UTF-8 text when it has at least eight, else ""
  /// (Dart's secureKeyLast4; malformed UTF-8 decodes with replacement characters).
  static func last4(of secret: Data) -> String {
    let scalars = Array(String(decoding: secret, as: UTF8.self).unicodeScalars)
    guard scalars.count >= 8 else { return "" }
    var out = String.UnicodeScalarView()
    out.append(contentsOf: scalars[(scalars.count - 4)...])
    return String(out)
  }

  // MARK: Operations

  /// Adds or replaces the secret of `account`.
  func set(account: String, secret: Data, now: Date = Date()) throws {
    try Self.check(account: account)
    guard !secret.isEmpty, secret.count <= Self.maxSecretBytes else {
      throw SecureKeysError.invalidArgument("secret must be 1-\(Self.maxSecretBytes) bytes")
    }
    let meta = Self.encodeMetadata(last4: Self.last4(of: secret), updatedAtMs: Int64((now.timeIntervalSince1970 * 1000).rounded()))
    let attributes: [String: Any] = [
      kSecValueData as String: secret,
      kSecAttrGeneric as String: meta,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    var status = SecItemUpdate(itemQuery(account: account) as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      let add = itemQuery(account: account).merging(attributes) { _, new in new }
      status = SecItemAdd(add as CFDictionary, nil)
    }
    try Self.check(status)
  }

  /// The secret of `account`, or nil when none is saved.
  func get(account: String) throws -> Data? {
    try Self.check(account: account)
    var query = itemQuery(account: account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &out)
    if status == errSecItemNotFound { return nil }
    try Self.check(status)
    return out as? Data
  }

  /// Removes the secret of `account` (a missing key is not an error).
  func delete(account: String) throws {
    try Self.check(account: account)
    let status = SecItemDelete(itemQuery(account: account) as CFDictionary)
    if status == errSecItemNotFound { return }
    try Self.check(status)
  }

  /// Every saved key of this service without its secret, sorted by account.
  func list() throws -> [SecureKeyRecord] {
    var query = itemQuery(account: nil)
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitAll
    var out: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &out)
    if status == errSecItemNotFound { return [] }
    try Self.check(status)
    let items = out as? [[String: Any]] ?? []
    return items.compactMap(Self.record(from:)).sorted { $0.account < $1.account }
  }

  /// Removes every key of this service (tests and a future "remove all keys").
  func deleteAll() throws {
    let status = SecItemDelete(itemQuery(account: nil) as CFDictionary)
    if status == errSecItemNotFound { return }
    try Self.check(status)
  }

  /// The Keychain attributes of `account`'s item (tests: accessibility and synchronizable checks).
  func attributes(account: String) throws -> [String: Any]? {
    var query = itemQuery(account: account)
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &out)
    if status == errSecItemNotFound { return nil }
    try Self.check(status)
    return out as? [String: Any]
  }

  // MARK: Helpers

  /// The query of one item (or of every item of the service when `account` is nil). Synchronizable
  /// is pinned to false, so an iCloud-synchronised item of the same name is never matched or made.
  private func itemQuery(account: String?) -> [String: Any] {
    var q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
    ]
    if let account { q[kSecAttrAccount as String] = account }
    return q
  }

  private static func check(account: String) throws {
    guard isValidAccount(account) else {
      throw SecureKeysError.invalidArgument("account must be 1-\(maxAccountLength) characters of [a-z0-9._-]")
    }
  }

  private static func check(_ status: OSStatus) throws {
    switch status {
    case errSecSuccess: return
    case errSecInteractionNotAllowed: throw SecureKeysError.locked
    default: throw SecureKeysError.keychain(status)
    }
  }

  static func encodeMetadata(last4: String, updatedAtMs: Int64) -> Data {
    let object: [String: Any] = ["l4": last4, "u": NSNumber(value: updatedAtMs)]
    return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
  }

  /// A record from an item's attributes; an item written without metadata falls back to an empty
  /// last4 and its modification date.
  private static func record(from attributes: [String: Any]) -> SecureKeyRecord? {
    guard let account = attributes[kSecAttrAccount as String] as? String else { return nil }
    var last4 = ""
    var updatedAtMs: Int64?
    if let data = attributes[kSecAttrGeneric as String] as? Data,
       let meta = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      last4 = meta["l4"] as? String ?? ""
      updatedAtMs = (meta["u"] as? NSNumber)?.int64Value
    }
    if updatedAtMs == nil, let date = attributes[kSecAttrModificationDate as String] as? Date {
      updatedAtMs = Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
    return SecureKeyRecord(account: account, last4: last4, updatedAtMs: updatedAtMs ?? 0)
  }
}
