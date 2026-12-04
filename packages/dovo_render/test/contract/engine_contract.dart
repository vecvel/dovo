// OWNER: API-01
//
// BUILD_PLAN API-01 names `test/contract/engine_contract.dart` as the reusable contract kit. The kit
// lives in `lib/src/fake/engine_contract.dart` so other packages can import it through
// `package:dovo_render/testing.dart`; this file re-exports it for tests in this package.

export 'package:dovo_render/testing.dart'
    show
        checkEngineContract,
        checkFontPickContract,
        contractKitGrid,
        contractKitItem,
        contractKitPatch,
        contractKitPlan,
        contractKitShortPatch,
        FontPickContractProbe,
        RenderPreviewContractProbe;
