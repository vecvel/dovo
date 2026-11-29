import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/src/library/import/import_providers.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'library_test_utils.dart';

Uint8List _makeStoredZip(List<({String name, List<int> data})> files) {
  final localChunks = <int>[];
  final cdRecords = <List<int>>[];

  for (final file in files) {
    final nameBytes = utf8.encode(file.name);
    final rawPayload = Uint8List.fromList(file.data);
    final localOffset = localChunks.length;

    final lfh = ByteData(30)
      ..setUint32(0, 0x04034b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 0x0800, Endian.little)
      ..setUint32(18, rawPayload.length, Endian.little)
      ..setUint32(22, rawPayload.length, Endian.little)
      ..setUint16(26, nameBytes.length, Endian.little);

    localChunks
      ..addAll(lfh.buffer.asUint8List())
      ..addAll(nameBytes)
      ..addAll(rawPayload);

    final cd = ByteData(46)
      ..setUint32(0, 0x02014b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 20, Endian.little)
      ..setUint16(8, 0x0800, Endian.little)
      ..setUint32(20, rawPayload.length, Endian.little)
      ..setUint32(24, rawPayload.length, Endian.little)
      ..setUint16(28, nameBytes.length, Endian.little)
      ..setUint32(42, localOffset, Endian.little);

    cdRecords.add([...cd.buffer.asUint8List(), ...nameBytes]);
  }

  final cdOffset = localChunks.length;
  final cdBytes = [for (final r in cdRecords) ...r];
  final eocd = ByteData(22)
    ..setUint32(0, 0x06054b50, Endian.little)
    ..setUint16(8, cdRecords.length, Endian.little)
    ..setUint16(10, cdRecords.length, Endian.little)
    ..setUint32(12, cdBytes.length, Endian.little)
    ..setUint32(16, cdOffset, Endian.little);

  return Uint8List.fromList([...localChunks, ...cdBytes, ...eocd.buffer.asUint8List()]);
}

final class _FakeSheetMergePort implements VideoMergePort {
  bool cancelCalled = false;
  Completer<void>? gate;

  @override
  Future<VideoMergeResult> mergeToMp4(
    List<String> inputPathOrUris,
    String outputPath, {
    void Function(double progress)? onProgress,
  }) async {
    if (gate != null) {
      await gate!.future;
      if (cancelCalled) {
        return const VideoMergeResult.failed(cancelled: true);
      }
    }
    await File(outputPath).writeAsBytes(utf8.encode('merged-mp4'));
    return VideoMergeResult.done(outputPath);
  }

  @override
  Future<void> cancelMerge() async {
    cancelCalled = true;
    if (gate != null && !gate!.isCompleted) {
      gate!.complete();
    }
  }
}

void main() {
  testWidgets(
      'ArchiveInspectorSheet Play merged opens player with single .dovomerge stream on iOS, and Merge Cancel aborts cleanly',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    useSurface(tester, librarySurfaces[2]);
    late Directory tmp;
    late LibraryStore store;
    late ImportService imports;
    late LibraryTestEnv env;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('dovo_sheet_test_');
      store = await LibraryStore.open(root: joinPath([tmp.path, 'lib']), background: false);
      imports = ImportService(store: store);
      env = await LibraryTestEnv.create();
    });
    addTearDown(() => tester.runAsync(() async {
          imports.dispose();
          await store.close();
          await env.dispose();
          await ZipStreamProxy.instance.dispose();
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        }));

    final archiveFile = File(joinPath([tmp.path, 'season.zip']));
    archiveFile.writeAsBytesSync(
      _makeStoredZip([
        (name: 'S01E01.mkv', data: List<int>.filled(512, 1)),
        (name: 'S01E02.mkv', data: List<int>.filled(512, 2)),
      ]),
    );

    final mergePort = _FakeSheetMergePort();
    var playerOpens = 0;
    late BuildContext hostContext;
    late WidgetRef hostRef;

    await tester.pumpWidget(libraryTestApp(
      env,
      Consumer(
        builder: (context, ref, _) {
          hostContext = context;
          hostRef = ref;
          return const SizedBox.shrink();
        },
      ),
      platform: TargetPlatform.iOS,
      overrides: [
        videoMergePortProvider.overrideWithValue(mergePort),
        dovoOpenPlayerProvider.overrideWithValue(() => playerOpens++),
        importServiceProvider.overrideWithValue(imports),
        libraryStoreProvider.overrideWithValue(store),
      ],
    ));

    final source1 = LocalFileZipByteSource(archiveFile);
    late ZipInspection info1;
    await tester.runAsync(() async {
      info1 = await ZipInspector.inspect(source1, archiveName: 'season.zip');
    });

    // 1) "Play merged without extracting" opens player immediately and queues 1 single .dovomerge stream.
    unawaited(openArchiveInspector(
      hostContext,
      localFile: archiveFile,
      archiveName: 'season.zip',
      initialSource: source1,
      initialInspection: info1,
    ));
    await pumpFrames(tester, count: 4);
    expect(find.text('Play merged without extracting'), findsOneWidget);

    await tester.runAsync(() async {
      // Pre-warm proxy loopback server on the real IO loop before widget tap.
      await ZipStreamProxy.instance.dispose();
    });
    await tester.tap(find.text('Play merged without extracting'));
    for (var i = 0; i < 20 && playerOpens == 0; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await pumpFrames(tester, count: 1);
    }

    expect(playerOpens, 1);
    final queued = hostRef.read(queueControllerProvider).items;
    expect(queued, hasLength(1));
    expect(queued.single.isRemote, isTrue);
    expect(queued.single.recordHistory, isFalse);
    expect(queued.single.pathOrUri, endsWith('.dovomerge'));
    await tester.runAsync(() => ZipStreamProxy.instance.dispose());

    // 2) "Merge into 1 MP4 video" -> Cancel calls cancelMerge and returns cleanly to sheet options.
    final source2 = LocalFileZipByteSource(archiveFile);
    late ZipInspection info2;
    await tester.runAsync(() async {
      info2 = await ZipInspector.inspect(source2, archiveName: 'season.zip');
    });
    mergePort.gate = Completer<void>();
    unawaited(openArchiveInspector(
      hostContext,
      localFile: archiveFile,
      archiveName: 'season.zip',
      initialSource: source2,
      initialInspection: info2,
    ));
    await pumpFrames(tester, count: 4);
    expect(find.text('Merge into 1 MP4 video'), findsOneWidget);

    await tester.tap(find.text('Merge into 1 MP4 video'));
    for (var i = 0; i < 20 && find.text('Cancel').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await pumpFrames(tester, count: 1);
    }
    expect(find.text('Cancel'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    for (var i = 0; i < 20 && find.text('Merge into 1 MP4 video').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await pumpFrames(tester, count: 1);
    }

    expect(mergePort.cancelCalled, isTrue);
    expect(find.text('Merge into 1 MP4 video'), findsOneWidget);
    expect(store.reader.allEntries(), isEmpty);
    await tester.tap(find.byIcon(DovoIcons.close));
    await pumpFrames(tester, count: 4);
  }, timeout: const Timeout(Duration(seconds: 20)));
}
