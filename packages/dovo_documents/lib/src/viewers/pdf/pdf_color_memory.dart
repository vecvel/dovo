// OWNER: HOM-29
//
// The colours a person added with "+" in the PDF tool bars (owner 2026-11-26): newest first, at
// most [PdfColorMemory.limit], shown after the built-in colours in every colour row (markup, pen,
// text, signature ink) and kept in a small JSON file so they are there next time.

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
  bool _loaded = false;

  /// The added colours, newest first (opaque ARGB).
  List<int> get colors => _colors;

  /// Reads the file once; a missing or broken file is an empty memory.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final f = file;
    if (f == null) return;
    try {
      final list = jsonDecode(await f.readAsString());
      if (list is List) {
        _colors = List.unmodifiable([for (final v in list.take(limit)) if (v is int) v | 0xFF000000]);
        notifyListeners();
      }
    } on Object {
      // No file yet, or one that isn't ours: start empty.
    }
  }

  /// Adds [color] at the front (moving it there when it is already kept).
  void add(int color) {
    final c = color | 0xFF000000;
    _colors = List.unmodifiable([c, ..._colors.where((e) => e != c)].take(limit));
    notifyListeners();
    final f = file;
    if (f != null) {
      f.parent.create(recursive: true).then((_) => f.writeAsString(jsonEncode(_colors), flush: true)).ignore();
    }
  }
}
