import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'bindings.dart';

/// How [dovoSqlite.open] opens a database file.
enum OpenMode {
  readOnly,
  readWrite,
  readWriteCreate,
}

/// Exception raised when SQLite returns an error status.
final class SqliteException implements Exception {
  const SqliteException(
    this.extendedResultCode,
    this.message, [
    this.explanation,
    this.causingStatement,
  ]);

  final int extendedResultCode;
  final String message;
  final String? explanation;
  final String? causingStatement;

  int get resultCode => extendedResultCode & 0xFF;

  @override
  String toString() {
    final buf = StringBuffer('SqliteException($resultCode): $message');
    if (explanation != null) buf.write(', $explanation');
    if (causingStatement != null) buf.write(' (while executing "$causingStatement")');
    return buf.toString();
  }
}

/// One row of a [ResultSet], accessible by column name or via [values].
final class Row extends UnmodifiableMapBase<String, Object?> {
  Row._(this._columnIndex, this._values);

  final Map<String, int> _columnIndex;
  final List<Object?> _values;

  /// Positional column values in SELECT order.
  List<Object?> get values => _values;

  @override
  Iterable<String> get keys => _columnIndex.keys;

  @override
  int get length => _columnIndex.length;

  @override
  bool containsKey(Object? key) => _columnIndex.containsKey(key);

  @override
  Object? operator [](Object? key) {
    final idx = _columnIndex[key];
    return idx == null ? null : _values[idx];
  }
}

/// Result rows returned by [Database.select] or [PreparedStatement.select].
final class ResultSet extends ListBase<Row> {
  ResultSet._(this.columnNames, List<List<Object?>> rawRows)
      : _columnIndex = UnmodifiableMapView({
          for (var i = 0; i < columnNames.length; i++) columnNames[i]: i,
        }),
        _rows = rawRows;

  final List<String> columnNames;
  final Map<String, int> _columnIndex;
  final List<List<Object?>> _rows;

  /// Unwrapped positional values per row.
  List<List<Object?>> get rows => List<List<Object?>>.unmodifiable(_rows);

  late final List<Row> _wrapped = List<Row>.generate(
    _rows.length,
    (i) => Row._(_columnIndex, List<Object?>.unmodifiable(_rows[i])),
    growable: false,
  );

  @override
  int get length => _rows.length;

  @override
  set length(int newLength) => throw UnsupportedError('ResultSet is unmodifiable');

  @override
  Row operator [](int index) => _wrapped[index];

  @override
  void operator []=(int index, Row value) => throw UnsupportedError('ResultSet is unmodifiable');
}

/// Top-level entry point providing [open] and [openInMemory].
final dovoSqlite = _DovoSqlite._();

final class _DovoSqlite {
  _DovoSqlite._();

  SqliteBindings? _cached;

  SqliteBindings get _bindings => _cached ??= SqliteBindings(SqliteBindings.openDefaultLibrary());

  Database open(String filename, {OpenMode mode = OpenMode.readWriteCreate}) {
    final flags = switch (mode) {
      OpenMode.readOnly => SqliteBindings.openReadOnly,
      OpenMode.readWrite => SqliteBindings.openReadWrite,
      OpenMode.readWriteCreate => SqliteBindings.openReadWrite | SqliteBindings.openCreate,
    };
    return Database._open(_bindings, filename, flags);
  }

  Database openInMemory() => open(':memory:');
}

/// Open SQLite database connection with automatic native cleanup.
final class Database implements Finalizable {
  Database._(this._bindings, this._handle) {
    _finalizer = NativeFinalizer(_bindings.closeV2Ptr);
    _finalizer.attach(this, _handle, detach: this);
  }

  factory Database._open(SqliteBindings bindings, String filename, int flags) {
    final dbOut = bindings.alloc<Pointer<Void>>(sizeOf<Pointer<Void>>());
    final pathPtr = _allocUtf8(bindings, filename);
    try {
      final rc = bindings.openV2(pathPtr, dbOut, flags, nullptr);
      final handle = dbOut.value;
      if (rc != SqliteBindings.ok || handle == nullptr) {
        final msg = handle != nullptr ? _readErrmsg(bindings, handle) : 'Could not open database ($rc)';
        final ext = handle != nullptr ? bindings.extendedErrcode(handle) : rc;
        if (handle != nullptr) bindings.closeV2(handle);
        throw SqliteException(ext, msg);
      }
      return Database._(bindings, handle);
    } finally {
      bindings.free(pathPtr);
      bindings.free(dbOut);
    }
  }

  static const int _scratchSize = 4096;

  final SqliteBindings _bindings;
  Pointer<Void> _handle;
  late final NativeFinalizer _finalizer;
  Pointer<Uint8>? _scratch;
  bool _closed = false;

  void _ensureOpen() {
    if (_closed || _handle == nullptr) throw StateError('Database is already closed');
  }

  Pointer<Uint8> _getScratch(int minBytes) {
    if (minBytes <= _scratchSize) {
      return _scratch ??= _bindings.alloc<Uint8>(_scratchSize);
    }
    return _bindings.alloc<Uint8>(minBytes);
  }

