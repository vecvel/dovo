// OWNER: AIS-11
//
// XCTests of danaview_secure_keys on the iOS simulator (AIS-11 acceptance): the Keychain store's
// set / get / delete / list round trip, the item's accessibility attribute
// (kSecAttrAccessibleWhenUnlockedThisDeviceOnly) and synchronizable = false, the last4 rule shared
// with Dart, argument checks, and the host API's threading and error codes. The tests write only to
// their own Keychain service (com.vecvel.danaview.ai.tests) and remove it afterwards; one test
// checks the plugin's default service name. Run with packages/danaview_secure_keys/tool/run_ios_tests.sh.

import Flutter
import Security
import XCTest

@testable import danaview_secure_keys

private let testService = "com.vecvel.danaview.ai.tests"

private func bytes(_ s: String) -> Data { Data(s.utf8) }

final class KeychainKeyStoreTests: XCTestCase {
  private var store: KeychainKeyStore!

  override func setUpWithError() throws {
    store = KeychainKeyStore(service: testService)
    try store.deleteAll()
  }

  override func tearDownWithError() throws {
    try store.deleteAll()
  }

  func testDefaultServiceIsTheD46Service() {
    XCTAssertEqual(KeychainKeyStore.defaultService, "com.vecvel.danaview.ai")
    XCTAssertEqual(KeychainKeyStore().service, "com.vecvel.danaview.ai")
  }

  func testSetGetListDeleteRoundTrip() throws {
    XCTAssertNil(try store.get(account: "openai"))
    XCTAssertEqual(try store.list(), [])

    let t1 = Date(timeIntervalSince1970: 1_800_000_000.123)
    try store.set(account: "openai", secret: bytes("sk-proj-0000000000-ABCD"), now: t1)
    try store.set(account: "anthropic", secret: bytes("sk-ant-1111111111-WXYZ"), now: t1)
    XCTAssertEqual(try store.get(account: "openai"), bytes("sk-proj-0000000000-ABCD"))
    XCTAssertEqual(try store.get(account: "anthropic"), bytes("sk-ant-1111111111-WXYZ"))

    XCTAssertEqual(try store.list(), [
      SecureKeyRecord(account: "anthropic", last4: "WXYZ", updatedAtMs: 1_800_000_000_123),
      SecureKeyRecord(account: "openai", last4: "ABCD", updatedAtMs: 1_800_000_000_123),
    ])

    // Replacing updates the secret, last4 and time in place (still one item).
    let t2 = t1.addingTimeInterval(60)
    try store.set(account: "openai", secret: bytes("sk-proj-2222222222-EFGH"), now: t2)
    XCTAssertEqual(try store.get(account: "openai"), bytes("sk-proj-2222222222-EFGH"))
    let openai = try store.list().filter { $0.account == "openai" }
    XCTAssertEqual(openai, [SecureKeyRecord(account: "openai", last4: "EFGH", updatedAtMs: 1_800_000_060_123)])

    try store.delete(account: "openai")
    XCTAssertNil(try store.get(account: "openai"))
    XCTAssertNoThrow(try store.delete(account: "openai"), "deleting a missing key is not an error")
    XCTAssertEqual(try store.list().map(\.account), ["anthropic"])
  }

