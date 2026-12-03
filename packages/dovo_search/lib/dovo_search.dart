// Public barrel of dovo_search: the index store, the query
// engine and the AI search levels. Pure Dart. Each directory has one
// public entry file owned by its ticket, which re-exports that ticket's public files, so this barrel
// never changes after INT-101. Fakes are in `testing.dart`.

library;

export 'src/ai/deep_index/deep_index.dart';
export 'src/ai/filters_contract.dart';
export 'src/index/index.dart';
export 'src/query/query.dart';
