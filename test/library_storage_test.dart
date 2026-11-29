import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/dovo_data.dart';

String join(String a, String b, [String? c]) => [a, b, if (c != null) c].join(Platform.pathSeparator);

void main() {
  late Directory sandbox;
  late Directory container;
  late Directory support;
  late Directory inbox;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('dovo_storage_');
    container = Directory(join(sandbox.path, 'container'))..createSync();
    support = Directory(join(container.path, 'Library', 'Application Support'))..createSync(recursive: true);
    inbox = Directory(join(container.path, 'tmp', 'com.dovo-Inbox'))..createSync(recursive: true);
  });

  tearDown(() => sandbox.delete(recursive: true));

  LibraryStorage mobile() => LibraryStorage(isMobile: true, supportDirectory: () async => support);

  test('desktop considers all local paths persistent', () async {
    final file = File(join(inbox.path, 'a.mkv'))..writeAsStringSync('aaa');
    expect(await LibraryStorage(isMobile: false).isPersistentPath(file.path), isTrue);
  });

  test('mobile marks only files inside managed support directory as persistent', () async {
    final transient = File(join(inbox.path, 'pick.mkv'))..writeAsStringSync('pick');
    final managed = File([support.path, 'dovo', 'library', 'imports', 'movie.mkv'].join(Platform.pathSeparator))
      ..createSync(recursive: true)
      ..writeAsStringSync('movie');

    expect(await mobile().isPersistentPath(transient.path), isFalse);
    expect(await mobile().isPersistentPath(managed.path), isTrue);
  });

  test('rebases stored paths from an old iOS container onto the current one', () {
    const oldId = '11111111-2222-3333-4444-555555555555';
    const newId = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
    final storage = LibraryStorage(
      isMobile: true,
      containerPath: '/private/var/mobile/Containers/Data/Application/$newId/tmp',
    );
    expect(
      storage.resolveStoredPath('/var/mobile/Containers/Data/Application/$oldId/Library/Application Support/a.mkv'),
      '/var/mobile/Containers/Data/Application/$newId/Library/Application Support/a.mkv',
    );
    expect(
      storage.resolveStoredPath('/private/var/mobile/Containers/Data/Application/$oldId/Library/Application Support/b.mkv'),
      '/private/var/mobile/Containers/Data/Application/$newId/Library/Application Support/b.mkv',
    );
    const current = '/private/var/mobile/Containers/Data/Application/$newId/Library/Application Support/c.mkv';
    expect(storage.resolveStoredPath(current), current);
    expect(storage.resolveStoredPath('/Volumes/Media/c.mkv'), '/Volumes/Media/c.mkv');

    final desktop = LibraryStorage(isMobile: false, containerPath: '/Users/me/Library/Caches');
    const iosPath = '/var/mobile/Containers/Data/Application/$oldId/Documents/a.mkv';
    expect(desktop.resolveStoredPath(iosPath), iosPath);
  });
}
