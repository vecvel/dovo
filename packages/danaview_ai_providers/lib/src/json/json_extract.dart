// OWNER: AIS-08
//
// JSON extraction from model output (AI_STUDIO_PLAN D-51 step 1): local repair only. Code fences and
// any text before the first `{` (and after its matching `}`) are stripped, and one trailing comma is
// tolerated. Anything else is unparseable: the batch is retried once with identical bytes, never
// "repaired" by asking the model again.

import 'dart:convert';

/// Why model output could not be read as a JSON object. Never carries the text (rule 30).
enum JsonExtractError {
  /// No `{` in the text.
  noObject,

  /// The object never closes (often a truncated reply).
  unterminated,

  /// Not valid JSON even after the allowed repairs.
  invalid,

  /// Valid JSON, but the top level is not an object.
  notAnObject,
}

/// Thrown by [extractJsonObject].
final class JsonExtractException implements Exception {
  /// Creates the exception.
  const JsonExtractException(this.error);

  /// Why.
  final JsonExtractError error;

  @override
  String toString() => 'JsonExtractException(${error.name})';
}

/// The JSON object in [text], after the D-51 local repairs. Throws [JsonExtractException].
Map<String, Object?> extractJsonObject(String text) {
  var s = _stripFence(text);
  final start = s.indexOf('{');
  if (start < 0) throw const JsonExtractException(JsonExtractError.noObject);
  final end = _matchingBrace(s, start);
  if (end < 0) throw const JsonExtractException(JsonExtractError.unterminated);
  s = s.substring(start, end + 1);
  Object? decoded;
  try {
    decoded = jsonDecode(s);
  } on FormatException {
    final commas = _trailingCommas(s);
    if (commas.length != 1) throw const JsonExtractException(JsonExtractError.invalid);
    try {
      decoded = jsonDecode(s.replaceRange(commas.single, commas.single + 1, ''));
    } on FormatException {
      throw const JsonExtractException(JsonExtractError.invalid);
    }
  }
  if (decoded is! Map<String, Object?>) throw const JsonExtractException(JsonExtractError.notAnObject);
  return decoded;
}

/// The body of the first fenced block (```json … ``` or ``` … ```), or [text] when there is none.
String _stripFence(String text) {
  final open = text.indexOf('```');
  if (open < 0) return text;
  final lineEnd = text.indexOf('\n', open + 3);
  if (lineEnd < 0) return text;
  final close = text.indexOf('```', lineEnd + 1);
  return close < 0 ? text.substring(lineEnd + 1) : text.substring(lineEnd + 1, close);
}

/// The index of the `}` closing the `{` at [start], ignoring braces inside strings; -1 if none.
int _matchingBrace(String s, int start) {
  var depth = 0;
  var inString = false;
  for (var i = start; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (inString) {
      if (c == 0x5C) {
        i++; // skip the escaped character
      } else if (c == 0x22) {
        inString = false;
      }
      continue;
    }
    if (c == 0x22) {
      inString = true;
    } else if (c == 0x7B || c == 0x5B) {
      depth++;
    } else if (c == 0x7D || c == 0x5D) {
      depth--;
      if (depth == 0) return c == 0x7D ? i : -1;
    }
  }
  return -1;
}

/// Offsets of commas outside strings that are followed only by whitespace and then `}` or `]`.
List<int> _trailingCommas(String s) {
  final out = <int>[];
  var inString = false;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (inString) {
      if (c == 0x5C) {
        i++;
      } else if (c == 0x22) {
        inString = false;
      }
      continue;
    }
    if (c == 0x22) {
      inString = true;
    } else if (c == 0x2C) {
      var j = i + 1;
      while (j < s.length && _isSpace(s.codeUnitAt(j))) {
        j++;
      }
      if (j < s.length && (s.codeUnitAt(j) == 0x7D || s.codeUnitAt(j) == 0x5D)) out.add(i);
    }
  }
  return out;
}

bool _isSpace(int c) => c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09;