  func testItemIsWhenUnlockedThisDeviceOnlyAndNotSynchronizable() throws {
    try store.set(account: "gemini", secret: bytes("AIzaSy-0000000000-QRST"))
    let attributes = try XCTUnwrap(try store.attributes(account: "gemini"))
    XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    XCTAssertEqual(attributes[kSecAttrService as String] as? String, testService)
    XCTAssertEqual(attributes[kSecAttrAccount as String] as? String, "gemini")
    let sync = attributes[kSecAttrSynchronizable as String]
    XCTAssertTrue(sync == nil || (sync as? NSNumber)?.boolValue == false, "the key must never sync to iCloud")

    // The item is a generic password, and a synchronizable query does not find it.
    let syncQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: testService,
      kSecAttrAccount as String: "gemini",
      kSecAttrSynchronizable as String: kCFBooleanTrue as Any,
    ]
    XCTAssertEqual(SecItemCopyMatching(syncQuery as CFDictionary, nil), errSecItemNotFound)
  }

  func testReplacingAnItemWrittenWithAnotherAccessibilityResetsIt() throws {
    // An item left by an older build with a weaker class is brought back to ThisDeviceOnly on save.
    let legacy: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: testService,
      kSecAttrAccount as String: "groq",
      kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
      kSecValueData as String: bytes("old"),
    ]
    XCTAssertEqual(SecItemAdd(legacy as CFDictionary, nil), errSecSuccess)
    XCTAssertEqual(try store.list().map(\.last4), [""], "an item without metadata lists with an empty last4")
    try store.set(account: "groq", secret: bytes("gsk_0000000000_LMNO"))
    let attributes = try XCTUnwrap(try store.attributes(account: "groq"))
    XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    XCTAssertEqual(try store.get(account: "groq"), bytes("gsk_0000000000_LMNO"))
    XCTAssertEqual(try store.list().map(\.last4), ["LMNO"])
  }

  func testServicesAreIsolated() throws {
    let other = KeychainKeyStore(service: testService + ".other")
    defer { try? other.deleteAll() }
    try store.set(account: "openai", secret: bytes("sk-0000000000-AAAA"))
    try other.set(account: "openai", secret: bytes("sk-0000000000-BBBB"))
    XCTAssertEqual(try store.get(account: "openai"), bytes("sk-0000000000-AAAA"))
    try other.deleteAll()
    XCTAssertEqual(try store.get(account: "openai"), bytes("sk-0000000000-AAAA"))
  }

  func testBinarySecretRoundTrips() throws {
    let secret = Data((0..<256).map { UInt8($0) })
    try store.set(account: "binary", secret: secret)
    XCTAssertEqual(try store.get(account: "binary"), secret)
  }

  func testArgumentChecks() {
    for bad in ["", "OpenAI", "open ai", "a/b", String(repeating: "a", count: 65), "é"] {
      XCTAssertFalse(KeychainKeyStore.isValidAccount(bad), bad)
      XCTAssertThrowsError(try store.set(account: bad, secret: bytes("sk-0000000000"))) {
        guard case SecureKeysError.invalidArgument = $0 else { return XCTFail("\($0)") }
      }
      XCTAssertThrowsError(try store.get(account: bad))
      XCTAssertThrowsError(try store.delete(account: bad))
    }
    for good in ["openai", "anthropic", "open.router", "a_b-c", String(repeating: "z", count: 64), "0"] {
      XCTAssertTrue(KeychainKeyStore.isValidAccount(good), good)
    }
    XCTAssertThrowsError(try store.set(account: "openai", secret: Data())) {
      guard case SecureKeysError.invalidArgument = $0 else { return XCTFail("\($0)") }
    }
    XCTAssertThrowsError(try store.set(account: "openai", secret: Data(count: KeychainKeyStore.maxSecretBytes + 1)))
    XCTAssertNoThrow(try store.set(account: "openai", secret: Data(repeating: 0x61, count: KeychainKeyStore.maxSecretBytes)))
  }

  func testLast4MatchesTheDartRule() {
    // Same vectors as test/secure_key_store_test.dart.
    XCTAssertEqual(KeychainKeyStore.last4(of: bytes("sk-proj-abcdWXYZ")), "WXYZ")
    XCTAssertEqual(KeychainKeyStore.last4(of: bytes("12345678")), "5678")
    XCTAssertEqual(KeychainKeyStore.last4(of: bytes("1234567")), "")
    XCTAssertEqual(KeychainKeyStore.last4(of: bytes("")), "")
    XCTAssertEqual(KeychainKeyStore.last4(of: bytes("key-ünï-çødé")), "çødé")
    XCTAssertEqual(KeychainKeyStore.last4(of: Data([0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0xFF])), "efg\u{FFFD}")
  }
}

final class SecureKeysHostApiTests: XCTestCase {
  private var store: KeychainKeyStore!
  private var api: SecureKeysHostApiImpl!

  override func setUpWithError() throws {
    store = KeychainKeyStore(service: testService)
    try store.deleteAll()
    api = SecureKeysHostApiImpl(store: store)
  }

  override func tearDownWithError() throws {
    try store.deleteAll()
  }

  private func reply<T>(_ call: (@escaping (Result<T, Error>) -> Void) -> Void, file: StaticString = #filePath, line: UInt = #line) -> Result<T, Error> {
    let done = expectation(description: "reply")
    var out: Result<T, Error>?
    call { result in
      XCTAssertTrue(Thread.isMainThread, "replies arrive on the main thread", file: file, line: line)
      out = result
      done.fulfill()
    }
    wait(for: [done], timeout: 10)
    return out!
  }

  func testRoundTripThroughTheHostApi() throws {
    let secret = FlutterStandardTypedData(bytes: bytes("sk-ant-0000000000-IJKL"))
    _ = try reply { self.api.set(account: "anthropic", secret: secret, completion: $0) }.get()
    let read = try reply { self.api.get(account: "anthropic", completion: $0) }.get()
    XCTAssertEqual(read?.data, bytes("sk-ant-0000000000-IJKL"))
    let listed = try reply { self.api.list(completion: $0) }.get()
    XCTAssertEqual(listed.map(\.account), ["anthropic"])
    XCTAssertEqual(listed.first?.last4, "IJKL")
    XCTAssertGreaterThan(listed.first?.updatedAtMs ?? 0, 1_700_000_000_000)
    XCTAssertEqual(try reply { self.api.status(completion: $0) }.get(), .ok)
    _ = try reply { self.api.delete(account: "anthropic", completion: $0) }.get()
    XCTAssertNil(try reply { self.api.get(account: "anthropic", completion: $0) }.get())
  }

  func testErrorsUseThePigeonCodesWithoutTheAccount() {
    let result = reply { self.api.set(account: "Secret Account", secret: FlutterStandardTypedData(bytes: bytes("x")), completion: $0) }
    guard case .failure(let error as SecureKeysPigeonError) = result else { return XCTFail("expected a Pigeon error") }
    XCTAssertEqual(error.code, "invalidArgument")
    XCTAssertFalse((error.message ?? "").contains("Secret Account"))

    XCTAssertEqual(SecureKeysHostApiImpl.pigeonError(SecureKeysError.locked).code, "locked")
    let internalError = SecureKeysHostApiImpl.pigeonError(SecureKeysError.keychain(errSecDecode))
    XCTAssertEqual(internalError.code, "internal")
    XCTAssertEqual(internalError.message, "keychain status \(errSecDecode)")
  }

  func testWorkRunsOffTheMainThread() {
    // The store is called from the host API's serial queue: a call made on the main thread returns
    // before the Keychain is touched, and the reply comes back later on the main thread.
    var replied = false
    let done = expectation(description: "reply")
    api.list { _ in
      replied = true
      done.fulfill()
    }
    XCTAssertFalse(replied, "the reply is asynchronous")
    wait(for: [done], timeout: 10)
  }
}
