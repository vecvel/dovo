// OWNER: HOM-19
//
// What Recents lists besides files (owner 2026-11-27): editor projects and video playlists, by the id the
// app opens them with, and when they were last opened. Files stay in their own table (they join
// the entries); the Home merges both, newest first.

/// The kind of a non-file recent.
enum RecentItemKind {
  /// An editor project (its id).
  project,

  /// A video playlist (its name).
  videoPlaylist,
}

/// One project or video playlist opened recently.
final class RecentItem {
  /// [ref] of [kind], opened at [openedAt].
  const RecentItem({required this.kind, required this.ref, required this.openedAt});

  /// What it is.
  final RecentItemKind kind;

  /// The project id or the video playlist name.
  final String ref;

  /// When it was last opened.
  final DateTime openedAt;

  /// The row's key in `recent_items`.
  String get key => keyOf(kind, ref);

  /// The key of [ref] of [kind].
  static String keyOf(RecentItemKind kind, String ref) => '${kind.name}:$ref';

  @override
  bool operator ==(Object other) =>
      other is RecentItem && other.kind == kind && other.ref == ref && other.openedAt == openedAt;

  @override
  int get hashCode => Object.hash(kind, ref, openedAt);
}

/// A recent file with when it was opened.
final class RecentFileOpen<T> {
  /// [entry] opened at [openedAt].
  const RecentFileOpen(this.entry, this.openedAt);

  /// The file.
  final T entry;

  /// When it was last opened.
  final DateTime openedAt;
}