  void _releaseScratch(Pointer<Uint8> ptr) {
    if (ptr != _scratch) _bindings.free(ptr);
  }

  Never _throwError([String? statement]) {
    final ext = _bindings.extendedErrcode(_handle);
    final msg = _readErrmsg(_bindings, _handle);
    throw SqliteException(ext, msg, null, statement);
  }

  /// True when the database is not inside an active explicit transaction.
  bool get autocommit {
    _ensureOpen();
    return _bindings.getAutocommit(_handle) != 0;
  }

  /// Executes one or more SQL statements separated by semicolons.
  ///
  /// When [parameters] is non-empty, [sql] must contain a single statement.
  void execute(String sql, [List<Object?> parameters = const []]) {
    _ensureOpen();
    if (parameters.isNotEmpty) {
      final stmt = prepare(sql);
      try {
        stmt.execute(parameters);
      } finally {
        stmt.dispose();
      }
      return;
    }

    final encoded = utf8.encode(sql);
    final totalBytes = encoded.length;
    final sqlBuf = _bindings.alloc<Uint8>(totalBytes + 1);
    final stmtOut = _bindings.alloc<Pointer<Void>>(sizeOf<Pointer<Void>>());
    final tailOut = _bindings.alloc<Pointer<Uint8>>(sizeOf<Pointer<Uint8>>());
    try {
      sqlBuf.asTypedList(totalBytes).setAll(0, encoded);
      sqlBuf[totalBytes] = 0;

      var cur = sqlBuf;
      var remaining = totalBytes;
      while (remaining >= 0) {
        stmtOut.value = nullptr;
        tailOut.value = nullptr;
        final rc = _bindings.prepareV2(_handle, cur, remaining, stmtOut, tailOut);
        if (rc != SqliteBindings.ok) _throwError(sql);
        final stmt = stmtOut.value;
        final next = tailOut.value;
        if (stmt != nullptr) {
          try {
            var stepRc = _bindings.step(stmt);
            while (stepRc == SqliteBindings.row) {
              stepRc = _bindings.step(stmt);
            }
            if (stepRc != SqliteBindings.done) _throwError(sql);
          } finally {
            _bindings.finalize(stmt);
          }
        }
        if (next == nullptr) break;
        final consumed = next.address - cur.address;
        if (consumed <= 0 || consumed > remaining) break;
        remaining -= consumed;
        cur = next;
        if (remaining == 0) break;
      }
    } finally {
      _bindings.free(tailOut);
      _bindings.free(stmtOut);
      _bindings.free(sqlBuf);
    }
  }

  /// Prepares [sql] as a reusable [PreparedStatement].
  PreparedStatement prepare(String sql) {
    _ensureOpen();
    final encoded = utf8.encode(sql);
    final len = encoded.length;
    final buf = _getScratch(len + 1);
    final stmtOut = _bindings.alloc<Pointer<Void>>(sizeOf<Pointer<Void>>());
    final tailOut = _bindings.alloc<Pointer<Uint8>>(sizeOf<Pointer<Uint8>>());
    try {
      buf.asTypedList(len).setAll(0, encoded);
      buf[len] = 0;
      final rc = _bindings.prepareV2(_handle, buf, len, stmtOut, tailOut);
      if (rc != SqliteBindings.ok) _throwError(sql);
      final stmt = stmtOut.value;
      if (stmt == nullptr) {
        throw SqliteException(0, 'Statement had no SQL operations', null, sql);
      }
      return PreparedStatement._(this, _bindings, stmt, sql);
    } finally {
      _bindings.free(tailOut);
      _bindings.free(stmtOut);
      _releaseScratch(buf);
    }
  }

  /// Executes [sql] with optional [parameters] and collects every returned row.
  ResultSet select(String sql, [List<Object?> parameters = const []]) {
    final stmt = prepare(sql);
    try {
      return stmt.select(parameters);
    } finally {
      stmt.dispose();
    }
  }

  /// Closes the database and frees internal buffers. Safe to call repeatedly.
  void dispose() {
    if (_closed) return;
    _closed = true;
    _finalizer.detach(this);
    if (_scratch case final buf?) {
      _scratch = null;
      _bindings.free(buf);
    }
    if (_handle != nullptr) {
      _bindings.closeV2(_handle);
      _handle = nullptr;
    }
  }
}

/// Prepared SQLite statement tied to a [Database].
final class PreparedStatement implements Finalizable {
  PreparedStatement._(this._db, this._bindings, this._stmt, this._sql) {
    _finalizer = NativeFinalizer(_bindings.finalizePtr);
    _finalizer.attach(this, _stmt, detach: this);
  }

  final Database _db;
  final SqliteBindings _bindings;
  Pointer<Void> _stmt;
  final String _sql;
  late final NativeFinalizer _finalizer;
  bool _disposed = false;

  void _ensureActive() {
    _db._ensureOpen();
    if (_disposed || _stmt == nullptr) throw StateError('PreparedStatement is disposed');
  }

