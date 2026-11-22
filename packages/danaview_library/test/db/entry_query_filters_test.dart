// The Home's Sort and filter sheet filters (owner request 2026-11-22): Unwatched (never opened in
// Danaview) and the video length bounds read `last_opened_at` and `entry_meta.duration_us`.

import 'package:danaview_library/testing.dart';
import 'package:test/test.dart';

import '../organise/organise_harness.dart';
import '../support/sqlite_open.dart';

void main() {
  setUpAll(useHostSqlite);

  test('unopenedOnly and the duration bounds filter and count the same rows', () async {
    final store = await openTestStore(FakeLibraryClock(t0));
    final short = await importNamed(store, 'short.mp4');
    final long = await importNamed(store, 'long.mp4');
    final unknown = await importNamed(store, 'unknown.mp4');
    await store.write((w, _) {
      w.setMeta(short.id, const EntryMeta(duration: Duration(seconds: 30)));
      w.setMeta(long.id, const EntryMeta(duration: Duration(minutes: 12)));
    });
    await LibraryOrganiser(store).markOpened(long.id);

    List<String> names(EntryQuery q) => [for (final e in store.reader.entriesPage(q)) e.displayName];
    const shortQuery = EntryQuery(sort: EntrySortKey.name, descending: false, maxDurationUs: 60 * 1000000);
    const longQuery = EntryQuery(sort: EntrySortKey.name, descending: false, minDurationUs: 600 * 1000000);
    const unopened = EntryQuery(sort: EntrySortKey.name, descending: false, unopenedOnly: true);
    expect(names(shortQuery), ['short.mp4']);
    expect(names(longQuery), ['long.mp4']);
    expect(names(unopened), ['short.mp4', 'unknown.mp4']);
    expect(store.reader.countEntries(unopened), 2);
    expect(store.reader.countEntries(longQuery), 1);
    expect(unknown.id, isNot(short.id));
  });
}
