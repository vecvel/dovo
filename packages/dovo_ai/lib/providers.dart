// OWNER: AIS-01
// EXTENDED: AIS-08 (exports contracts/api_key.dart and transport/transport_clock.dart)
//
// Public barrel of dovo_ai's providers (AI_STUDIO_PLAN §3.1, §3.5): provider contracts, consent
// tickets, transport, JSON helpers, token estimates and the provider adapters. Fakes are in
// `testing.dart`. Every file under lib/src/ except lib/src/fake/ is exported here (skeleton test).

library;

export 'src/providers/consent/ai_send_consent.dart';
export 'src/providers/consent/provider_probe_consent.dart';
export 'src/providers/consent/send_ticket.dart';
export 'src/providers/contracts/ai_failure.dart';
export 'src/providers/contracts/api_key.dart';
export 'src/providers/contracts/capabilities.dart';
export 'src/providers/contracts/llm_provider.dart';
export 'src/providers/contracts/llm_request.dart';
export 'src/providers/contracts/llm_response.dart';
export 'src/providers/contracts/model_info.dart';
export 'src/providers/contracts/provider_id.dart';
export 'src/providers/json/json_extract.dart';
export 'src/providers/json/json_schema_lite.dart';
export 'src/providers/providers/anthropic_provider.dart';
export 'src/providers/providers/gemini_provider.dart';
export 'src/providers/providers/openai_compatible.dart';
export 'src/providers/providers/openai_provider.dart';
export 'src/providers/providers/openrouter_provider.dart';
export 'src/providers/providers/xai_provider.dart';
export 'src/providers/tokens/token_estimator.dart';
export 'src/providers/transport/cancel_token.dart';
export 'src/providers/transport/host_allow_list.dart';
export 'src/providers/transport/http_transport.dart';
export 'src/providers/transport/rate_limiter.dart';
export 'src/providers/transport/retry_policy.dart';
export 'src/providers/transport/transport_clock.dart';
