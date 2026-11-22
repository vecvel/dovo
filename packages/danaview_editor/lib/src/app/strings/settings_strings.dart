// OWNER: UX-04
//
// Copy of the Editor settings screen and the editor's Settings › Storage contributors
// (ARCH §17.10, ux.md §4.8). Plain, specific, with a next step (ARCH §19).

import '../editor_prefs.dart';
import '../editor_storage_contributor.dart' show EditorCacheUse;

/// Copy of the Editor settings screen (ARCH §17.10).
abstract final class SettingsStrings {
  /// Screen title (also the Settings row title in `danaview_features`).
  static const String title = 'Video editor';

  /// Top-bar subtitle: what the screen is for.
  static const String subtitle = 'Preview, timeline and new projects';

  /// Back button.
  static const String back = 'Back';

  /// Section: preview.
  static const String previewSection = 'Preview';

  /// Section: timeline.
  static const String timelineSection = 'Timeline';

  /// Section: new projects.
  static const String newProjectsSection = 'New projects';

  /// Proxy media setting title.
  static const String proxyTitle = 'Proxy media';

  /// Proxy media setting description.
  static const String proxyDescription =
      'Edit large or fast videos with lighter copies so playback stays smooth. Exports always use the originals.';

  /// Default preview quality title.
  static const String previewQualityTitle = 'Default preview quality';

  /// Default preview quality description.
  static const String previewQualityDescription = 'How sharp the preview is when a project opens. Exports are always full quality.';

  /// Centre playhead title.
  static const String centerPlayheadTitle = 'Center playhead on touch';

  /// Centre playhead subtitle.
  static const String centerPlayheadSubtitle = 'Scroll the timeline under a fixed playhead.';

  /// Snapping haptics title.
  static const String snappingHapticsTitle = 'Snapping haptics';

  /// Snapping haptics subtitle.
  static const String snappingHapticsSubtitle = 'A light tap when a clip snaps into place.';

  /// Default aspect title.
  static const String aspectTitle = 'Default format';

  /// Default aspect description.
  static const String aspectDescription = 'Preselected when you create a project. Each project can change it later.';

  /// Label of a [ProxyMediaMode].
  static String proxyLabel(ProxyMediaMode mode) => switch (mode) {
        ProxyMediaMode.auto => 'Auto',
        ProxyMediaMode.always => 'Always',
        ProxyMediaMode.off => 'Off',
      };

  /// Explanation of the selected [ProxyMediaMode].
  static String proxyHint(ProxyMediaMode mode) => switch (mode) {
        ProxyMediaMode.auto => 'Recommended: proxies are made only for media that needs them.',
        ProxyMediaMode.always => 'Every video gets a proxy. Uses more storage.',
        ProxyMediaMode.off => 'Large videos may play back slowly while editing.',
      };

  /// Appended to the hint of the proxy mode that is this device's tier default (Always on
  /// minimal/low devices).
  static const String proxyTierDefaultMark = 'Recommended for this device.';

  /// Hint of Auto where the tier default is another mode (Auto is then not the recommendation).
  static const String proxyAutoNotDefault = 'Proxies are made only for media that needs them.';

  /// Label of a [PreviewQualityPreference].
  static String previewQualityLabel(PreviewQualityPreference quality) => switch (quality) {
        PreviewQualityPreference.auto => 'Auto',
        PreviewQualityPreference.full => 'Full',
        PreviewQualityPreference.half => 'Half',
      };

  /// Label of a [NewProjectAspect].
  static String aspectLabel(NewProjectAspect aspect) => switch (aspect) {
        NewProjectAspect.matchFirstClip => 'Match first clip',
        NewProjectAspect.landscape16x9 => '16:9',
        NewProjectAspect.portrait9x16 => '9:16',
        NewProjectAspect.square => '1:1',
        NewProjectAspect.portrait4x5 => '4:5',
      };
}

/// Copy of the editor's Settings › Storage contributors (ARCH §17.10).
abstract final class StorageStrings {
  /// Section header on the Storage screen.
  static const String section = 'Video editor';

