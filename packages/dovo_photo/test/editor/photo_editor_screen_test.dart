// OWNER: VED-01
//
// The Still Photo Mode screen (ARCH v1.2 §6.1, VED plan §6.1): top bar (Back, name and size,
// Compare, To video, Export; empty slots hide their control), the bottom tray in the VED order
// with tools hidden (not disabled) by DOVO_BEAUTY, the device capabilities and empty panel
// slots, tool panels (open, close, Esc), batch navigation, the canvas fallback, and the surface
// matrix (no overflow at 280–1280 px and text scale 0.85–1.35, owner UI rules, hairline borders,
// 44 px targets, semantics labels) for every state.

import 'package:dovo_photo/editor.dart';
import 'package:dovo_test_support/dovo_test_support.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _photo = PhotoEditorItem(pathOrUri: 'content://media/photo/1', displayName: 'IMG_4210.HEIC', width: 4032, height: 3024);
const _photo2 = PhotoEditorItem(pathOrUri: 'content://media/photo/2', displayName: 'Beach at dusk with a very long name.jpg');
const _photo3 = PhotoEditorItem(pathOrUri: 'content://media/photo/3', displayName: 'IMG_0003.PNG', width: 800, height: 600);

Widget _panel(BuildContext context, PhotoEditorSession session) => SingleChildScrollView(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: [for (var i = 0; i < 12; i++) Text('Row $i', style: const TextStyle(fontFamily: 'Figtree'))]),
      ),
    );

final Map<PhotoToolId, PhotoToolPanelBuilder> _allPanels = {for (final t in PhotoToolId.values) t: _panel};

Widget _canvas(BuildContext context, PhotoEditorSession session, ValueChanged<Size> onPixelSize) {
  if (session.photo == _photo2) onPixelSize(const Size(1920, 1080));
  return const ColoredBox(key: ValueKey('test.canvas'), color: Color(0xFF202020));
}

Widget _compare(BuildContext context, PhotoEditorSession session) => const SizedBox.expand(key: ValueKey('test.compare'));

class _Calls {
  final List<String> calls = [];
  Future<void> toVideo(BuildContext context, PhotoEditorSession session) async => calls.add('toVideo:${session.index}');
  Future<void> export(BuildContext context, PhotoEditorSession session) async => calls.add('export:${session.index}');
}

Future<void> _pump(
  WidgetTester tester, {
  PhotoEditorSession? session,
  Map<PhotoToolId, PhotoToolPanelBuilder>? panels,
  PhotoScreenSlots? slots,
  bool? engineSupported,
  bool beauty = true,
  EditorSurface surface = SurfaceMatrix.phone,
}) async {
  PhotoFlags.debugBeautyOverride = beauty;
  addTearDown(PhotoFlags.debugReset);
  applySurface(tester, surface);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      photoToolPanelsProvider.overrideWithValue(panels ?? _allPanels),
      photoScreenSlotsProvider.overrideWithValue(slots ?? const PhotoScreenSlots(canvas: _canvas)),
      photoEngineSupportedProvider.overrideWithValue(engineSupported),
    ],
    child: surfaceApp(surface, PhotoEditorScreen(session: session ?? PhotoEditorSession(photos: const [_photo]))),
  ));
  await tester.pump();
  await tester.pump();
}

List<PhotoToolId> _trayTools(WidgetTester tester) => [
      for (final t in PhotoToolId.values)
        if (find.byKey(PhotoToolTray.tileKey(t)).evaluate().isNotEmpty) t,
    ];

PhotoEditorScreenState _state(WidgetTester tester) => tester.state<PhotoEditorScreenState>(find.byType(PhotoEditorScreen));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

/// Every tappable control of the screen is at least 44 × 44 and labelled.
void _expectTargetsAndLabels(WidgetTester tester) {
  final keys = [
    'photo.back',
    'photo.compare',
    'photo.toVideo',
    'photo.export',
    'photo.batch.previous',
    'photo.batch.next',
    for (final t in PhotoToolId.values) 'photo.tool.${t.name}',
  ];
  for (final k in keys) {
    final finder = find.byKey(ValueKey(k));
    if (finder.evaluate().isEmpty) continue;
    final size = tester.getSize(finder);
    expect(size.height, greaterThanOrEqualTo(44), reason: '$k is ${size.height} tall');
    expect(size.width, greaterThanOrEqualTo(44), reason: '$k is ${size.width} wide');
    final data = tester.getSemantics(finder).getSemanticsData();
    expect(data.label.trim().isNotEmpty || data.tooltip.trim().isNotEmpty, isTrue, reason: '$k has no semantics label');
  }
}

