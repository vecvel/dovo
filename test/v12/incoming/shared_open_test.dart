// The iOS Share Extension's links. "Save to Dovo" saves the items into the inbox and opens
// `dovo://open-shared?batch=<id>`; the app opens the batch's first item once the inbox import kept
// it in the library, whichever of the link and the import run comes first. "Open in Dovo" opens
// `dovo://open-shared?batch=<id>&mode=view`: shown, never imported.

import 'package:dovo/wiring/shared_open_wiring.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:flutter_test/flutter_test.dart';

FileEntry _entry(int n, String name) => FileEntry(
      id: EntryId.parse('fe_${n.toString().padLeft(16, '0')}'),
      folderId: FolderId.parse('fd_0123456789abcdef'),
      displayName: name,
      kind: FileKind.video,
      sizeBytes: 1,
      addedAt: DateTime.utc(2026, 11, 25),
      modifiedAt: DateTime.utc(2026, 11, 25),
      sourceHint: SourceHint.shareExtension,
    );

InboxRunResult _run(Map<String, List<FileEntry>> batches) => InboxRunResult(
      batches: batches.length,
      imported: [for (final e in batches.values) ...e],
      entriesByBatch: batches,
    );

void main() {
  test('only the extension link names a batch', () {
    expect(sharedOpenBatchOf('dovo://open-shared?batch=1700-ab'), '1700-ab');
    expect(sharedOpenBatchOf('  dovo://open-shared?batch=1700-ab\n'), '1700-ab');
    expect(sharedOpenBatchOf('dovo://open-shared'), isNull);
    expect(sharedOpenBatchOf('dovo://open-shared?batch='), isNull);
    expect(sharedOpenBatchOf('dovo://https://example.com/a.mp4'), isNull);
    expect(sharedOpenBatchOf('/var/mobile/clip.mov'), isNull);
    expect(sharedOpenBatchOf('https://open-shared?batch=x'), isNull);
  });

  test('Open in Dovo names its batch only as a view link', () {
    expect(sharedViewBatchOf('dovo://open-shared?batch=1700-ab&mode=view'), '1700-ab');
    expect(sharedOpenBatchOf('dovo://open-shared?batch=1700-ab&mode=view'), isNull, reason: 'never waits for an import');
    expect(sharedViewBatchOf('dovo://open-shared?batch=1700-ab'), isNull, reason: 'Save to Dovo imports');
    expect(sharedViewBatchOf('dovo://open-shared?mode=view'), isNull);
  });

  test('a link that comes first opens the first item of its batch when the run imports it', () {
    final opens = SharedOpenRequests();
    final clip = _entry(1, 'Clip.mov');
    final photo = _entry(2, 'IMG.HEIC');

    expect(opens.request('b1'), isNull, reason: 'not imported yet: it waits');
    final result = _run({'b1': [clip, photo]});
    expect(opens.claim(result), [clip]);
    expect(opens.onlyOpenRequests(result), isTrue, reason: 'the opened item is the feedback; no saved toast');
    expect(opens.claim(result), isEmpty, reason: 'opened once');
  });

  test('a run that comes first is remembered for the link that follows', () {
    final opens = SharedOpenRequests();
    final clip = _entry(1, 'Clip.mov');
    expect(opens.claim(_run({'b1': [clip]})), isEmpty);
    expect(opens.request('b1'), clip);
    expect(opens.request('b1'), isNull, reason: 'handed out once');
  });

  test('a plain Save batch in the same run keeps its toast', () {
    final opens = SharedOpenRequests();
    final opened = _entry(1, 'Clip.mov');
    final saved = _entry(2, 'Lease.pdf');
    opens.request('open');
    final result = _run({'open': [opened], 'save': [saved]});
    expect(opens.claim(result), [opened]);
    expect(opens.onlyOpenRequests(result), isFalse);
  });

  test('only a few unrequested batches are remembered', () {
    final opens = SharedOpenRequests(memory: 2);
    for (var i = 0; i < 3; i++) {
      opens.claim(_run({'b$i': [_entry(i, 'f$i.mov')]}));
    }
    expect(opens.request('b0'), isNull, reason: 'the oldest was forgotten');
    expect(opens.request('b2')?.displayName, 'f2.mov');
  });
}
