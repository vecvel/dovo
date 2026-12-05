// OWNER: HYB-01
//
// The Dart side of dovo_playback: the surface and AirPlay platform views carry the contract's view
// types and creation params, gravity changes reach the live layer through the host API, what the
// controls cover of the screen reaches the native player (for its subtitles), the
// AirPlay button is a 44 × 44 labelled target that keeps its taps, and other platforms build no
// platform view.

import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_playback/src/platform/pigeon/avplayer_api.g.dart';
import 'package:dovo_playback/src/platform/view_types.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records the platform views created through the `flutter/platform_views` channel.
class _PlatformViews {
  final created = <({String viewType, Map<Object?, Object?> params})>[];
  final disposed = <int>[];

  void install(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      final args = call.arguments;
      switch (call.method) {
        case 'create':
          final map = args as Map<Object?, Object?>;
          final bytes = map['params'] as Uint8List?;
          final params = bytes == null
              ? const <Object?, Object?>{}
              : const StandardMessageCodec().decodeMessage(ByteData.sublistView(bytes)) as Map<Object?, Object?>;
          created.add((viewType: map['viewType']! as String, params: params));
        case 'dispose':
          disposed.add(args is int ? args : (args as Map<Object?, Object?>)['id']! as int);
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform_views, null));
  }
}

/// Records gravity and controls-inset changes (the only host calls the widgets make).
class _FakeHost extends AvPlayerHostApi {
  final gravities = <(int, String)>[];
  final insets = <(int, double, int)>[];

  @override
  Future<void> setGravity(int playerId, String gravity) async => gravities.add((playerId, gravity));

  @override
  Future<void> setControlsInset(int playerId, double bottom, int animationMs) async =>
      insets.add((playerId, bottom, animationMs));
}

Widget _host(Widget child) => Directionality(textDirection: TextDirection.ltr, child: Center(child: child));

