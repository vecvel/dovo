// OWNER: AIS-01
//
// Public barrel of dovo_ai's AI Studio (AI_STUDIO_PLAN §3.1, §3.6): the AI Studio service contract
// and its off state, action contracts and translation. Fakes are in `testing.dart`. Every file
// under lib/src/ is exported here (skeleton test).

library;

export 'src/studio/actions/common/contract_registry.dart';
export 'src/studio/actions/common/emotion_tables.dart';
export 'src/studio/actions/common/prompt_kit.dart';
export 'src/studio/contracts/ai_studio_service.dart';
export 'src/studio/translation/aligner.dart';
export 'src/studio/translation/languages.dart';
export 'src/studio/translation/sentence_groups.dart';
