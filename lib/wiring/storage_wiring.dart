// The Storage screen's rows from the media packages. The contract
// (`StorageContributor`) is dovo_data's; the app shell's Storage screen lists what
// `storageContributorsProvider` holds, and a media package lists its rows in its own provider, so
// neither imports the other. The app root joins them here, where the editor is
// wired (`editorAppOverrides` in main.dart): today the video editor's rows (projects, waveforms,
// cache, export files, the speech model).

import 'package:dovo_features/dovo_features.dart' show storageContributorsProvider;
import 'package:dovo_video/editor.dart' show editorStorageContributorsProvider;
import 'package:flutter_riverpod/misc.dart';

/// The Storage screen's contributors: every media package's rows, in this order.
List<Override> storageContributorOverrides() => [
      storageContributorsProvider.overrideWith((ref) => [...ref.watch(editorStorageContributorsProvider)]),
    ];