  /// Projects contributor title.
  static const String projectsTitle = 'Projects';

  /// Projects contributor explanation.
  static const String projectsSubtitle = 'Projects keep their recordings, stills and copies of picked media. '
      'Delete projects in Projects to free that space; your original videos, photos and music are never touched.';

  /// Spoken after the projects row.
  static const String openProjects = 'Opens Projects';

  /// `1 project`, `3 projects`.
  static String projectCount(int count) => count == 1 ? '1 project' : '$count projects';

  /// Cache contributor title.
  static const String cacheTitle = 'Editor caches';

  /// Cache contributor explanation.
  static const String cacheSubtitle = 'Editor caches hold timeline thumbnails, proxies and preview files that are made again when needed.';

  /// Cache clear row and confirmation title.
  static const String clearCache = 'Clear editor caches';

  /// Cache clear confirmation message.
  static const String clearCacheMessage = 'Timeline thumbnails, preview proxies, look previews and rendered previews '
      'are deleted and made again when needed. Your projects and media stay.';

  /// Waveforms contributor title.
  static const String wavesTitle = 'Waveforms';

  /// Waveforms contributor explanation.
  static const String wavesSubtitle = 'Waveforms of the audio in your projects are drawn again when needed.';

  /// Waveforms clear row and confirmation title.
  static const String clearWaves = 'Clear waveforms';

  /// Waveforms clear confirmation message.
  static const String clearWavesMessage = 'Audio waveforms are deleted and drawn again when a project needs them. '
      'Your projects and media stay.';

  /// Waveforms cleared with nothing to free.
  static const String wavesAlreadyEmpty = 'There are no waveforms to clear';

  /// Cache clear confirmation button.
  static const String clearCacheConfirm = 'Clear';

  /// Cache cleared with nothing to free.
  static const String cacheAlreadyEmpty = 'The editor cache is already empty';

  /// Why the cache can't be cleared right now.
  static String cacheBlocked(EditorCacheUse use) => switch (use) {
        EditorCacheUse.none => '',
        EditorCacheUse.projectOpen => 'Close the video editor to clear its cache.',
        EditorCacheUse.exportRunning => 'An export is running. Clear the cache when it finishes.',
        EditorCacheUse.captionsRunning => 'Auto captions are running. Clear the cache when they finish.',
        EditorCacheUse.jobRunning => 'The editor is still preparing media. Try again in a moment.',
      };

  /// Export files contributor title (FIX-QA05-D8-2).
  static const String exportsTitle = 'Export files';

  /// Export files contributor explanation.
  static const String exportsSubtitle = 'Exports are written here before they are saved. Files left by stopped or '
      'unfinished exports can be cleared; videos you saved to Photos, Gallery or Files stay.';

  /// Export files clear row and confirmation title.
  static const String clearExports = 'Clear export files';

  /// Export files clear confirmation message.
  static const String clearExportsMessage = 'Export files that no export still needs are deleted. Exports that are '
      'running or waiting to be saved stay, and so do your projects and saved videos.';

  /// Export files cleared with nothing to free.
  static const String exportsAlreadyEmpty = 'There are no export files to clear';

  /// The export records could not be read, so nothing was cleared.
  static const String exportsUnreadable = 'Export files could not be checked. Try again in a moment.';

  /// `1 file`, `3 files`.
  static String exportFileCount(int count) => count == 1 ? '1 file' : '$count files';

  /// Why the export files can't be cleared right now.
  static String exportsBlocked(EditorCacheUse use) => switch (use) {
        EditorCacheUse.none => '',
        EditorCacheUse.projectOpen => 'Close the video editor to clear export files.',
        EditorCacheUse.exportRunning => 'An export is running. Clear export files when it finishes.',
        EditorCacheUse.captionsRunning => 'Auto captions are running. Clear export files when they finish.',
        EditorCacheUse.jobRunning => 'The editor is still preparing media. Try again in a moment.',
      };
}
