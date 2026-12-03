# dovo_documents

Dovo's documents, in one Flutter plugin (iOS, macOS and Android).

| Library | Folder | What |
|---|---|---|
| `viewers.dart` | `lib/src/viewers` | viewer router, text and CSV viewer, file card, Quick Look, saved signatures, and the PDF viewer and tools UI (organise, merge, split, annotate, sign, compress) |
| `pdf.dart` | `lib/src/pdf`, `darwin/`, `android/`, `pigeons/` | the PDF plugin: PDFKit (iOS, macOS) and PdfRenderer (Android) viewers, text extraction and page tools that write new files |

The folder rules are checked by `test/architecture/dependency_rules_test.dart` at the repo root.

- Pigeon: `dart run pigeon --input pigeons/pdf_api.dart` (Mac only) → `lib/src/pdf/pigeon/`,
  `darwin/Classes/Glue/PdfApi.g.swift`, `android/.../documents/pigeon/PdfApi.g.kt`.
- Native tests: `darwin/Tests/Viewer/run_xctests.sh`, `darwin/Tests/Compress/run_compress_xctests.sh`;
  Android through the app's Gradle project (`:dovo_documents:testDebugUnitTest`).
