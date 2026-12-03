// Finds code written twice: the same block of shipped Dart code (15 lines or more) in two places.
// Comments, whitespace and the names of locals are ignored, so a copy with renamed variables still
// counts; member names, types and literals must match. Used by duplicate_code_test.dart, and as a
// report from the repo root:
//
//   dart run test/architecture/duplicate_code.dart [min-lines]

import 'dart:io';

/// One copy: a range of lines in a file.
class CodeRange {
  const CodeRange(this.path, this.firstLine, this.lastLine);

  final String path;
  final int firstLine;
  final int lastLine;

  int get lines => lastLine - firstLine + 1;

  @override
  String toString() => '$path:$firstLine-$lastLine';
}

/// The same code in two places. [key] names the copy independently of line numbers (the normalised
/// tokens' hash and both files), so a known copy stays known while the files around it change.
class Duplicate {
  const Duplicate(this.a, this.b, this.tokens, this.key);

  final CodeRange a;
  final CodeRange b;
  final int tokens;
  final String key;

  int get lines => a.lines < b.lines ? a.lines : b.lines;

  @override
  String toString() => '$key  ${a.lines} lines  $a  =  $b';
}

/// Directories never scanned.
const _skippedDirs = {'build', '.dart_tool', 'third_party', 'node_modules', 'Pods', 'ephemeral', 'example', 'pigeon', 'generated'};

