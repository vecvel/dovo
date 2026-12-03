import 'dart:ffi';
import 'dart:io';
import 'dart:math';

/// Native C symbols and constants from SQLite's stable C ABI.
final class SqliteBindings {
  SqliteBindings(this.library)
      : _malloc64 = library.lookupFunction<Pointer<Void> Function(Uint64), Pointer<Void> Function(int)>('sqlite3_malloc64'),
        _free = library.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('sqlite3_free'),
        openV2 = library.lookupFunction<
            Int32 Function(Pointer<Uint8>, Pointer<Pointer<Void>>, Int32, Pointer<Uint8>),
            int Function(Pointer<Uint8>, Pointer<Pointer<Void>>, int, Pointer<Uint8>)>('sqlite3_open_v2'),
        closeV2 = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_close_v2'),
        closeV2Ptr = library.lookup<NativeFunction<Void Function(Pointer<Void>)>>('sqlite3_close_v2'),
        extendedErrcode = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_extended_errcode'),
        getAutocommit = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_get_autocommit'),
        errmsg = library.lookupFunction<Pointer<Uint8> Function(Pointer<Void>), Pointer<Uint8> Function(Pointer<Void>)>('sqlite3_errmsg'),
        prepareV2 = library.lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Pointer<Pointer<Void>>, Pointer<Pointer<Uint8>>),
            int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Pointer<Void>>, Pointer<Pointer<Uint8>>)>('sqlite3_prepare_v2'),
        step = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_step'),
        reset = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_reset'),
        clearBindings = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_clear_bindings'),
        finalize = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_finalize'),
        finalizePtr = library.lookup<NativeFunction<Void Function(Pointer<Void>)>>('sqlite3_finalize'),
        bindParameterCount = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_bind_parameter_count'),
        bindNull = library.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>('sqlite3_bind_null'),
        bindInt64 = library.lookupFunction<Int32 Function(Pointer<Void>, Int32, Int64), int Function(Pointer<Void>, int, int)>('sqlite3_bind_int64'),
        bindDouble = library.lookupFunction<Int32 Function(Pointer<Void>, Int32, Double), int Function(Pointer<Void>, int, double)>('sqlite3_bind_double'),
        bindText = library.lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Pointer<Uint8>, Int32, Pointer<Void>),
            int Function(Pointer<Void>, int, Pointer<Uint8>, int, Pointer<Void>)>('sqlite3_bind_text'),
        bindBlob = library.lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Pointer<Uint8>, Int32, Pointer<Void>),
            int Function(Pointer<Void>, int, Pointer<Uint8>, int, Pointer<Void>)>('sqlite3_bind_blob'),
        columnCount = library.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sqlite3_column_count'),
        columnName = library.lookupFunction<Pointer<Uint8> Function(Pointer<Void>, Int32), Pointer<Uint8> Function(Pointer<Void>, int)>('sqlite3_column_name'),
        columnType = library.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>('sqlite3_column_type'),
        columnInt64 = library.lookupFunction<Int64 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>('sqlite3_column_int64'),
        columnDouble = library.lookupFunction<Double Function(Pointer<Void>, Int32), double Function(Pointer<Void>, int)>('sqlite3_column_double'),
        columnText = library.lookupFunction<Pointer<Uint8> Function(Pointer<Void>, Int32), Pointer<Uint8> Function(Pointer<Void>, int)>('sqlite3_column_text'),
        columnBlob = library.lookupFunction<Pointer<Uint8> Function(Pointer<Void>, Int32), Pointer<Uint8> Function(Pointer<Void>, int)>('sqlite3_column_blob'),
        columnBytes = library.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>('sqlite3_column_bytes');

  static const int ok = 0;
  static const int row = 100;
  static const int done = 101;

  static const int openReadOnly = 0x00000001;
  static const int openReadWrite = 0x00000002;
  static const int openCreate = 0x00000004;

  static const int typeInteger = 1;
  static const int typeFloat = 2;
  static const int typeText = 3;
  static const int typeBlob = 4;
  static const int typeNull = 5;

  /// SQLITE_TRANSIENT: instructs SQLite to copy text/blob buffers immediately.
  static final Pointer<Void> transient = Pointer<Void>.fromAddress(-1);

  final DynamicLibrary library;
  final Pointer<Void> Function(int) _malloc64;
  final void Function(Pointer<Void>) _free;

  final int Function(Pointer<Uint8>, Pointer<Pointer<Void>>, int, Pointer<Uint8>) openV2;
  final int Function(Pointer<Void>) closeV2;
  final Pointer<NativeFunction<Void Function(Pointer<Void>)>> closeV2Ptr;
  final int Function(Pointer<Void>) extendedErrcode;
  final int Function(Pointer<Void>) getAutocommit;
  final Pointer<Uint8> Function(Pointer<Void>) errmsg;

  final int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Pointer<Void>>, Pointer<Pointer<Uint8>>) prepareV2;
  final int Function(Pointer<Void>) step;
  final int Function(Pointer<Void>) reset;
  final int Function(Pointer<Void>) clearBindings;
  final int Function(Pointer<Void>) finalize;
  final Pointer<NativeFunction<Void Function(Pointer<Void>)>> finalizePtr;

  final int Function(Pointer<Void>) bindParameterCount;
  final int Function(Pointer<Void>, int) bindNull;
  final int Function(Pointer<Void>, int, int) bindInt64;
  final int Function(Pointer<Void>, int, double) bindDouble;
  final int Function(Pointer<Void>, int, Pointer<Uint8>, int, Pointer<Void>) bindText;
  final int Function(Pointer<Void>, int, Pointer<Uint8>, int, Pointer<Void>) bindBlob;

  final int Function(Pointer<Void>) columnCount;
  final Pointer<Uint8> Function(Pointer<Void>, int) columnName;
  final int Function(Pointer<Void>, int) columnType;
  final int Function(Pointer<Void>, int) columnInt64;
  final double Function(Pointer<Void>, int) columnDouble;
  final Pointer<Uint8> Function(Pointer<Void>, int) columnText;
  final Pointer<Uint8> Function(Pointer<Void>, int) columnBlob;
  final int Function(Pointer<Void>, int) columnBytes;

  Pointer<T> alloc<T extends NativeType>(int byteCount) {
    final ptr = _malloc64(byteCount == 0 ? 1 : byteCount);
    if (ptr == nullptr) throw StateError('Out of native SQLite memory ($byteCount bytes)');
    return ptr.cast<T>();
  }

  void free(Pointer<NativeType> ptr) {
    if (ptr != nullptr) _free(ptr.cast<Void>());
  }

  /// Resolves the SQLite shared library for the current operating system.
  static DynamicLibrary openDefaultLibrary() {
    if (Platform.isIOS || Platform.isMacOS) {
      return _openFirst(['/usr/lib/libsqlite3.dylib']) ?? DynamicLibrary.process();
    }
    if (Platform.isAndroid) {
      final loaded = _openFirst(['libdovo_sqlite.so']);
      if (loaded != null) return loaded;
      // Fallback for older Android dynamic linkers requiring the full app lib directory.
      final cmdline = File('/proc/self/cmdline').readAsBytesSync();
      final end = max(cmdline.indexOf(0), 0);
      final appId = String.fromCharCodes(cmdline.sublist(0, end));
      return DynamicLibrary.open('/data/data/$appId/lib/libdovo_sqlite.so');
    }
    if (Platform.isWindows) {
      return _openFirst(['sqlite3.dll', 'winsqlite3.dll']) ?? DynamicLibrary.open('winsqlite3.dll');
    }
    if (Platform.isLinux) {
      return _openFirst(['libsqlite3.so.0', 'libsqlite3.so']) ?? DynamicLibrary.open('libsqlite3.so.0');
    }
    throw UnsupportedError('Unsupported SQLite platform: ${Platform.operatingSystem}');
  }

  static DynamicLibrary? _openFirst(List<String> names) {
    for (final name in names) {
      try {
        return DynamicLibrary.open(name);
      } on ArgumentError {
        // Try next candidate.
      }
    }
    return null;
  }
}
