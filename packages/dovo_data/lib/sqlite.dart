/// In-house pure-Dart SQLite bindings over each platform's SQLite C ABI.
library;

export 'src/sqlite/sqlite.dart'
    show
        Database,
        OpenMode,
        PreparedStatement,
        ResultSet,
        Row,
        SqliteException,
        dovoSqlite;
