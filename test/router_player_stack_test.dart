import 'package:dovo/router/app_router.dart' show isRouterOnPlayer, pushPlayerIfNeeded;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('repeated pushPlayerIfNeeded while on /player does not stack duplicate player routes',
      (tester) async {
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (_, __) => const Scaffold(body: Text('HomeScreen')),
        ),
        GoRoute(
          path: '/player',
          builder: (_, __) => const Scaffold(body: Text('PlayerScreen')),
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    expect(find.text('HomeScreen'), findsOneWidget);
    expect(isRouterOnPlayer(router), isFalse);

    // Imperative push to /player (matching how Home/Files/Videos open the player).
    pushPlayerIfNeeded(router);
    await tester.pumpAndSettle();
    expect(find.text('PlayerScreen'), findsOneWidget);
    expect(isRouterOnPlayer(router), isTrue);

    // Simulate N PiP restore / incoming open events while already on /player.
    for (var i = 0; i < 5; i++) {
      pushPlayerIfNeeded(router);
      await tester.pumpAndSettle();
    }
    expect(find.text('PlayerScreen'), findsOneWidget);
    expect(isRouterOnPlayer(router), isTrue);

    // A single Back / pop must return directly to HomeScreen (not require 5+ backs).
    router.pop();
    await tester.pumpAndSettle();
    expect(find.text('HomeScreen'), findsOneWidget);
    expect(isRouterOnPlayer(router), isFalse);
  });
}
