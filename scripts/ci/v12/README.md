# 1.2.0 CI scripts (`scripts/ci/v12/`)

Scripts for the 1.2.0 jobs of `.github/workflows/dovo-ci.yml` (BUILD_PLAN v1.2 INT-101). Each job
runs only when its paths changed (the workflow's `changes` job), on every push to `main`
and on manual dispatch. Every script runs locally from any directory (`bash scripts/ci/v12/<name>.sh`)
and needs only Flutter 3.44.2; nothing is downloaded beyond pub dependency resolution.

| Script | Job | Owner | What it runs |
|---|---|---|---|
| `library.sh` | `v12-dart` | INT-101 | `dovo_library` and `dovo_search` (dart analyze `--fatal-infos`, dart test), then the core photo, colour and beauty tests of `dovo_editor_core` with its purity test |
| `documents.sh` | `v12-flutter` | INT-101 | `dovo_library_native`, `dovo_pdf`, `dovo_documents` (flutter analyze `--fatal-infos`, flutter test), `dovo_features` analyze, and the root `test/architecture` and `test/v12` |
| `face.sh` | `v12-flutter` | INT-101 | `dovo_face_tracking` (flutter analyze `--fatal-infos`, flutter test) |
| `home_preservation.sh` | `home-preservation` | HOM-15 | the 1.1 Home, player, playlist, queue, library and incoming-media tests plus HOM-06…HOM-08 with `DOVO_FILES_HOME` off and on (ARCH v1.2 V2-32); the job prints a skip notice until HOM-15 creates it |
| `documents_e2e.sh` | (QA, device) | HOM-32 | documents E2E on the iOS Simulator |
| `e2e_ios.sh`, `e2e_android.sh` | (QA, device) | QA-101, QA-102 | cross-plan E2E |

Path filters (the `changes` job):

- `v12-dart`: `packages/dovo_library/**`, `packages/dovo_search/**`, `packages/dovo_domain/**`, the core photo, colour, beauty, plan and ops trees, `scripts/ci/v12/library.sh`.
- `v12-flutter`: `packages/dovo_library_native/**`, `packages/dovo_pdf/**`, `packages/dovo_documents/**`, `packages/dovo_face_tracking/**`, `packages/dovo_features/**`, `packages/dovo_library/**`, `packages/dovo_search/**`, `packages/dovo_ui_kit/**`, `test/architecture/**`, `test/v12/**`, `scripts/ci/v12/{documents,face}.sh`.
- `home-preservation`: `packages/dovo_features/lib/src/library/**`, `packages/dovo_platform/**`, `packages/dovo_library*/**`, `test/v12/preservation/**`, `test/home_screen_test.dart`, `scripts/ci/v12/home_preservation.sh`.
