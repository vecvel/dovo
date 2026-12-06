// The widget-test harness of the photo tools (ENGINE_TODO §3D): a tool's screen on the fake image
// engine with a fake port (picker, Dovo library, file-out), so a lane's tests read like the user's
// steps: pump the tool on photos, change options, run, read the result sheet.
//
//   final h = QuickToolHarness();
//   h.engine.infos['/p/beach.heic'] = const ImageFileInfo(format: 'heif', width: 4032, height: 3024);
//   await h.pump(tester, convertPhotoTool, [h.photo('beach.heic')]);
//   await h.run(tester);
//   expect(h.engine.saved.single.$1.output?.format, ImageFileFormat.jpeg);
//
// The engine is the fake (dovo_render/testing.dart); saves write [QuickToolHarness.savedBytes]
// bytes so sizes and the result sheet are real. Nothing here waits on real asynchronous I/O.

import 'dart:math' as math;
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_library/core.dart';
import 'package:dovo_photo/tools.dart';
import 'package:dovo_render/image.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

/// A tool's screen on fakes.
final class QuickToolHarness {
  /// A harness whose device saves to [targets]; [engine] defaults to the fake with every feature.
  QuickToolHarness({FakeImageEngine? engine, this.libraryWorks = true, Set<SaveOutTarget> targets = const {SaveOutTarget.files, SaveOutTarget.photos}})
      : fake = engine ?? FakeImageEngine(),
        fileOut = FakeFileOut(targets);

  /// The fake engine underneath (infos, calls, saved chains, failures).
  final FakeImageEngine fake;

  /// The engine the screen uses: [fake], whose saves also write a file of [savedBytes] bytes.
  late final ImageEngine engine = _WritingEngine(this);

  /// Every chain the preview drew on screen, oldest first.
  final List<ImageChain> previewed = [];

  /// What a saved file weighs.
  int savedBytes = 1000;

  /// While set, every save waits for it (a run in progress, for Cancel).
  Completer<void>? holdSaves;

  /// Whether saving into Dovo succeeds.
  bool libraryWorks;

  /// Save to Photos, Save to Files and share.
  final FakeFileOut fileOut;

  /// What the picker answers next (empty: cancelled).
  List<QuickToolInput> nextPick = const [];

  /// The picker's calls: title and whether it allowed several.
  final List<(String, bool)> picks = [];

  /// Every item saved into Dovo, with the bytes its file had.
  final List<(QuickLibraryItem, int)> librarySaves = [];

  /// The library files opened from the result sheet.
  final List<List<FileEntry>> opened = [];

  /// The port the screen gets.
  QuickToolsPort get port => QuickToolsPort(
        pick: (context, {required title, required multiple, min = 1, accepts = QuickToolAccepts.photos}) async {
          picks.add((title, multiple));
          return nextPick;
        },
        saveToLibrary: (items) async => [
          for (final item in items) _saveToLibrary(item),
        ],
        fileOut: fileOut,
        openSaved: (context, entries) async => opened.add(entries),
      );

  FileEntry? _saveToLibrary(QuickLibraryItem item) {
    final file = File(item.path);
    librarySaves.add((item, file.existsSync() ? file.lengthSync() : -1));
    if (!libraryWorks) return null;
    return FileEntry(
      id: EntryId.parse('fe_saved${librarySaves.length}'),
      folderId: item.folder,
      displayName: item.name,
      kind: FileKind.photo,
      sizeBytes: savedBytes,
      addedAt: DateTime.utc(2026, 12, 5),
      modifiedAt: DateTime.utc(2026, 12, 5),
      sourceHint: SourceHint.files,
    );
  }

