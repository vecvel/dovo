// Host SQLite compatibility hook (dovo_data's SQLite bindings open each OS's SQLite automatically, including
// `winsqlite3.dll` on Windows and `/usr/lib/libsqlite3.dylib` on macOS/iOS).

/// Test hook kept for callers; dovo_data's SQLite bindings resolve host SQLite automatically.
void useHostSqlite() {}
