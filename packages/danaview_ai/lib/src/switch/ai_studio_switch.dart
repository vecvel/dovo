// OWNER: AIS-43
//
// AiStudioSwitch: the one app-level AI Studio switch (AI_STUDIO_PLAN D-45, §7.1 D-70a; ARCH v1.2
// §7.2 item 1, V2-20). Off by default; while off, AiLayer.client is AiOff and no feature can build a
// provider or a transport. The pref is `ai.enabled` from the start: the AIS plan's one-time migration
// from `editor.ai.enabled` is dropped because that key never shipped (V2-20, BP §4.1).

import 'dart:async';

import '../prefs/ai_prefs_store.dart';

/// The master switch of every AI feature in the app (editor, search, later camera and documents).
final class AiStudioSwitch {
  /// Creates the switch over [prefs]. [available] is false when AI Studio cannot run in this build
  /// or on this platform (the `DANAVIEW_AI_STUDIO` flag off, or a platform without a key store,
  /// V2-21); the switch then reads off and refuses to turn on.
  AiStudioSwitch(this._prefs, {this.available = true});

  /// The preference key (V2-20).
  static const String prefKey = 'ai.enabled';

  final AiPrefsStore _prefs;
  final StreamController<bool> _changes = StreamController<bool>.broadcast(sync: true);

  /// Whether AI Studio can be turned on in this build and on this platform.
  final bool available;

  /// Whether AI Studio is on. False by default (D-45) and whenever [available] is false.
  bool get enabled => available && (_prefs.getBool(prefKey) ?? false);

  /// The new value after every change (not the current one on listen).
  Stream<bool> get changes => _changes.stream;

  /// Turns AI Studio on or off. Turning it on while not [available] throws [StateError]; turning it
  /// off always works.
  Future<void> setEnabled(bool value) async {
    if (value && !available) throw StateError('AI Studio is not available in this build or on this platform.');
    if (value == enabled) return;
    await _prefs.setBool(prefKey, value);
    if (!_changes.isClosed) _changes.add(value);
  }

  /// Closes [changes].
  Future<void> dispose() => _changes.close();

  @override
  String toString() => 'AiStudioSwitch(${enabled ? 'on' : 'off'})';
}