  void _bind(List<Object?> parameters) {
    final expected = _bindings.bindParameterCount(_stmt);
    if (parameters.length != expected) {
      throw ArgumentError('Expected $expected SQL parameter(s), got ${parameters.length}');
    }
    for (var i = 0; i < parameters.length; i++) {
      final idx = i + 1;
      final value = parameters[i];
      final int rc;
      switch (value) {
        case null:
          rc = _bindings.bindNull(_stmt, idx);
        case bool b:
          rc = _bindings.bindInt64(_stmt, idx, b ? 1 : 0);
        case int n:
          rc = _bindings.bindInt64(_stmt, idx, n);
        case num d:
          rc = _bindings.bindDouble(_stmt, idx, d.toDouble());
        case String s:
          final bytes = utf8.encode(s);
          final len = bytes.length;
          final buf = _db._getScratch(len + 1);
          try {
            if (len > 0) buf.asTypedList(len).setAll(0, bytes);
            buf[len] = 0;
            rc = _bindings.bindText(_stmt, idx, buf, len, SqliteBindings.transient);
          } finally {
            _db._releaseScratch(buf);
          }
        case Uint8List bytes:
          final len = bytes.length;
          final buf = _db._getScratch(len);
          try {
            if (len > 0) buf.asTypedList(len).setAll(0, bytes);
            rc = _bindings.bindBlob(_stmt, idx, buf, len, SqliteBindings.transient);
          } finally {
            _db._releaseScratch(buf);
          }
        case List<int> bytes:
          final len = bytes.length;
          final buf = _db._getScratch(len);
          try {
            if (len > 0) buf.asTypedList(len).setAll(0, bytes);
            rc = _bindings.bindBlob(_stmt, idx, buf, len, SqliteBindings.transient);
          } finally {
            _db._releaseScratch(buf);
          }
        default:
          throw ArgumentError('Unsupported SQL parameter type: ${value.runtimeType}');
      }
      if (rc != SqliteBindings.ok) _db._throwError(_sql);
    }
  }

  void _reset() {
    _bindings.reset(_stmt);
    _bindings.clearBindings(_stmt);
  }

  /// Runs the prepared statement with [parameters] without returning rows.
  void execute([List<Object?> parameters = const []]) {
    _ensureActive();
    _reset();
    try {
      _bind(parameters);
      var rc = _bindings.step(_stmt);
      while (rc == SqliteBindings.row) {
        rc = _bindings.step(_stmt);
      }
      if (rc != SqliteBindings.done) _db._throwError(_sql);
    } finally {
      _reset();
    }
  }

  /// Runs the prepared statement with [parameters] and returns a [ResultSet].
  ResultSet select([List<Object?> parameters = const []]) {
    _ensureActive();
    _reset();
    try {
      _bind(parameters);
      final colCount = _bindings.columnCount(_stmt);
      final columns = List<String>.generate(colCount, (c) => _readCString(_bindings.columnName(_stmt, c)), growable: false);
      final rows = <List<Object?>>[];
      while (true) {
        final rc = _bindings.step(_stmt);
        if (rc == SqliteBindings.row) {
          rows.add([for (var c = 0; c < colCount; c++) _readColumn(c)]);
        } else if (rc == SqliteBindings.done) {
          break;
        } else {
          _db._throwError(_sql);
        }
      }
      return ResultSet._(columns, rows);
    } finally {
      _reset();
    }
  }

  Object? _readColumn(int col) {
    return switch (_bindings.columnType(_stmt, col)) {
      SqliteBindings.typeInteger => _bindings.columnInt64(_stmt, col),
      SqliteBindings.typeFloat => _bindings.columnDouble(_stmt, col),
      SqliteBindings.typeText => () {
          final ptr = _bindings.columnText(_stmt, col);
          final len = _bindings.columnBytes(_stmt, col);
          if (ptr == nullptr || len <= 0) return '';
          return utf8.decode(ptr.asTypedList(len));
        }(),
      SqliteBindings.typeBlob => () {
          final ptr = _bindings.columnBlob(_stmt, col);
          final len = _bindings.columnBytes(_stmt, col);
          if (ptr == nullptr || len <= 0) return Uint8List(0);
          return Uint8List.fromList(ptr.asTypedList(len));
        }(),
      _ => null,
    };
  }

  /// Finalizes the native statement. Safe to call repeatedly.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _finalizer.detach(this);
    if (_stmt != nullptr) {
      _bindings.finalize(_stmt);
      _stmt = nullptr;
    }
  }
}

Pointer<Uint8> _allocUtf8(SqliteBindings bindings, String text) {
  final bytes = utf8.encode(text);
  final ptr = bindings.alloc<Uint8>(bytes.length + 1);
  ptr.asTypedList(bytes.length).setAll(0, bytes);
  ptr[bytes.length] = 0;
  return ptr;
}

String _readCString(Pointer<Uint8> ptr) {
  if (ptr == nullptr) return '';
  var len = 0;
  while (ptr[len] != 0) {
    len++;
  }
  return len == 0 ? '' : utf8.decode(ptr.asTypedList(len));
}

String _readErrmsg(SqliteBindings bindings, Pointer<Void> handle) => _readCString(bindings.errmsg(handle));
