import 'dart:async';
import 'dart:io';

import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/links.dart';
import 'package:dovo_features/src/library/home/home_chrome.dart' show HomeDownloadingButton;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _ControllableTask implements LinkFetchTask {
  final Completer<File> completer = Completer<File>();
  bool cancelled = false;

  @override
  Future<File> get done => completer.future;

  @override
  void cancel() {
    cancelled = true;
    if (!completer.isCompleted) {
      completer.completeError(const LinkFetchCancelled());
    }
  }
}

final class _ControllableFetcher implements LinkFetcher {
  late _ControllableTask task;
  late File destination;
  LinkFetchProgress? onProgress;

  @override
  LinkFetchTask start(Uri uri, File destination, {LinkFetchProgress? onProgress}) {
    this.destination = destination;
    this.onProgress = onProgress;
    task = _ControllableTask();
    onProgress?.call(1024, 4096);
    return task;
  }
}

final class _StaticProbe implements LinkProbe {
  @override
  Future<LinkProbeResult> probe(Uri uri) async => LinkProbeResult(
        statusCode: 200,
        finalUri: uri,
        contentType: 'application/pdf',
        totalBytes: 4096,
      );
}

void main() {
  testWidgets('Open link shows In background button, moves task to header icon, and completes cleanly',
      (tester) async {
    final cacheDir = Directory.systemTemp.createTempSync('dovo_bg_dl_');
    addTearDown(() {
      if (cacheDir.existsSync()) cacheDir.deleteSync(recursive: true);
    });

    final fetcher = _ControllableFetcher();
    final opened = <LinkFile>[];

    final container = ProviderContainer(overrides: [
      linkProbeProvider.overrideWithValue(_StaticProbe()),
      linkFetcherProvider.overrideWithValue(fetcher),
      linkCacheDirectoryProvider.overrideWithValue(cacheDir.path),
      linkDocumentOpenerProvider.overrideWithValue((context, read, file, {saveAction}) async {
        opened.add(file);
      }),
    ]);
    addTearDown(container.dispose);

    late BuildContext hostContext;
    late WidgetRef hostRef;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                hostContext = context;
                hostRef = ref;
                final showDownloading = ref.watch(hasHeaderDownloadsProvider);
                return Row(
                  children: [
                    if (showDownloading)
                      HomeDownloadingButton(
                        onPressed: () => unawaited(openDownloadsFromHeader(context, ref)),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('home-downloading')), findsNothing);

    final openFuture = openAnyLink(
      hostContext,
      hostRef.read,
      const MediaRef(
        id: 'https://example.com/manual.pdf',
        title: 'manual.pdf',
        pathOrUri: 'https://example.com/manual.pdf',
        isRemote: true,
      ),
      play: (_) {},
    );

    // Advance past linkProgressDelay so the dialog renders.
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();

    expect(find.text('In background'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    await tester.tap(find.text('In background'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Dialog dismissed, task still active, header icon appears.
    expect(find.byKey(const ValueKey('link-progress')), findsNothing);
    expect(find.byKey(const ValueKey('home-downloading')), findsOneWidget);
    expect(fetcher.task.cancelled, isFalse);

    // Progress updates work in background.
    fetcher.onProgress?.call(3072, 4096);
    await tester.pump();
    final active = container.read(backgroundDownloadsProvider);
    expect(active.single.receivedBytes, 3072);
    expect(active.single.isActive, isTrue);

    // Finish download in background.
    fetcher.destination.writeAsBytesSync([0x25, 0x50, 0x44, 0x46]);
    fetcher.task.completer.complete(fetcher.destination);
    await openFuture;
    await tester.pump();

    final done = container.read(backgroundDownloadsProvider);
    expect(done.single.status, BackgroundDownloadStatus.completed);
    expect(done.single.canOpen, isTrue);

    // Tap header icon -> opens Downloads sheet with Open button -> opens viewer.
    await tester.tap(find.byKey(const ValueKey('home-downloading')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Ready to open'), findsOneWidget);
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(opened.length, 1);
    expect(opened.single.name, 'manual.pdf');
    expect(container.read(backgroundDownloadsProvider), isEmpty);
  });

  testWidgets('openRequests / external open reopens active progress dialog or opens completed viewer',
      (tester) async {
    final cacheDir = Directory.systemTemp.createTempSync('dovo_bg_ext_');
    addTearDown(() {
      if (cacheDir.existsSync()) cacheDir.deleteSync(recursive: true);
    });

    final fetcher = _ControllableFetcher();
    final opened = <LinkFile>[];
    final openController = StreamController<String>.broadcast();
    addTearDown(openController.close);

    final platform = _FakeExternalPlatformPort(openController.stream);
    final container = ProviderContainer(overrides: [
      linkProbeProvider.overrideWithValue(_StaticProbe()),
      linkFetcherProvider.overrideWithValue(fetcher),
      linkCacheDirectoryProvider.overrideWithValue(cacheDir.path),
      backgroundDownloadPlatformProvider.overrideWithValue(platform),
      linkDocumentOpenerProvider.overrideWithValue((context, read, file, {saveAction}) async {
        opened.add(file);
      }),
    ]);
    addTearDown(container.dispose);

    late BuildContext hostContext;
    late WidgetRef hostRef;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                hostContext = context;
                hostRef = ref;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );

    container.read(backgroundDownloadsProvider.notifier).onExternalOpen = (id) {
      unawaited(container.read(backgroundDownloadsProvider.notifier).openExternalSurface(
            hostContext,
            downloadId: id,
          ));
    };

    final openFuture = openAnyLink(
      hostContext,
      hostRef.read,
      const MediaRef(
        id: 'https://example.com/guide.pdf',
        title: 'guide.pdf',
        pathOrUri: 'https://example.com/guide.pdf',
        isRemote: true,
      ),
      play: (_) {},
    );

    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    await tester.tap(find.text('In background'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('link-progress')), findsNothing);

    final activeId = container.read(backgroundDownloadsProvider).single.id;
    // Tapping Live Activity / Dynamic Island while downloading reopens the progress dialog.
    openController.add(activeId);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('link-progress')), findsOneWidget);

    await tester.tap(find.text('In background'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('link-progress')), findsNothing);

    // Finish download, then tap completion notification -> opens viewer directly.
    fetcher.destination.writeAsBytesSync([0x25, 0x50, 0x44, 0x46]);
    fetcher.task.completer.complete(fetcher.destination);
    await openFuture;
    await tester.pump();

    openController.add(activeId);
    await tester.pump(const Duration(milliseconds: 300));
    expect(opened, hasLength(1));
    expect(opened.single.name, 'guide.pdf');
  });
}

final class _FakeExternalPlatformPort implements BackgroundDownloadPlatformPort {
  _FakeExternalPlatformPort(this.openRequests);

  @override
  final Stream<String> openRequests;

  @override
  Stream<String> get cancelRequests => const Stream.empty();

  @override
  Future<void> beginActivity({required String id, required String title, int? totalBytes}) async {}

  @override
  Future<void> updateActivity({required String id, required String title, required int receivedBytes, int? totalBytes}) async {}

  @override
  Future<void> endActivity({required String id, required String title, String? destinationPath, bool completed = false, bool failed = false, bool cancelled = false}) async {}
}