void main() {
  test('view types and gravities are the contract', () {
    expect(avPlayerSurfaceViewType, 'dovo/avplayer_surface');
    expect(airPlayButtonViewType, 'dovo/airplay_button');
    expect(avPlayerGravities, ['aspect', 'fill', 'cover']);
  });

  group('AvPlayerSurface', () {
    testWidgets('creates dovo/avplayer_surface with the player id and gravity on iOS', (tester) async {
      final views = _PlatformViews()..install(tester);
      await tester.pumpWidget(_host(const SizedBox(
        width: 320,
        height: 180,
        child: AvPlayerSurface(playerId: 7, gravity: 'cover', platform: TargetPlatform.iOS),
      )));
      await tester.pump();
      expect(find.byType(UiKitView), findsOneWidget);
      expect(views.created, hasLength(1));
      expect(views.created.single.viewType, 'dovo/avplayer_surface');
      expect(views.created.single.params, {'playerId': 7, 'gravity': 'cover'});
      final view = tester.widget<UiKitView>(find.byType(UiKitView));
      expect(view.hitTestBehavior, PlatformViewHitTestBehavior.transparent);
      expect(view.gestureRecognizers, isNull);
    });

    testWidgets('defaults to aspect and maps an unknown gravity to aspect', (tester) async {
      final views = _PlatformViews()..install(tester);
      await tester.pumpWidget(_host(const SizedBox(
        width: 100,
        height: 100,
        child: AvPlayerSurface(playerId: 1, gravity: 'zoom', platform: TargetPlatform.iOS),
      )));
      await tester.pump();
      expect(views.created.single.params, {'playerId': 1, 'gravity': 'aspect'});
      expect(const AvPlayerSurface(playerId: 1).gravity, 'aspect');
    });

    testWidgets('a new gravity goes to the live layer; a new player creates a new view', (tester) async {
      final views = _PlatformViews()..install(tester);
      final host = _FakeHost();
      Widget surface(int id, String gravity) => _host(SizedBox(
            width: 100,
            height: 100,
            child: AvPlayerSurface(playerId: id, gravity: gravity, api: host, platform: TargetPlatform.iOS),
          ));
      await tester.pumpWidget(surface(3, 'aspect'));
      await tester.pump();
      await tester.pumpWidget(surface(3, 'fill'));
      await tester.pump();
      expect(host.gravities, [(3, 'fill')]);
      expect(views.created, hasLength(1), reason: 'a gravity change keeps the native view (and its PiP source)');

      await tester.pumpWidget(surface(4, 'fill'));
      await tester.pump();
      expect(host.gravities, [(3, 'fill')], reason: 'a new view takes its gravity from the creation params');
      expect(views.created, hasLength(2));
      expect(views.created.last.params, {'playerId': 4, 'gravity': 'fill'});
      expect(views.disposed, hasLength(1));
    });

    testWidgets('what the controls cover goes to the player: animated as they fade, at once for a new player',
        (tester) async {
      _PlatformViews().install(tester);
      final host = _FakeHost();
      Widget surface(int id, double inset) => _host(SizedBox(
            width: 100,
            height: 100,
            child: AvPlayerSurface(
              playerId: id,
              controlsInset: inset,
              controlsInsetAnimation: const Duration(milliseconds: 250),
              api: host,
              platform: TargetPlatform.iOS,
            ),
          ));
      await tester.pumpWidget(surface(3, 0));
      expect(host.insets, [(3, 0.0, 0)], reason: 'a new surface clears what a closed player screen left');
      await tester.pumpWidget(surface(3, 139));
      await tester.pumpWidget(surface(3, 139));
      await tester.pumpWidget(surface(3, 0));
      expect(host.insets, [(3, 0.0, 0), (3, 139.0, 250), (3, 0.0, 250)]);
      // A new player hears the current inset at once, without a move.
      await tester.pumpWidget(surface(4, 0));
      expect(host.insets.last, (4, 0.0, 0));
      host.insets.clear();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(surface(5, 139));
      expect(host.insets, [(5, 139.0, 0)], reason: 'a surface that mounts under the controls');
      // Off iOS there is no native player to tell.
      host.insets.clear();
      await tester.pumpWidget(_host(SizedBox(
        width: 100,
        height: 100,
        child: AvPlayerSurface(playerId: 6, controlsInset: 139, api: host, platform: TargetPlatform.android),
      )));
      expect(host.insets, isEmpty);
    });

    testWidgets('builds black without a platform view off iOS', (tester) async {
      final views = _PlatformViews()..install(tester);
      for (final platform in [TargetPlatform.android, TargetPlatform.macOS, TargetPlatform.windows]) {
        await tester.pumpWidget(_host(SizedBox(width: 100, height: 100, child: AvPlayerSurface(playerId: 1, platform: platform))));
        expect(find.byType(UiKitView), findsNothing);
        final box = tester.widget<ColoredBox>(find.byType(ColoredBox));
        expect(box.color, const Color(0xFF000000));
      }
      expect(views.created, isEmpty);
    });
  });

  group('AirPlayButton', () {
    testWidgets('creates dovo/airplay_button 44 x 44 with the tint as ARGB on iOS', (tester) async {
      final views = _PlatformViews()..install(tester);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_host(const AirPlayButton(tint: Color(0xFFE6E6EA), platform: TargetPlatform.iOS)));
      await tester.pump();
      expect(views.created.single.viewType, 'dovo/airplay_button');
      expect(views.created.single.params, {'tint': 0xFFE6E6EA});
      expect(tester.getSize(find.byType(UiKitView)), const Size(44, 44));
      final view = tester.widget<UiKitView>(find.byType(UiKitView));
      expect(view.gestureRecognizers, isNotEmpty, reason: 'the route picker handles its own taps');
      expect(find.bySemanticsLabel('AirPlay'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('defaults to a white tint and takes a label', (tester) async {
      final views = _PlatformViews()..install(tester);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_host(const AirPlayButton(semanticLabel: 'Play on another screen', platform: TargetPlatform.iOS)));
      await tester.pump();
      expect(views.created.single.params, {'tint': 0xFFFFFFFF});
      expect(find.bySemanticsLabel('Play on another screen'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('keeps a 44 x 44 slot without a platform view off iOS', (tester) async {
      final views = _PlatformViews()..install(tester);
      await tester.pumpWidget(_host(const AirPlayButton(platform: TargetPlatform.android)));
      expect(find.byType(UiKitView), findsNothing);
      expect(tester.getSize(find.byType(AirPlayButton)), const Size(44, 44));
      expect(views.created, isEmpty);
    });

    testWidgets('fits at text scale 1.35', (tester) async {
      _PlatformViews().install(tester);
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.35)),
        child: _host(const AirPlayButton(platform: TargetPlatform.iOS)),
      ));
      await tester.pump();
      expect(tester.getSize(find.byType(UiKitView)), const Size(44, 44));
      expect(tester.takeException(), isNull);
    });
  });
}