void main() {
  group('top bar', () {
    testWidgets('Back, the name and the pixel size; empty slots hide Compare, To video and Export', (tester) async {
      await _pump(tester);
      expect(find.byKey(const ValueKey('photo.back')), findsOneWidget);
      expect(find.text('IMG_4210.HEIC'), findsOneWidget);
      expect(find.text('4032 × 3024'), findsOneWidget);
      expect(find.byKey(const ValueKey('photo.compare')), findsNothing);
      expect(find.byKey(const ValueKey('photo.toVideo')), findsNothing);
      expect(find.byKey(const ValueKey('photo.export')), findsNothing);
      expect(find.byKey(const ValueKey('test.canvas')), findsOneWidget);
      expectNoOverflow(tester);
    });

    testWidgets('filled slots show Compare, To video and Export and run them', (tester) async {
      final calls = _Calls();
      await _pump(tester, slots: PhotoScreenSlots(canvas: _canvas, compareOverlay: _compare, toVideo: calls.toVideo, export: calls.export));
      expect(find.text(PhotoEditorStrings.toVideo), findsOneWidget, reason: 'labelled at ≥ 360 px');
      expect(find.text(PhotoEditorStrings.export), findsOneWidget);
      expect(find.byKey(const ValueKey('test.compare')), findsNothing);
      await _tap(tester, find.byKey(const ValueKey('photo.compare')));
      expect(find.byKey(const ValueKey('test.compare')), findsOneWidget);
      expect(_state(tester).comparing, isTrue);
      await _tap(tester, find.byKey(const ValueKey('photo.compare')));
      expect(find.byKey(const ValueKey('test.compare')), findsNothing);
      await _tap(tester, find.byKey(const ValueKey('photo.toVideo')));
      await _tap(tester, find.byKey(const ValueKey('photo.export')));
      expect(calls.calls, ['toVideo:0', 'export:0']);
    });

    testWidgets('below 360 px To video and Export are icon buttons with labels in semantics', (tester) async {
      final calls = _Calls();
      await _pump(
        tester,
        surface: SurfaceMatrix.narrowest,
        slots: PhotoScreenSlots(canvas: _canvas, compareOverlay: _compare, toVideo: calls.toVideo, export: calls.export),
      );
      expect(find.text(PhotoEditorStrings.export), findsNothing);
      expect(find.bySemanticsLabel(PhotoEditorStrings.export), findsOneWidget);
      expect(find.bySemanticsLabel(PhotoEditorStrings.toVideo), findsOneWidget);
      expectNoOverflow(tester);
    });

    testWidgets('a photo without a known size shows the size its canvas decodes', (tester) async {
      await _pump(tester, session: PhotoEditorSession(photos: const [_photo2]));
      await tester.pump();
      expect(find.text('1920 × 1080'), findsOneWidget);
    });

    testWidgets('the default canvas explains a photo it cannot read', (tester) async {
      await _pump(tester, slots: const PhotoScreenSlots());
      expect(find.text(PhotoEditorStrings.cantShow), findsOneWidget);
      expectNoOverflow(tester);
    });
  });

  group('tool tray', () {
    testWidgets('all eight tools in the VED order with Beauty on', (tester) async {
      await _pump(tester);
      expect(_trayTools(tester), [
        PhotoToolId.crop,
        PhotoToolId.tone,
        PhotoToolId.hsl,
        PhotoToolId.curves,
        PhotoToolId.beauty,
        PhotoToolId.masks,
        PhotoToolId.text,
        PhotoToolId.presets,
      ]);
      for (final label in ['Crop', 'Tone', 'HSL', 'Curves', 'Beauty', 'Masks', 'Text', 'Presets']) {
        expect(find.text(label), findsOneWidget);
      }
    });

    testWidgets('DOVO_BEAUTY off: Beauty is hidden, not disabled', (tester) async {
      await _pump(tester, beauty: false);
      expect(_trayTools(tester), isNot(contains(PhotoToolId.beauty)));
      expect(_trayTools(tester), hasLength(7));
      expect(find.text('Beauty'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('Beauty')), findsNothing);
    });

    testWidgets('a tool whose slot is empty is hidden', (tester) async {
      await _pump(tester, panels: {PhotoToolId.tone: _panel, PhotoToolId.crop: _panel});
      expect(_trayTools(tester), [PhotoToolId.crop, PhotoToolId.tone]);
    });

    testWidgets('an unsupported device shows no tool', (tester) async {
      await _pump(tester, engineSupported: false);
      await tester.pump();
      expect(_trayTools(tester), isEmpty);
      expect(find.byType(PhotoToolTray), findsOneWidget);
      expectNoOverflow(tester);
    });

    test('PhotoToolGate: beauty needs the flag; unsupported tools and devices hide tools', () {
      expect(const PhotoToolGate(beauty: true).visibleTools(_allPanels), PhotoToolId.trayOrder);
      expect(const PhotoToolGate(beauty: false).visibleTools(_allPanels), isNot(contains(PhotoToolId.beauty)));
      expect(const PhotoToolGate(beauty: true, unsupported: {PhotoToolId.masks}).visibleTools(_allPanels), isNot(contains(PhotoToolId.masks)));
      expect(const PhotoToolGate(beauty: true, editorSupported: false).visibleTools(_allPanels), isEmpty);
      expect(PhotoToolGate.of(null, beauty: true), const PhotoToolGate(beauty: true));
      expect(PhotoToolGate.of(false, beauty: false), const PhotoToolGate(beauty: false, editorSupported: false));
      // No tool has a panel until its ticket fills the slot.
      expect(const PhotoToolGate(beauty: true).visibleTools(photoToolPanelSlots), [for (final t in PhotoToolId.trayOrder) if (photoToolPanelSlots.containsKey(t)) t]);
    });

    testWidgets('a tool opens its panel; tapping it again or Esc closes it; Esc then goes back', (tester) async {
      await _pump(tester);
      await _tap(tester, find.byKey(PhotoToolTray.tileKey(PhotoToolId.tone)));
      expect(_state(tester).openTool, PhotoToolId.tone);
      expect(find.byKey(const ValueKey('photo.panel.tone')), findsOneWidget);
      await _tap(tester, find.byKey(PhotoToolTray.tileKey(PhotoToolId.tone)));
      expect(find.byKey(const ValueKey('photo.panel.tone')), findsNothing);
      await _tap(tester, find.byKey(PhotoToolTray.tileKey(PhotoToolId.curves)));
      expect(find.byKey(const ValueKey('photo.panel.curves')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(_state(tester).openTool, isNull);
      expect(find.byKey(const ValueKey('photo.panel.curves')), findsNothing);
    });

    testWidgets('the panel docks to the right of the canvas on wide landscape screens', (tester) async {
      await _pump(tester, surface: const EditorSurface(Size(1280, 800), platform: TargetPlatform.iOS));
      await _tap(tester, find.byKey(PhotoToolTray.tileKey(PhotoToolId.hsl)));
      final panel = tester.getRect(find.byKey(const ValueKey('photo.panel.hsl')));
      final canvas = tester.getRect(find.byKey(const ValueKey('test.canvas')));
      expect(panel.left, greaterThanOrEqualTo(canvas.right - 0.5));
      expect(panel.width, lessThanOrEqualTo(PhotoEditorScreen.dockWidth));
      expectNoOverflow(tester);
    });
  });

  group('batch', () {
    testWidgets('"1 of 3" with previous and next walks the photos', (tester) async {
      await _pump(tester, session: PhotoEditorSession(photos: const [_photo, _photo2, _photo3]));
      expect(find.text('1 of 3'), findsOneWidget);
      await _tap(tester, find.byKey(const ValueKey('photo.batch.next')));
      expect(find.text('2 of 3'), findsOneWidget);
      expect(_state(tester).session.photo, _photo2);
      await _tap(tester, find.byKey(const ValueKey('photo.batch.next')));
      expect(find.text('3 of 3'), findsOneWidget);
      expect(find.text('800 × 600'), findsOneWidget);
      await _tap(tester, find.byKey(const ValueKey('photo.batch.next')));
      expect(find.text('3 of 3'), findsOneWidget, reason: 'next is disabled on the last photo');
      await _tap(tester, find.byKey(const ValueKey('photo.batch.previous')));
      expect(find.text('2 of 3'), findsOneWidget);
    });

    testWidgets('a single photo has no batch bar', (tester) async {
      await _pump(tester);
      expect(find.byKey(const ValueKey('photo.batch')), findsNothing);
    });
  });

  group('surface matrix', () {
    final calls = _Calls();
    final full = PhotoScreenSlots(canvas: _canvas, compareOverlay: _compare, toVideo: calls.toVideo, export: calls.export);
    final sizes = <EditorSurface>[
      ...SurfaceMatrix.current,
      const EditorSurface(Size(280, 500), textScale: 0.85),
      const EditorSurface(Size(844, 390), textScale: 1.35),
      const EditorSurface(Size(1280, 800), textScale: 1.35),
    ];

    testSurfaces('idle with every slot filled', (tester, surface) async {
      await _pump(tester, surface: surface, slots: full);
      expectNoOverflow(tester);
      expectInside(tester, find.byKey(const ValueKey('photo.back')));
      expectInside(tester, find.byKey(const ValueKey('photo.export')));
      expectInside(tester, find.byType(PhotoToolTray));
      expectOwnerUiRules(tester);
      expectNeutralBorders(tester);
      _expectTargetsAndLabels(tester);
    }, surfaces: sizes);

    testSurfaces('a tool panel open, a batch, comparing', (tester, surface) async {
      await _pump(tester, surface: surface, slots: full, session: PhotoEditorSession(photos: const [_photo, _photo2, _photo3], index: 1));
      await _tap(tester, find.byKey(PhotoToolTray.tileKey(PhotoToolId.masks)));
      await _tap(tester, find.byKey(const ValueKey('photo.compare')));
      expectNoOverflow(tester);
      expect(find.byKey(const ValueKey('photo.panel.masks')), findsOneWidget);
      expectInside(tester, find.byKey(const ValueKey('photo.batch')));
      expectInside(tester, find.byType(PhotoToolTray));
      expectOwnerUiRules(tester);
      expectNeutralBorders(tester);
      _expectTargetsAndLabels(tester);
    }, surfaces: sizes);

    testSurfaces('no hover or press effect on the tray and top bar', (tester, surface) async {
      await _pump(tester, surface: surface, slots: full);
      await expectNoHoverOrPressEffect(tester, find.byKey(PhotoToolTray.tileKey(PhotoToolId.crop)), what: 'Crop tile');
      await expectNoHoverOrPressEffect(tester, find.byKey(const ValueKey('photo.back')), what: 'Back');
    }, surfaces: const [EditorSurface(Size(390, 844)), EditorSurface(Size(1280, 800), platform: TargetPlatform.macOS)]);
  });

  testWidgets('the tray scrolls inside its own clip when the tiles do not fit', (tester) async {
    await _pump(tester, surface: SurfaceMatrix.narrowest);
    expect(find.byKey(const ValueKey('photo.tray.scroll')), findsOneWidget);
    final tray = tester.getRect(find.byType(PhotoToolTray));
    expect(find.ancestor(of: find.byKey(const ValueKey('photo.tray.scroll')), matching: find.byType(ClipRect)), findsWidgets);
    expect(tray.width, lessThanOrEqualTo(280));
  });

  testWidgets('semantics: the canvas is an image, the tray is labelled', (tester) async {
    final handle = tester.ensureSemantics();
    await _pump(tester);
    expect(find.bySemanticsLabel(PhotoEditorStrings.canvasLabel), findsOneWidget);
    expect(find.bySemanticsLabel(PhotoTrayStrings.trayLabel), findsOneWidget);
    expect(tester.getSemantics(find.bySemanticsLabel(PhotoEditorStrings.canvasLabel)).getSemanticsData().flagsCollection.isImage, isTrue);
    handle.dispose();
  });

  test('a session never prints names or paths (rule 30) and walks its photos', () {
    final session = PhotoEditorSession(photos: const [_photo, _photo3], index: 1);
    expect(session.toString(), 'PhotoEditorSession(2 of 2)');
    expect(_photo.toString(), isNot(contains('IMG_4210')));
    expect(_photo.toString(), isNot(contains('content://')));
    expect(session.photo, _photo3);
    expect(session.at(0).photo, _photo);
    expect(session.isBatch, isTrue);
  });
}