  /// A photo named [name] (at /photos/[name]), in Dovo folder [folder]; [bytes] is its size, which
  /// [fake] also reports when it opens it.
  QuickToolInput photo(String name, {String format = 'jpeg', int width = 4000, int height = 3000, int bytes = 4000, String? folder, bool animated = false}) {
    final path = '/photos/$name';
    fake.infos[path] = ImageFileInfo(
      format: format,
      width: width,
      height: height,
      bytes: bytes,
      frames: animated ? 12 : 1,
      animated: animated,
    );
    return QuickToolInput(
        path: path,
        name: name,
        entryId: EntryId.parse('fe_${name.hashCode.abs()}'),
        folderId: folder == null ? null : FolderId.parse('fd_$folder'),
        bytes: bytes);
  }

  /// Pumps [tool]'s screen on [inputs] (DOVO_PHOTO_TOOLS on) on [surface], pushed over a blank
  /// page as the hub, the viewer and the selection bar push it ([openQuickTool]); [noEngine]
  /// leaves the device without the image engine; [overrides] fill a tool's own providers.
  Future<void> pump(
    WidgetTester tester,
    QuickToolDefinition tool,
    List<QuickToolInput> inputs, {
    EditorSurface surface = SurfaceMatrix.phone,
    bool noEngine = false,
    List<Override> overrides = const [],
  }) async {
    PhotoFlags.debugToolsOverride = true;
    addTearDown(PhotoFlags.debugReset);
    applySurface(tester, surface);
    await tester.pumpWidget(ProviderScope(
      // A new scope each time, so a second pump in one test opens the tool afresh.
      key: UniqueKey(),
      overrides: [
        imageEngineProvider.overrideWithValue(noEngine ? null : engine),
        quickToolsPortProvider.overrideWithValue(port),
        ...overrides,
      ],
      child: surfaceApp(surface, _Launcher(open: (context) => openQuickTool(context, tool, inputs))),
    ));
    await settle(tester);
  }

  /// Whether a tool's screen is open.
  bool get screenOpen => find.byKey(QuickToolKeys.run).evaluate().isNotEmpty || find.text('Not available here').evaluate().isNotEmpty;

  /// Lets the engine calls, the preview's debounce and a sheet's or page's transition finish (never
  /// pumpAndSettle: the spinner spins while a preview decodes).
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// Scrolls the tool's page until [finder] is built and on screen (the page builds lazily). It
  /// moves the page itself: a drag on the preview would move a tool's photo instead.
  Future<void> reveal(WidgetTester tester, Finder finder) async {
    if (finder.evaluate().isEmpty) {
      final position = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
      while (finder.evaluate().isEmpty && position.pixels < position.maxScrollExtent) {
        position.jumpTo(math.min(position.pixels + 200, position.maxScrollExtent));
        await tester.pump();
      }
    }
    await tester.ensureVisible(finder);
    await tester.pump();
  }

  /// Taps [finder] after scrolling it into view.
  Future<void> tap(WidgetTester tester, Finder finder) async {
    await reveal(tester, finder);
    await tester.pump();
    await tester.tap(finder);
    await settle(tester);
  }

  /// Chooses where to save.
  Future<void> saveTo(WidgetTester tester, QuickSaveTarget target) => tap(tester, find.byKey(QuickToolKeys.target(target)));

  /// Taps the run button and lets the run, the save and the result sheet finish.
  Future<void> run(WidgetTester tester) async {
    await tester.tap(find.byKey(QuickToolKeys.run));
    await settle(tester);
  }
}

/// The page under a tool: it pushes the tool once, after its first frame.
class _Launcher extends StatefulWidget {
  const _Launcher({required this.open});

  final Future<void> Function(BuildContext context) open;

  @override
  State<_Launcher> createState() => _LauncherState();
}

class _LauncherState extends State<_Launcher> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.open(context);
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand(key: ValueKey('quick-tool-test-launcher'));
}

/// Save to Photos, Save to Files and share, recorded.
final class FakeFileOut implements FileOutPort {
  /// A port offering [targets] and share.
  FakeFileOut(Set<SaveOutTarget> targets)
      : capabilities = FileOutCapabilities(saveTargets: targets, canShare: true, canOpenIn: false, saveLabel: 'Save to Files');

  @override
  final FileOutCapabilities capabilities;

  /// Every save: the files' names and the target.
  final List<(List<String>, SaveOutTarget)> saves = [];

