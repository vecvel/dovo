// OWNER: AIS-04
//
// The s1 → s2 project migration (AI_STUDIO_PLAN D-53; ARCH v1.2 V2-03), the first production step
// of `Migrations.chain`.
//
// Schema 1 kept inline `<b>…</b>` / `<i>…</i>` markup in `SubtitleCue.text`; schema 2 keeps plain
// text plus style spans over grapheme ranges (D-52). For every cue (`"t":"cue"`) whose JSON has no
// `"sp"` key, v1's own parser (`parseCueMarkup`) splits the text into styled runs; the tags are
// stripped from `"text"` and every bold or italic run becomes a span (`{"s","e","b":true,"i":true}`)
// over the grapheme clusters that **start** inside it (a tag inside a cluster cannot split it).
// Adjacent spans of equal style are merged, so the result is normalized (I10).
//
// Everything else is untouched: other keys and unknown keys keep their values and order; `"sp"` is
// inserted where the schema-2 encoder writes it (after `text`, `origin`, `edited`).
//
// Idempotence: a cue that already has `"sp"` is skipped. A schema-2 encoder writes `"sp":[]` for a
// span-less cue whose plain text contains a literal `<b>`, `<i>` or `<u>` pattern
// ([hasLiteralCueMarkup], the literal-tag rule), and this step does the same for text whose
// literal brackets survive parsing (for example `<u>`, which v1 never parsed), so a migrated or
// schema-2 body is never re-read as markup.

import 'package:characters/characters.dart';

import 'package:dovo_data/files.dart' show MigrationStep;

import '../../eval/text_layout_spec.dart' show parseCueMarkup;

/// The production migration from schema 1 to schema 2 (see the file header).
const MigrationStep migrationS1ToS2 = MigrationStep(from: 1, name: 's1-to-s2', apply: _s1ToS2);

final RegExp _literalTag = RegExp(r'</?[bBiIuU]>');

/// Whether [text] contains something a markup parser would read as a `<b>`, `<i>` or `<u>` tag
/// (opening or closing, any case). The schema-2 encoder writes `"sp":[]` for such a cue when it has
/// no spans (the literal-tag rule), so the s1 → s2 step never turns the literal text into styling.
bool hasLiteralCueMarkup(String text) => text.contains('<') && _literalTag.hasMatch(text);

Map<String, Object?> _s1ToS2(Map<String, Object?> body) {
  final tracks = body['tracks'];
  if (tracks is! List) return body;
  for (final track in tracks) {
    if (track is! Map) continue;
    final items = track['items'];
    if (items is! List) continue;
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      if (item is Map<String, Object?> && item['t'] == 'cue' && !item.containsKey('sp')) {
        items[i] = migrateCueMarkup(item);
      }
    }
  }
  return body;
}

// Keys the schema-2 encoder writes before `"sp"`.
const Set<String> _beforeSpans = {'t', 'id', 'start', 'dur', 'text', 'origin', 'edited'};

/// One cue's s1 → s2 conversion: [cue] (a schema-1 cue object without `"sp"`) with its markup
/// turned into spans. Returns [cue] itself when there is nothing to change; never mutates it.
Map<String, Object?> migrateCueMarkup(Map<String, Object?> cue) {
  final text = cue['text'];
  if (text is! String || cue.containsKey('sp')) return cue;
  final runs = parseCueMarkup(text);
  final plain = runs.length == 1 ? runs.single.text : runs.map((r) => r.text).join();
  final spans = <Map<String, Object?>>[];
  if (plain != text) {
    // Grapheme cluster boundaries of the plain text (UTF-16 offsets), then each styled run's
    // clusters: those starting inside it.
    final bounds = <int>[0];
    for (final g in plain.characters) {
      bounds.add(bounds.last + g.length);
    }
    int firstClusterAtOrAfter(int offset) {
      var lo = 0, hi = bounds.length - 1;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (bounds[mid] >= offset) {
          hi = mid;
        } else {
          lo = mid + 1;
        }
      }
      return lo;
    }

    var offset = 0;
    for (final r in runs) {
      final from = offset;
      offset += r.text.length;
      if (!r.bold && !r.italic) continue;
      final s = firstClusterAtOrAfter(from);
      final e = firstClusterAtOrAfter(offset);
      if (e <= s) continue;
      final last = spans.isEmpty ? null : spans.last;
      if (last != null && last['e'] == s && last['b'] == (r.bold ? true : null) && last['i'] == (r.italic ? true : null)) {
        last['e'] = e;
        continue;
      }
      spans.add({'s': s, 'e': e, if (r.bold) 'b': true, if (r.italic) 'i': true});
    }
  }
  final needsSp = spans.isNotEmpty || hasLiteralCueMarkup(plain);
  if (plain == text && !needsSp) return cue;

  final out = <String, Object?>{};
  var inserted = !needsSp;
  for (final e in cue.entries) {
    if (!inserted && !_beforeSpans.contains(e.key)) {
      out['sp'] = List<Object?>.of(spans);
      inserted = true;
    }
    out[e.key] = e.key == 'text' ? plain : e.value;
  }
  if (!inserted) out['sp'] = List<Object?>.of(spans);
  return out;
}
