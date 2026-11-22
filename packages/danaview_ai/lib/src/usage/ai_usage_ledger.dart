// OWNER: AIS-43
//
// The shared usage ledger (AI_STUDIO_PLAN D-49, §7.1 D-70a; ARCH v1.2 §7.1, V2-205, V2-20): the
// provider-reported tokens of every send, per provider and calendar month on this device, for
// "This month on this device" in Settings › AI Studio. No prices (D-49). Stored in AiPrefsStore under
// `ai.usage.<provider>.<yyyymm>` (the shared layer's prefix; the AIS plan's `editor.ai.usage.*` key
// never shipped, V2-20).

import 'dart:convert';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:meta/meta.dart';

import '../prefs/ai_prefs_store.dart';

/// Usage totals of one provider in one month.
@immutable
final class AiUsageTotals {
  /// Creates totals.
  const AiUsageTotals({this.requests = 0, this.inputTokens = 0, this.outputTokens = 0, this.unreported = 0});

  /// Nothing used.
  static const AiUsageTotals zero = AiUsageTotals();

  /// Requests that got a reply.
  final int requests;

  /// Provider-reported input tokens.
  final int inputTokens;

  /// Provider-reported output tokens.
  final int outputTokens;

  /// Replies without a usage report (their tokens are unknown).
  final int unreported;

  /// Sums two totals.
  AiUsageTotals operator +(AiUsageTotals o) => AiUsageTotals(
        requests: requests + o.requests,
        inputTokens: inputTokens + o.inputTokens,
        outputTokens: outputTokens + o.outputTokens,
        unreported: unreported + o.unreported,
      );

  Map<String, int> _toJson() => {'r': requests, 'i': inputTokens, 'o': outputTokens, 'u': unreported};

  static AiUsageTotals _fromJson(String? raw) {
    if (raw == null) return zero;
    try {
      final m = jsonDecode(raw);
      if (m is! Map<String, Object?>) return zero;
      int read(String k) {
        final v = m[k];
        return v is int && v >= 0 ? v : 0;
      }

      return AiUsageTotals(requests: read('r'), inputTokens: read('i'), outputTokens: read('o'), unreported: read('u'));
    } on FormatException {
      return zero;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is AiUsageTotals &&
      other.requests == requests &&
      other.inputTokens == inputTokens &&
      other.outputTokens == outputTokens &&
      other.unreported == unreported;

  @override
  int get hashCode => Object.hash(requests, inputTokens, outputTokens, unreported);

  @override
  String toString() => 'AiUsageTotals(requests: $requests, in: $inputTokens, out: $outputTokens, unreported: $unreported)';
}

/// The device-local ledger every feature records into (D-49, D-70a).
final class AiUsageLedger {
  /// Creates the ledger over [prefs]; [clock] gives the local time that picks the month.
  AiUsageLedger(this._prefs, {DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  /// The prefix of every ledger key.
  static const String keyPrefix = 'ai.usage.';

  final AiPrefsStore _prefs;
  final DateTime Function() _clock;

  /// The key of [provider]'s totals in the month of [month] (local calendar).
  static String keyFor(AiProviderId provider, DateTime month) =>
      '$keyPrefix${provider.name}.${month.year.toString().padLeft(4, '0')}${month.month.toString().padLeft(2, '0')}';

  /// Records one reply from [provider]: its reported [usage], or an unreported request.
  Future<void> record(AiProviderId provider, LlmUsage? usage) {
    final key = keyFor(provider, _clock());
    final add = usage == null
        ? const AiUsageTotals(requests: 1, unreported: 1)
        : AiUsageTotals(requests: 1, inputTokens: usage.inputTokens, outputTokens: usage.outputTokens);
    final next = AiUsageTotals._fromJson(_prefs.getString(key)) + add;
    return _prefs.setString(key, jsonEncode(next._toJson()));
  }

  /// [provider]'s totals in the month of [month] (default: this month).
  AiUsageTotals totals(AiProviderId provider, {DateTime? month}) =>
      AiUsageTotals._fromJson(_prefs.getString(keyFor(provider, month ?? _clock())));

  /// Every provider's totals this month ("This month on this device").
  Map<AiProviderId, AiUsageTotals> thisMonth() => {for (final p in AiProviderId.values) p: totals(p)};

  /// Deletes the recorded usage of [provider], or of every provider (Reset).
  Future<void> reset({AiProviderId? provider}) async {
    final prefix = provider == null ? keyPrefix : '$keyPrefix${provider.name}.';
    for (final key in _prefs.keys().where((k) => k.startsWith(prefix)).toList()) {
      await _prefs.remove(key);
    }
  }
}
