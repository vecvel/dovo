import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_sqlite/dovo_sqlite.dart';
import 'package:test/test.dart';

void main() {
  test('opens in-memory, runs multi-statement DDL, prepared statements, and reads typed rows', () {
    final db = dovoSqlite.openInMemory();
    addTearDown(db.dispose);

    db.execute('''
      CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT, score REAL, blob BLOB, extra TEXT);
      INSERT INTO items(id, name, score, blob, extra) VALUES (1, 'one', 2.5, x'010203', NULL);
    ''');

    final stmt = db.prepare('INSERT INTO items(id, name, score, blob, extra) VALUES (?, ?, ?, ?, ?)');
    addTearDown(stmt.dispose);
    stmt.execute([2, 'tüm', 3.75, Uint8List.fromList([4, 5]), '']);
    stmt.execute([3, '', 0.0, Uint8List(0), null]);

    final rows = db.select('SELECT id, name, score, blob, extra FROM items ORDER BY id');
    expect(rows.length, 3);
    expect(rows[0]['name'], 'one');
    expect(rows[0]['score'], 2.5);
    expect(rows[0]['blob'], Uint8List.fromList([1, 2, 3]));
    expect(rows[0]['extra'], isNull);
    expect(rows[0].values, [1, 'one', 2.5, Uint8List.fromList([1, 2, 3]), null]);

    expect(rows[1]['name'], 'tüm');
    expect(rows[1]['extra'], '');
    expect(rows[2]['name'], '');
    expect(rows[2]['blob'], Uint8List(0));
  });

  test('FTS5 virtual tables work on the host SQLite', () {
    final db = dovoSqlite.openInMemory();
    addTearDown(db.dispose);

    db.execute("CREATE VIRTUAL TABLE docs USING fts5(title, body)");
    db.execute("INSERT INTO docs(title, body) VALUES (?, ?)", ['Holiday clip', 'Sunset at the lake']);
    final hits = db.select("SELECT title FROM docs WHERE docs MATCH 'sunset'");
    expect(hits.single['title'], 'Holiday clip');
  });

  test('read-only mode rejects writes and invalid SQL throws SqliteException', () {
    final dir = Directory.systemTemp.createTempSync('dovo_sqlite_test_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/test.db';

    final rw = dovoSqlite.open(path);
    rw.execute('CREATE TABLE t(x INT)');
    rw.dispose();

    final ro = dovoSqlite.open(path, mode: OpenMode.readOnly);
    addTearDown(ro.dispose);
    expect(() => ro.execute('INSERT INTO t VALUES (1)'), throwsA(isA<SqliteException>()));
    expect(() => ro.select('INVALID SQL'), throwsA(isA<SqliteException>()));
  });
}
