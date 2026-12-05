// The Edit hub's wiring (the hub lives in dovo_features: package:dovo_features/edit_hub.dart). The
// hub reaches what dovo_features may not depend on through two overrides:
//
// * [editHubPdfSupportProvider]: the PDF tools this platform reports and the engine runs (Merge
//   PDFs, Organise pages, Annotate, Sign and Compress; HOM-28…HOM-31) and the Sign tool's saved
//   signatures. The hub adds a tool only where its file-menu handler is wired too.
// * [editHubActionsProvider]: the merge and organise screens, Photos to PDF, the document viewer (Annotate,
//   Sign, a Recent PDF), the file menu's item of an entry (Compress) and the pickers' device
//   sources (device_pick_wiring.dart).
//
// Nothing here logs a name or a path (ARCH v1.2 rule 30).

import 'package:dovo_documents/viewers.dart' show openPdfMerge, openPdfOrganiser;
import 'package:dovo_features/edit_hub.dart';
import 'package:dovo_documents/pdf.dart' show PdfTool, canOrganise;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';

import 'device_pick_wiring.dart' show devicePickSources;
import 'documents_wiring.dart' show ProviderRead, openDocumentViewer, pdfCapabilitiesProvider, viewerFileOfEntry;
import 'files_home_wiring.dart' show mediaItemOfEntry;
import 'pdf_tools_wiring.dart' show makePdfOfPhotos, pdfToolsEnvironmentProvider, pdfToolsSupportedProvider, signatureStoreProvider;

/// The Edit hub's overrides of the app root.
List<Override> editHubOverrides() => [
      editHubPdfSupportProvider.overrideWith((ref) {
        final caps = ref.watch(pdfCapabilitiesProvider).value?.tools ?? const <PdfTool>{};
        final supported = ref.watch(pdfToolsSupportedProvider).value ?? const <PdfTool>{};
        final environment = ref.watch(pdfToolsEnvironmentProvider);
        final tools = caps.intersection(supported);
        return EditHubPdfSupport(
          tools: {
            if (tools.contains(PdfTool.merge)) EditHubDocumentTool.merge,
            if (canOrganise(tools)) EditHubDocumentTool.organise,
            if (caps.contains(PdfTool.annotate) && environment?.annotate != null) EditHubDocumentTool.annotate,
            if (caps.contains(PdfTool.sign)) EditHubDocumentTool.sign,
            if (caps.contains(PdfTool.compress)) EditHubDocumentTool.compress,
          },
          signatures: supported.contains(PdfTool.sign) ? ref.watch(signatureStoreProvider) : null,
        );
      }),
      editHubActionsProvider.overrideWith((ref) {
        final environment = ref.watch(pdfToolsEnvironmentProvider);
        return EditHubActions(
          devicePicks: (context, kind) => devicePickSources(_readOf(context), kind),
          mergePdfs: environment == null ? null : (context, items) => openPdfMerge(context, environment, items),
          photosToPdf: environment == null ? null : (context, photos) => makePdfOfPhotos(context, environment, photos),
          organisePdf: environment == null
              ? null
              : (context, entry, path) => openPdfOrganiser(context, environment, viewerFileOfEntry(entry, path)),
          openDocument: (context, entry, path, {startWith}) => openDocumentViewer(
            context,
            _readOf(context),
            viewerFileOfEntry(entry, path),
            fileMenuItem: mediaItemOfEntry(entry, path),
            startWith: startWith,
          ),
          mediaOf: mediaItemOfEntry,
        );
      }),
    ];

ProviderRead _readOf(BuildContext context) => ProviderScope.containerOf(context, listen: false).read;
