// OWNER: AIS-08
//
// LlmResponse: JSON text, usage and finish reason (AI_STUDIO_PLAN D-48, D-49, §3.5).

/// Why the model stopped.
enum FinishReason {
  /// A normal end of output.
  stop,

  /// The output token cap cut the reply off; the batch fails as truncated (D-51).
  length,

  /// The provider's safety filter stopped the reply.
  contentFilter,

  /// Any other reason the provider reports.
  other,
}

/// Provider-reported token usage of one request (D-49).
final class LlmUsage {
  /// Creates a usage record.
  const LlmUsage({required this.inputTokens, required this.outputTokens})
      : assert(inputTokens >= 0),
        assert(outputTokens >= 0);

  /// Input (prompt) tokens.
  final int inputTokens;

  /// Output (completion) tokens.
  final int outputTokens;

  /// The sum.
  int get totalTokens => inputTokens + outputTokens;

  /// Adds [other].
  LlmUsage operator +(LlmUsage other) =>
      LlmUsage(inputTokens: inputTokens + other.inputTokens, outputTokens: outputTokens + other.outputTokens);

  @override
  bool operator ==(Object other) => other is LlmUsage && other.inputTokens == inputTokens && other.outputTokens == outputTokens;

  @override
  int get hashCode => Object.hash(inputTokens, outputTokens);

  @override
  String toString() => 'LlmUsage(in: $inputTokens, out: $outputTokens)';
}

/// A parsed reply: the model's JSON text (validated later by the contract, D-51).
final class LlmResponse {
  /// Creates a response.
  const LlmResponse({required this.json, this.usage, required this.finish, this.attempts = 1});

  /// The JSON text the model produced (not yet extracted or validated).
  final String json;

  /// Usage, when the provider reports it.
  final LlmUsage? usage;

  /// Why the model stopped.
  final FinishReason finish;

  /// HTTP attempts it took (1 + retries).
  final int attempts;

  /// Never shows the reply text (rule 30).
  @override
  String toString() => 'LlmResponse(${json.length} chars, $finish, $usage)';
}
