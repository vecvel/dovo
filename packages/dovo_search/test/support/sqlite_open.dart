// OWNER: D-7 (S2, ARCH v1.2 V-S21)
//
// Host SQLite compatibility hook (`dovo_sqlite` opens each OS's SQLite automatically).

/// Test hook kept for callers; `dovo_sqlite` resolves host SQLite automatically.
void useHostSqlite() {}