  /// Every share: the files' names.
  final List<List<String>> shares = [];

  /// The next save's failure (Photos access denied), thrown once.
  FileOutException? failNext;

  /// Whether the next save dialog is closed without saving.
  bool cancelNext = false;

  @override
  Future<SaveOutOutcome> saveOut(List<OutFile> files, SaveOutTarget target, {OutAnchor? anchor}) async {
    final failure = failNext;
    failNext = null;
    if (failure != null) throw failure;
    if (cancelNext) {
      cancelNext = false;
      return SaveOutOutcome.userCancelled;
    }
    saves.add(([for (final f in files) f.displayName], target));
    return SaveOutOutcome(cancelled: false, saved: files.length, failed: 0);
  }

  @override
  Future<ShareOutcome> share(List<OutFile> files, {String? subject, OutAnchor? anchor}) async {
    shares.add([for (final f in files) f.displayName]);
    return const ShareOutcome(completed: true);
  }

  @override
  Future<bool> openIn(OutFile file, {OutAnchor? anchor}) async => false;
}

/// The fake engine, whose saves write a file of the harness's size.
final class _WritingEngine implements ImageEngine {
  _WritingEngine(this.h);

  final QuickToolHarness h;

  FakeImageEngine get _f => h.fake;

  @override
  ImageFeatures get features => _f.features;

  @override
  Future<ImageSource> open(String path) => _f.open(path);

  /// The frames of the animation encoded last (0: a still), so reading it back finds them.
  int _encodedFrames = 0;

  @override
  Future<ImageSource> openBytes(Uint8List bytes) async {
    final source = await _f.openBytes(bytes);
    final frames = _encodedFrames;
    _encodedFrames = 0;
    if (frames < 2) return source;
    final i = source.info;
    return ImageSource(source.handle, ImageFileInfo(format: 'gif', width: i.width, height: i.height, bytes: i.bytes, frames: frames, animated: true));
  }

  @override
  void close(ImageSource source) => _f.close(source);

  @override
  Future<ImagePixels> preview(ImageChain chain, List<ImageSource> inputs, {int maxPixels = 1 << 20, ImageTask? task}) {
    h.previewed.add(chain);
    return _f.preview(chain, inputs, maxPixels: maxPixels, task: task);
  }

  @override
  Future<List<ImageFrame>> frames(ImageSource source, {int first = 0, int count = 1, int maxPixels = 0, ImageTask? task}) =>
      _f.frames(source, first: first, count: count, maxPixels: maxPixels, task: task);

  @override
  Future<void> save(ImageChain chain, List<ImageSource> inputs, String path, {ImageTask? task}) async {
    await h.holdSaves?.future;
    await _f.save(chain, inputs, path, task: task);
    // One file per frame, numbered as the engine numbers them.
    final count = chain.output?.frames != ImageFrames.each
        ? 1
        : chain.frames.isNotEmpty
            ? chain.frames.length
            : inputs.first.info.frames;
    if (count < 2 || !path.contains('{n}')) {
      File(path).writeAsBytesSync(Uint8List(h.savedBytes));
      return;
    }
    final digits = '$count'.length;
    for (var i = 1; i <= count; i++) {
      File(path.replaceFirst('{n}', '$i'.padLeft(digits, '0'))).writeAsBytesSync(Uint8List(h.savedBytes));
    }
  }

  @override
  Future<Uint8List> encode(ImageChain chain, List<ImageSource> inputs, {ImageTask? task}) async {
    final bytes = await _f.encode(chain, inputs, task: task);
    _encodedFrames = chain.output?.frames == ImageFrames.animation ? chain.frames.length : 0;
    return bytes;
  }

  @override
  Future<List<ImagePixels>> subjectThings(ImagePixels picture, {bool keepText = false, ImageTask? task}) =>
      _f.subjectThings(picture, keepText: keepText, task: task);

  @override
  void setCacheLimit(int bytes) => _f.setCacheLimit(bytes);
}
