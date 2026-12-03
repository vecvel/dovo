// Public barrel: project document codec, fragment cache, schema versions and migrations
//. Pure Dart.

library;

export 'src/codec/fragment_cache.dart';
export 'src/codec/migrations/migrations.dart';
export 'src/codec/project_json.dart';
export 'src/codec/schema_version.dart';

// 1.2.0 (AIS-01, AI_STUDIO_PLAN §3.2).
export 'src/codec/migrations/s1_to_s2.dart';
