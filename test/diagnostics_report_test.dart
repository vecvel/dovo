// Stats › Copy report names what plays without its location: a link by its host only, a file by
// its name only. Nothing that reaches the clipboard carries a URL, a folder path or a query.

import 'dart:io';

import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'library_test_utils.dart';

const _link = 'https://user:secret@Media.Example.com:8443/private/path/movie.m3u8?token=abc123&sig=zz#t=30';

void _expectNoLocation(String report) {
  expect(report, isNot(contains('http')));
  expect(report, isNot(contains('://')));
  expect(report, isNot(contains('?')));
  for (final secret in ['token', 'abc123', 'secret', 'user', '8443', 'private', 'path', 'movie.m3u8']) {
    expect(report, isNot(contains(secret)), reason: '"$secret" is part of the link');
  }
  for (final folder in ['Users', 'Movies', 'Library', 'Documents', 'Inbox']) {
    expect(report, isNot(contains(folder)), reason: '"$folder" is part of the file location');
  }
}

void main() {
  group('diagnosticsMediaLabel', () {
    test('a link is named by its host only', () {
      expect(diagnosticsMediaLabel(MediaSource.network(_link)), 'media.example.com (link)');
      expect(diagnosticsMediaLabel(MediaSource.network('rtsp://10.0.0.2:554/live/cam?x=1')), '10.0.0.2 (link)');
      expect(diagnosticsMediaLabel(MediaSource.network('https://[::1]:80/a.mp4')), '::1 (link)');
    });

    test('a file is named by its file name only', () {
      expect(diagnosticsMediaLabel(MediaSource.file('/Users/me/Movies/Library/Holiday 2024.mkv')), 'Holiday 2024.mkv (file)');
      expect(diagnosticsMediaLabel(MediaSource.file('file:///private/var/Documents/Inbox/My%20Clip.mp4')), 'My Clip.mp4 (file)');
      expect(diagnosticsMediaLabel(MediaSource.file(r'C:\Users\me\Videos\clip.mp4')), 'clip.mp4 (file)');
      expect(
        diagnosticsMediaLabel(MediaSource.file('content://com.android.providers.media.documents/document/video%3A1234')),
        '1234 (file)',
      );
    });

    test('a link Uri can\'t parse is still a link, and its query never reaches the label', () {
      // A bad port and a broken IPv6 host: Uri.tryParse gives null for both.
      for (final link in ['http://host:8o/v.mp4?token=SECRET', 'http://[::1/v.mp4?t=1#frag']) {
        expect(Uri.tryParse(link), isNull);
        final label = diagnosticsMediaLabel(MediaSource.network(link));
        expect(label, '— (link)');
        for (final secret in ['token', 'SECRET', 'v.mp4', 't=1', 'frag', '?', '#']) {
          expect(label, isNot(contains(secret)), reason: '"$secret" is part of the link');
        }
      }
      _expectNoLocation(diagnosticsReport(PlayerState(currentSource: MediaSource.network('http://host:8o/v.mp4?token=SECRET'))));
    });

    test('a file URI Uri can\'t parse loses its query and fragment; a plain path keeps # in its name', () {
      const broken = 'file://[::1/Documents/clip.mp4?token=SECRET#t=3';
      expect(Uri.tryParse(broken), isNull);
      expect(diagnosticsMediaLabel(MediaSource.file(broken)), 'clip.mp4 (file)');
      expect(diagnosticsMediaLabel(MediaSource.file('/Users/me/Movies/Episode #3.mkv')), 'Episode #3.mkv (file)');
    });

    test('nothing playing, or nothing to name', () {
      expect(diagnosticsMediaLabel(null), '—');
      expect(diagnosticsMediaLabel(MediaSource.network('https:///nohost')), '— (link)');
      expect(diagnosticsMediaLabel(MediaSource.file('/')), '— (file)');
    });
  });

  test('the report carries the stats and no link, path or query', () {
    final remote = diagnosticsReport(PlayerState(currentSource: MediaSource.network(_link)));
    expect(remote, contains('Resolution: '));
    expect(remote, contains('Media: media.example.com (link)'));
    _expectNoLocation(remote);

    final local = diagnosticsReport(
      PlayerState(currentSource: MediaSource.file('/Users/me/Movies/Library/Documents/Inbox/clip.mkv')),
    );
    expect(local, contains('Media: clip.mkv (file)'));
    _expectNoLocation(local);
  });

  testWidgets('Copy report puts the report without the link on the clipboard', (tester) async {
    final env = await LibraryTestEnv.create();
    addTearDown(env.dispose);
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));

    await tester.pumpWidget(
      ProviderScope(
        overrides: env.overrides,
        child: MaterialApp(
          theme: DovoTheme.darkTheme,
          home: const Scaffold(body: SingleChildScrollView(child: DovoDiagnosticsOverlay())),
        ),
      ),
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(DovoDiagnosticsOverlay)));
    await container.read(playerControllerProvider.notifier).openMedia(remoteRef(_link));
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('Copy report'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(copied, isNotNull);
    expect(copied, contains('Media: media.example.com (link)'));
    _expectNoLocation(copied!);
    // Let the toast go.
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('Diagnostics sheet shows full file info rows before stream stats', (tester) async {
    final env = await LibraryTestEnv.create();
    addTearDown(env.dispose);
    final dir = Directory.systemTemp.createTempSync('dovo_diag_test_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/Very.Long.Release.File.Name.2026.1080p.WEB-DL.mkv')
      ..writeAsBytesSync(List<int>.filled(2048, 0));

    await tester.pumpWidget(
      ProviderScope(
        overrides: env.overrides,
        child: MaterialApp(
          theme: DovoTheme.darkTheme,
          home: const Scaffold(body: SingleChildScrollView(child: DovoDiagnosticsOverlay())),
        ),
      ),
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(DovoDiagnosticsOverlay)));
    await container.read(playerControllerProvider.notifier).openMedia(LibraryRepository.mediaRefForFile(file.path));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('Name'), findsOneWidget);
    expect(find.text('Very.Long.Release.File.Name.2026.1080p.WEB-DL.mkv'), findsOneWidget);
    expect(find.text('Size'), findsOneWidget);
    expect(find.text('Modified'), findsOneWidget);
    expect(find.text('Container'), findsOneWidget);
    expect(find.text('Buffered'), findsOneWidget);
  });
}
