// OWNER: HOM-15
//
// Library regression suite, the merge gate of ARCH v1.2 V2-32 (BUILD_PLAN HOM-15;
// FILES_MEDIA_HOME_PLAN P-1…P-8): the HOM-06 (hub), HOM-07 (video playlists) and HOM-08 (folders)
// preservation tests in one isolate, each pinning the behaviour and pixels of its sections in the
// Files & Media Home.
//
// Run it with `bash scripts/ci/v12/home_preservation.sh` (or `flutter test
// test/v12/preservation/suite_test.dart`). `home_preservation.sh --self-check` proves the gate
// bites: it plants a changed Continue watching label in a scratch copy of the repo and requires this
// suite to fail there.

import 'package:flutter_test/flutter_test.dart';

import 'folders/folders_behaviour_test.dart' as folders_behaviour;
import 'folders/folders_golden_test.dart' as folders_golden;
import 'hub/hub_behaviour_test.dart' as hub_behaviour;
import 'hub/hub_golden_test.dart' as hub_golden;
import 'video_playlists/video_playlists_behaviour_test.dart' as video_playlists_behaviour;
import 'video_playlists/video_playlists_golden_test.dart' as video_playlists_golden;

/// The HOM-06…HOM-08 suites, with the path of the file each golden test resolves against.
final List<({String name, String file, void Function() body})> _preservation = [
  (name: 'HOM-06 hub behaviour', file: 'hub/hub_behaviour_test.dart', body: hub_behaviour.main),
  (name: 'HOM-06 hub goldens', file: 'hub/hub_golden_test.dart', body: hub_golden.main),
  (name: 'HOM-07 video playlists behaviour', file: 'video_playlists/video_playlists_behaviour_test.dart', body: video_playlists_behaviour.main),
  (name: 'HOM-07 video playlists goldens', file: 'video_playlists/video_playlists_golden_test.dart', body: video_playlists_golden.main),
  (name: 'HOM-08 folders behaviour', file: 'folders/folders_behaviour_test.dart', body: folders_behaviour.main),
  (name: 'HOM-08 folders goldens', file: 'folders/folders_golden_test.dart', body: folders_golden.main),
];

/// Makes `matchesGoldenFile('goldens/…')` in [body] resolve next to [file] (relative to this
/// directory), as it does when that file runs on its own.
void _goldensBesides(String file, void Function() body) {
  late GoldenFileComparator previous;
  setUp(() {
    previous = goldenFileComparator;
    final here = (previous as LocalFileComparator).basedir;
    goldenFileComparator = LocalFileComparator(here.resolve(file));
    addTearDown(() => goldenFileComparator = previous);
  });
  body();
}

void main() {
  for (final suite in _preservation) {
    group(suite.name, () => _goldensBesides(suite.file, suite.body));
  }
}
