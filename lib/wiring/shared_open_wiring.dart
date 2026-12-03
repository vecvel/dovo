// The iOS Share Extension's links (ios/DovoShare). "Save to Dovo" writes the shared items into the
// App Group inbox, then opens `dovo://open-shared?batch=<batchId>`: the inbox import keeps the items
// in the library as usual, and this file pairs the link with the import run that handled its batch,
// so the first item of that batch opens in its viewer or the player. "Open in Dovo" writes an
// open-only batch the import never keeps and opens `dovo://open-shared?batch=<batchId>&mode=view`
// ([sharedViewBatchOf]): the app shows its files without saving them (openSharedBatchForViewing).
//
// The link and the run can arrive in either order (the app may import the batch on resume before
// the link is delivered), and from a cold start the link can come before the Home, which hosts the
// import, is built. [SharedOpenRequests] covers every order: a link waits for its batch, and a batch
// imported without a waiting link is remembered briefly for a link that follows.
//
// Nothing here logs the link, a name or a path.

import 'dart:collection';

import 'package:dovo_library/dovo_library.dart' show FileEntry, InboxRunResult;
import 'package:flutter/foundation.dart' show visibleForTesting;

/// The host of the Share Extension's links: `dovo://open-shared?batch=<batchId>[&mode=view]`.
const String sharedOpenHost = 'open-shared';

/// The inbox batch id a "Save to Dovo" link names (import, then open), or null for any other value.
String? sharedOpenBatchOf(String raw) => _sharedBatchOf(raw, view: false);

/// The open-only inbox batch id an "Open in Dovo" link names (show, never import), or null.
String? sharedViewBatchOf(String raw) => _sharedBatchOf(raw, view: true);

String? _sharedBatchOf(String raw, {required bool view}) {
  final s = raw.trim();
  if (!s.startsWith('dovo://')) return null;
  final uri = Uri.tryParse(s);
  if (uri == null || uri.host != sharedOpenHost) return null;
  if ((uri.queryParameters['mode'] == 'view') != view) return null;
  final batch = uri.queryParameters['batch']?.trim();
  return batch == null || batch.isEmpty ? null : batch;
}

/// Pairs "Save to Dovo" links with the inbox runs that import their batches.
final class SharedOpenRequests {
  /// Requests that remember at most [memory] imported batches no link asked for yet.
  SharedOpenRequests({this.memory = 8});

  /// How many unrequested batches are remembered for a link that arrives after their import.
  final int memory;

  final Set<String> _waiting = <String>{};
  final LinkedHashMap<String, FileEntry> _imported = LinkedHashMap<String, FileEntry>();
  final Set<String> _requested = <String>{};

  /// A link asked to open [batch]: the entry to open now when its import already ran, else null
  /// (the batch then waits for [claim]).
  FileEntry? request(String batch) {
    _remember(_requested, batch);
    final ready = _imported.remove(batch);
    if (ready != null) return ready;
    _waiting.add(batch);
    return null;
  }

  /// The entries [result] brings for waiting links (the first item of each batch, in import
  /// order); batches nobody asked for yet are remembered for a later [request].
  List<FileEntry> claim(InboxRunResult result) {
    final open = <FileEntry>[];
    for (final MapEntry(key: batch, value: entries) in result.entriesByBatch.entries) {
      if (entries.isEmpty) continue;
      if (_waiting.remove(batch)) {
        open.add(entries.first);
      } else {
        _imported.remove(batch);
        _imported[batch] = entries.first;
        while (_imported.length > memory) {
          _imported.remove(_imported.keys.first);
        }
      }
    }
    return open;
  }

  /// Whether every batch of [result] was asked for by a link, so the item opening is the feedback
  /// and the "saved" toast would only repeat it.
  bool onlyOpenRequests(InboxRunResult result) =>
      result.entriesByBatch.isNotEmpty && result.entriesByBatch.keys.every(_requested.contains);

  void _remember(Set<String> set, String batch) {
    set.add(batch);
    if (set.length > memory * 4) set.remove(set.first);
  }

  /// Forgets everything (tests).
  @visibleForTesting
  void reset() {
    _waiting.clear();
    _imported.clear();
    _requested.clear();
  }
}

/// The app's one set of "Save to Dovo" requests (the link handler and the inbox host share it).
final SharedOpenRequests sharedOpenRequests = SharedOpenRequests();