/// The shipped Dart files under [root]: the app's lib/ and every package's lib/, without generated
/// code. Paths are repo-relative with `/`.
List<String> shippedDartFiles(Directory root) {
  final out = <String>[];
  void walk(Directory dir) {
    for (final e in dir.listSync(followLinks: false)) {
      final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (e is Directory) {
        if (!name.startsWith('.') && !_skippedDirs.contains(name)) walk(e);
      } else if (e is File && name.endsWith('.dart') && !_generated(name)) {
        out.add(e.path.substring(root.path.length + 1).replaceAll(r'\', '/'));
      }
    }
  }

  final app = Directory('${root.path}/lib');
  if (app.existsSync()) walk(app);
  final packages = Directory('${root.path}/packages');
  if (packages.existsSync()) {
    for (final p in packages.listSync().whereType<Directory>()) {
      final lib = Directory('${p.path}/lib');
      if (lib.existsSync()) walk(lib);
    }
  }
  return out..sort();
}

bool _generated(String name) =>
    name.endsWith('.g.dart') || name.endsWith('.freezed.dart') || name.endsWith('.gr.dart') || name.endsWith('.pb.dart');

/// Every copy of [minLines] lines or more among [files] (repo-relative paths under [root]). A copy
/// must use at least [minDistinct] different tokens, so repetitive runs (a list of fields of one
/// type, a table of numbers) that only look alike are not copies.
List<Duplicate> findDuplicates(Directory root, List<String> files, {int minLines = 15, int window = 40, int minDistinct = 24}) {
  final intern = <String, int>{};
  final tokens = <List<int>>[];
  final lines = <List<int>>[];
  for (final path in files) {
    final source = File('${root.path}/$path').readAsStringSync();
    final (t, l) = _normalised(source, intern);
    tokens.add(t);
    lines.add(l);
  }

  // Seeds: every window of [window] tokens, by hash.
  const base = 1000003;
  var power = 1;
  for (var i = 0; i < window; i++) {
    power *= base;
  }
  final seeds = <int, List<int>>{}; // hash -> packed (file << 32 | position)
  for (var f = 0; f < tokens.length; f++) {
    final t = tokens[f];
    if (t.length < window) continue;
    var h = 0;
    for (var i = 0; i < t.length; i++) {
      h = h * base + t[i] + 1;
      if (i >= window) h -= (t[i - window] + 1) * power;
      if (i >= window - 1) (seeds[h] ??= []).add(f << 32 | (i - window + 1));
    }
  }

  final texts = intern.keys.toList(); // id -> token text (ids are handed out in order)
  final found = <Duplicate>[];
  final seen = <String>{};
  for (final group in seeds.values) {
    if (group.length < 2) continue;
    // Compare each occurrence with the first; a block repeated many times is reported against it.
    final first = group.first;
    for (final other in group.skip(1)) {
      final fa = first >> 32, pa = first & 0xffffffff;
      final fb = other >> 32, pb = other & 0xffffffff;
      final ta = tokens[fa], tb = tokens[fb];
      // Only the start of a maximal match: the tokens before must differ.
      if (pa > 0 && pb > 0 && ta[pa - 1] == tb[pb - 1]) continue;
      var n = 0;
      final limit = fa == fb ? pb - pa : null; // a copy within one file must not overlap itself
      while (pa + n < ta.length && pb + n < tb.length && ta[pa + n] == tb[pb + n] && (limit == null || n < limit)) {
        n++;
      }
      if (n < window) continue;
      final a = CodeRange(files[fa], lines[fa][pa], lines[fa][pa + n - 1]);
      final b = CodeRange(files[fb], lines[fb][pb], lines[fb][pb + n - 1]);
      if (a.lines < minLines || b.lines < minLines) continue;
      if (ta.sublist(pa, pa + n).toSet().length < minDistinct) continue;
      final key = _key([for (final t in ta.sublist(pa, pa + n)) texts[t]], a.path, b.path);
      if (seen.add('$a $b')) found.add(Duplicate(a, b, n, key));
    }
  }
  // Largest first; a copy overlapping a larger one between the same two files is part of it.
  found.sort((x, y) => y.tokens != x.tokens ? y.tokens.compareTo(x.tokens) : x.a.toString().compareTo(y.a.toString()));
  bool overlaps(CodeRange r, CodeRange s) => r.path == s.path && r.firstLine <= s.lastLine && s.firstLine <= r.lastLine;
  final kept = <Duplicate>[];
  for (final d in found) {
    final inside = kept.any((k) =>
        (overlaps(k.a, d.a) && overlaps(k.b, d.b)) || (overlaps(k.a, d.b) && overlaps(k.b, d.a)));
    if (!inside) kept.add(d);
  }
  return kept;
}

String _key(List<String> tokens, String a, String b) {
  // FNV-1a over the token text (not the interned ids, which depend on every other file scanned).
  var h = 0xcbf29ce484222325;
  for (final t in tokens) {
    for (final c in t.codeUnits) {
      h ^= c;
      h *= 0x100000001b3;
    }
    h ^= 0xff; // token separator
    h *= 0x100000001b3;
  }
  final paths = [a, b]..sort();
  return '${(h & 0xffffffffffff).toRadixString(16).padLeft(12, '0')}:${tokens.length}:${paths.join('|')}';
}

const _keywords = {
  'abstract', 'as', 'assert', 'async', 'await', 'base', 'break', 'case', 'catch', 'class', 'const', //
  'continue', 'covariant', 'default', 'deferred', 'do', 'dynamic', 'else', 'enum', 'export', 'extends',
  'extension', 'external', 'factory', 'false', 'final', 'finally', 'for', 'Function', 'get', 'hide', 'if',
  'implements', 'import', 'in', 'interface', 'is', 'late', 'library', 'mixin', 'new', 'null', 'of', 'on',
  'operator', 'part', 'required', 'rethrow', 'return', 'sealed', 'set', 'show', 'static', 'super', 'switch',
  'sync', 'this', 'throw', 'true', 'try', 'typedef', 'var', 'void', 'when', 'while', 'with', 'yield',
};

/// The code tokens of [source] as interned ids, with the line of each. Comments and directives
/// (import, export, part, library) are dropped; a name that starts lower-case, is not a keyword,
/// is not after `.` and is not called is a local or field and becomes one placeholder, so renamed
/// variables still match.
(List<int>, List<int>) _normalised(String source, Map<String, int> intern) {
  final raw = <(String, int, bool)>[]; // text, line, is identifier
  var i = 0, line = 1;
  final n = source.length;
  int id(String s) => intern.putIfAbsent(s, () => intern.length);

  void readString(int quoteStart) {
    // At a quote (optionally after r). Appends one literal token.
    final startLine = line;
    var j = quoteStart;
    final isRaw = j > 0 && source[j - 1] == 'r' && (j < 2 || !_identChar(source.codeUnitAt(j - 2)));
    final q = source[j];
    final triple = j + 2 < n && source[j + 1] == q && source[j + 2] == q;
    final close = triple ? q * 3 : q;
    j += triple ? 3 : 1;
    final buf = StringBuffer(close);
    while (j < n) {
      if (source.startsWith(close, j)) {
        j += close.length;
        break;
      }
      final c = source[j];
      if (c == '\n') line++;
      if (!isRaw && c == r'\' && j + 1 < n) {
        buf.write(source.substring(j, j + 2));
        j += 2;
        continue;
      }
      if (!isRaw && c == r'$' && j + 1 < n && source[j + 1] == '{') {
        // Interpolated code: copied verbatim up to the matching brace (nested strings included).
        var depth = 0, k = j + 1;
        while (k < n) {
          final ch = source[k];
          if (ch == '\n') line++;
          if (ch == '{') depth++;
          if (ch == '}' && --depth == 0) break;
          if (ch == "'" || ch == '"') {
            final quote = ch;
            k++;
            while (k < n && source[k] != quote) {
              if (source[k] == r'\') k++;
              k++;
            }
          }
          k++;
        }
        buf.write(source.substring(j, k < n ? k + 1 : n));
        j = k + 1;
        continue;
      }
      buf.write(c);
      j++;
    }
    raw.add((buf.toString(), startLine, false));
    i = j;
  }

  while (i < n) {
    final c = source.codeUnitAt(i);
    if (c == 0x0A) {
      line++;
      i++;
    } else if (c == 0x20 || c == 0x09 || c == 0x0D) {
      i++;
    } else if (source.startsWith('//', i)) {
      while (i < n && source.codeUnitAt(i) != 0x0A) {
        i++;
      }
    } else if (source.startsWith('/*', i)) {
      var depth = 0;
      while (i < n) {
        if (source.startsWith('/*', i)) {
          depth++;
          i += 2;
        } else if (source.startsWith('*/', i)) {
          i += 2;
          if (--depth == 0) break;
        } else {
          if (source.codeUnitAt(i) == 0x0A) line++;
          i++;
        }
      }
    } else if (c == 0x27 || c == 0x22) {
      if (raw.isNotEmpty && raw.last.$1 == 'r' && raw.last.$3 && i > 0 && source[i - 1] == 'r') raw.removeLast();
      readString(i);
    } else if (_identStart(c)) {
      var j = i + 1;
      while (j < n && _identChar(source.codeUnitAt(j))) {
        j++;
      }
      raw.add((source.substring(i, j), line, true));
      i = j;
    } else if (c >= 0x30 && c <= 0x39) {
      var j = i + 1;
      while (j < n && (_identChar(source.codeUnitAt(j)) || source[j] == '.' && j + 1 < n && _digit(source.codeUnitAt(j + 1)))) {
        j++;
      }
      raw.add((source.substring(i, j), line, false));
      i = j;
    } else {
      // Punctuation: the longest of the multi-character operators that start here.
      var len = 1;
      for (final op in const ['>>>=', '...?', '??=', '>>>', '...', '<<=', '>>=', '~/=', '==', '!=', '<=', '>=', '&&', '||', '??', '?.', '..', '=>', '++', '--', '+=', '-=', '*=', '/=', '%=', '&=', '|=', '^=', '<<', '>>', '~/']) {
        if (source.startsWith(op, i)) {
          len = op.length;
          break;
        }
      }
      raw.add((source.substring(i, i + len), line, false));
      i += len;
    }
  }

  // Drop directives: from `import`/`export`/`part`/`library` at the top level up to `;`.
  final tokens = <int>[], lines = <int>[];
  var depth = 0;
  for (var k = 0; k < raw.length; k++) {
    final (text, ln, ident) = raw[k];
    if (depth == 0 && ident && (text == 'import' || text == 'export' || text == 'part' || text == 'library')) {
      while (k < raw.length && raw[k].$1 != ';') {
        k++;
      }
      continue;
    }
    if (text == '{' || text == '(' || text == '[') depth++;
    if (text == '}' || text == ')' || text == ']') depth--;
    var t = text;
    if (ident && !_keywords.contains(text)) {
      // A private name counts by its first letter after the underscores (`_I32VD` is a type).
      final bare = text.replaceFirst(RegExp(r'^_+'), '');
      final first = bare.isEmpty ? 0x5F : bare.codeUnitAt(0);
      final lower = (first >= 0x61 && first <= 0x7A) || first == 0x5F;
      final afterDot = k > 0 && (raw[k - 1].$1 == '.' || raw[k - 1].$1 == '?.' || raw[k - 1].$1 == '..');
      final called = k + 1 < raw.length && (raw[k + 1].$1 == '(' || raw[k + 1].$1 == '<');
      final named = k + 1 < raw.length && raw[k + 1].$1 == ':'; // named argument or map key
      if (lower && !afterDot && !called && !named) t = r'$v';
    }
    tokens.add(id(t));
    lines.add(ln);
  }
  return (tokens, lines);
}

bool _identStart(int c) => (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x24;
bool _identChar(int c) => _identStart(c) || _digit(c);
bool _digit(int c) => c >= 0x30 && c <= 0x39;

void main(List<String> args) {
  final minLines = args.isEmpty ? 15 : int.parse(args.first);
  final root = Directory.current;
  final files = shippedDartFiles(root);
  final watch = Stopwatch()..start();
  final dups = findDuplicates(root, files, minLines: minLines);
  for (final d in dups) {
    stdout.writeln(d);
  }
  final total = dups.fold<int>(0, (s, d) => s + d.lines);
  stdout.writeln('${files.length} files, ${dups.length} copies of $minLines+ lines ($total lines), ${watch.elapsedMilliseconds} ms');
}
