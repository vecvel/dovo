// iOS + Android implementation of the editor engine contract. Only the app root
// constructs [MobileEditorEngine]; everything else talks to `EditorEngine` from
// dovo_editor_engine_api.

library;

export 'src/error_mapper.dart' show guardEngineCall, mapEngineError;
export 'src/mobile_editor_engine.dart';
