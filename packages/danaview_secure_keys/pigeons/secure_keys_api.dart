// OWNER: AIS-11
//
// The whole Pigeon surface of danaview_secure_keys (AIS plan D-46, AIS-11; ARCH v1.2 V2-25,
// V2-202). Regenerate from the package root (Mac only; Windows never runs Pigeon) with
//
//   dart run pigeon --input pigeons/secure_keys_api.dart
//
// and commit the generated Dart, Swift and Kotlin files (test/pigeon_regeneration_test.dart fails
// when they drift). Conventions:
//
// - Every method replies asynchronously (`@asyncCallback`: completion-handler / callback style,
//   no Swift concurrency and no Kotlin coroutines, as in the other plugins). The native side runs
//   Keychain / Keystore work on one serial background queue (iOS) or executor (Android), never on
//   the platform main thread, and replies on the main thread.
// - `account` is a provider id (`[a-z0-9._-]`, 1-64 characters, e.g. `openai`). `secret` is the
//   UTF-8 bytes of the API key, 1-4096 bytes. The native side never logs either (rule 30).
// - `last4` is derived natively from the secret when it is saved: the last four characters of its
//   UTF-8 text when the text has at least eight characters, else the empty string (a short secret
//   is never half revealed). It is stored next to the secret, so `list` never decrypts a secret.
// - Errors are `FlutterError(code: <SecureKeysErrorCode>, message: debug text with no account and
//   no secret, details: null)`. Codes: `invalidArgument` (bad account or secret), `locked` (the
//   device is locked and the store cannot be read yet; iOS errSecInteractionNotAllowed),
//   `keysLost` (Android: the wrapping key is gone or permanently invalidated; the file has been
//   wiped), `internal` (any other OS error; the message carries only the numeric status).
//   A host API that is not registered answers Pigeon's `channel-error`, which the Dart wrapper
//   maps to `notSupportedOnDevice`.
// - Times are integer milliseconds since the Unix epoch.

import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/src/pigeon/secure_keys_api.g.dart',
    dartOptions: DartOptions(),
    dartPackageName: 'danaview_secure_keys',
    swiftOut: 'ios/Classes/Glue/SecureKeysApi.g.swift',
    swiftOptions: SwiftOptions(errorClassName: 'SecureKeysPigeonError'),
    kotlinOut: 'android/src/main/kotlin/com/vecvel/danaview/securekeys/pigeon/SecureKeysApi.g.kt',
    kotlinOptions: KotlinOptions(
      package: 'com.vecvel.danaview.securekeys.pigeon',
      errorClassName: 'SecureKeysPigeonError',
    ),
  ),
)
/// Whether the saved keys can still be read.
enum SecureKeysStatusMsg {
  /// The store is usable (it may be empty).
  ok,

  /// Android only: the AndroidKeyStore wrapping key was deleted or permanently invalidated, so the
  /// saved keys can never be decrypted again. The native side has already wiped the key file; the
  /// UI asks the user to add the keys again. Reported once: after the wipe the status is `ok`.
  keysLost,
}

/// One saved key, without its secret.
class KeyInfoMsg {
  KeyInfoMsg({required this.account, required this.last4, required this.updatedAtMs});

  /// The provider id the key was saved under.
  String account;

  /// The last four characters of the key, or empty for a key shorter than eight characters.
  String last4;

  /// When the key was last saved, in milliseconds since the Unix epoch.
  int updatedAtMs;
}

/// The key store host API (Keychain on iOS, Keystore-wrapped file on Android).
@HostApi()
abstract class SecureKeysHostApi {
  /// Saves (adds or replaces) the secret of [account].
  @asyncCallback
  void set(String account, Uint8List secret);

  /// The secret of [account], or null when none is saved.
  @asyncCallback
  Uint8List? get(String account);

  /// Removes the secret of [account]; removing a missing key is not an error.
  @asyncCallback
  void delete(String account);

  /// Every saved key without its secret, sorted by account.
  @asyncCallback
  List<KeyInfoMsg> list();

  /// Whether the saved keys can still be read.
  @asyncCallback
  SecureKeysStatusMsg status();
}
