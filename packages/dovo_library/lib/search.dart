// OWNER: INT-101
//
// Public barrel of dovo_library's search folder (lib/src/search; ARCH v1.2 §5.10, §7.6): the index
// store (AIS-50), the query engine (AIS-51) and the AI search levels (AIS-52, AIS-53). Pure Dart.
// Each directory has one public entry file owned by its ticket, which re-exports that ticket's
// public files. Fakes are in `search_testing.dart`.

library;

export 'src/search/ai/deep_index/deep_index.dart';
export 'src/search/ai/filters_contract.dart';
export 'src/search/index/index.dart';
export 'src/search/query/query.dart';
