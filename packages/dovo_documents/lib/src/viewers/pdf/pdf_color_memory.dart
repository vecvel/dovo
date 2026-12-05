// OWNER: HOM-29
//
// The colours a person added with "+" in the PDF tool bars (owner 2026-11-26): newest first, at
// most [PdfColorMemory.limit], shown after the built-in colours in every colour row (markup, pen,
// text, signature ink), and the signature ink last chosen; kept in a small JSON file so they are
// there next time. Files written before the ink was kept hold the colour list alone.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// The added colours, kept in [file] (in memory only without one).
class PdfColorMemory extends ChangeNotifier {
  /// The memory backed by [file].
  PdfColorMemory({this.file});

  /// At most this many added colours are kept.
  static const int limit = 8;

  /// Where the colours are kept, or null.
  final File? file;

  List<int> _colors = const [];
  int? _signInk;
  bool _loaded = false;

  /// The added colours, newest first (opaque ARGB).
  List<int> get colors => _colors;

  /// The ink signatures were last placed in (opaque ARGB), or null for each one as it was saved.
  int? get signInk => _signInk;

  set signInk(int? value) {
    final v = value == null ? null : value | 0xFF000000;
    if (v == _signInk) return;
    _signInk = v;
    notifyListeners();
    _save();
  }

  /// Reads the file once; a missing or broken file is an empty memory.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final f = file;
    if (f == null) return;
    try {
      final json = jsonDecode(await f.readAsString());
      final list = json is Map ? json['colors'] : json;
      if (list is List) {
        _colors = List.unmodifiable([for (final v in list.take(limit)) if (v is int) v | 0xFF000000]);
      }
      if (json is Map) {
        if (json['signInk'] case final int ink) _signInk = ink | 0xFF000000;
      }
      notifyListeners();
    } on Object {
      // No file yet, or one that isn't ours: start empty.
    }
  }

  /// Adds [color] at the front (moving it there when it is already kept).
  void add(int color) {
    final c = color | 0xFF000000;
    _colors = List.unmodifiable([c, ..._colors.where((e) => e != c)].take(limit));
    notifyListeners();
    _save();
  }

  void _save() {
    final f = file;
    if (f == null) return;
    final json = jsonEncode({'colors': _colors, if (_signInk != null) 'signInk': _signInk});
    f.parent.create(recursive: true).then((_) => f.writeAsString(json, flush: true)).ignore();
  }
}
