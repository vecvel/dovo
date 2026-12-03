// Public barrel of dovo_library's search folder (lib/src/search; ARCH v1.2 §5.10, §7.6): the index
// store, the query engine and the AI search levels. Pure Dart.
// Each directory has one public entry file owned by its ticket, which re-exports that ticket's
// public files. Fakes are in `search_testing.dart`.

library;

export 'src/search/ai/deep_index/deep_index.dart';
export 'src/search/ai/filters_contract.dart';
export 'src/search/index/index.dart';
export 'src/search/query/query.dart';
