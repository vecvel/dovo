// The storage contributor contract (ARCH §17.10, ux.md §4.8): what a media package keeps on the
// device, described for the app's Storage screen, which lists, measures, clears and opens it without
// knowing the package. The app root collects the contributors.

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter/widgets.dart' show BuildContext, IconData;

/// What a [StorageContributor] currently holds.
@immutable
class StorageContributorUsage {
  const StorageContributorUsage({required this.bytes, this.detail, this.complete = true, this.clearBlockedReason});

  /// Bytes on this device.
  final int bytes;

  /// A short count shown before the size, e.g. `3 projects`; null shows the size alone.
  final String? detail;

  /// False when part of it couldn't be read, so the real figure may be higher.
  final bool complete;

  /// Why the contributor's clear action can't run right now (e.g. a project is open), shown instead
  /// of the action; null when it can run.
  final String? clearBlockedReason;

  @override
  bool operator ==(Object other) =>
      other is StorageContributorUsage &&
      other.bytes == bytes &&
      other.detail == detail &&
      other.complete == complete &&
      other.clearBlockedReason == clearBlockedReason;

  @override
  int get hashCode => Object.hash(bytes, detail, complete, clearBlockedReason);

  @override
  String toString() => 'StorageContributorUsage($bytes bytes${detail == null ? '' : ', $detail'}'
      '${complete ? '' : ', incomplete'}${clearBlockedReason == null ? '' : ', blocked'})';
}

/// What a contributor's clear action did.
@immutable
class StorageClearOutcome {
  /// The clean-up ran and freed [freedBytes].
  const StorageClearOutcome.done({this.freedBytes = 0}) : blockedReason = null;

  /// Nothing was deleted because something still uses the data ([blockedReason] is shown).
  const StorageClearOutcome.blocked(String this.blockedReason)
      : freedBytes = 0;

  /// Bytes freed.
  final int freedBytes;

  /// Why nothing was deleted, or null when the clean-up ran.
  final String? blockedReason;

  /// Whether the clean-up ran.
  bool get done => blockedReason == null;
}

/// A clean-up a contributor offers on the Storage screen. The screen always asks first, with the
/// contributor's own copy.
@immutable
class StorageClearAction {
  const StorageClearAction({
    required this.label,
    required this.confirmTitle,
    required this.confirmMessage,
    required this.run,
    this.confirmLabel = 'Clear',
    this.buttonLabel = 'Clear',
    this.destructive = false,
    this.icon,
  });

  /// Row title, e.g. `Clear editor cache`.
  final String label;

  /// Confirmation title.
  final String confirmTitle;

  /// Confirmation message: what goes and what stays.
  final String confirmMessage;

  /// Confirmation button label.
  final String confirmLabel;

  /// The short action on the row, e.g. `Clear` or `Delete`.
  final String buttonLabel;

  /// Whether the confirmation is styled as destructive (deleting downloads rather than caches).
  final bool destructive;

  /// Row icon; null uses the Storage screen's clean-up icon.
  final IconData? icon;

  /// Performs the clean-up. It re-checks whatever blocks it and reports
  /// [StorageClearOutcome.blocked] instead of deleting data in use.
  final Future<StorageClearOutcome> Function() run;
}

/// Opens the place where this storage is managed (e.g. the editor's Projects screen).
@immutable
class StorageOpenAction {
  const StorageOpenAction({required this.label, required this.onOpen, this.buttonLabel = 'Manage'});

  /// Spoken after the row, e.g. `Opens Projects`.
  final String label;

  /// The short action on the row.
  final String buttonLabel;

  /// Navigates; called with the Storage screen's context.
  final void Function(BuildContext context) onOpen;
}

/// The groups of the Storage screen, in display order.
enum StorageGroup {
  /// Files in the Dovo library and Recently deleted.
  library('Library'),

  /// Data made again when needed: thumbnails, waveforms, editor caches, downloaded models.
  caches('Caches'),

  /// Editor projects and export files.
  editor('Editor'),

  /// What Dovo remembers about what you watched, opened and signed.
  privacy('Privacy data');

  const StorageGroup(this.label);

  /// The section header.
  final String label;
}

/// Storage that a media package (the video editor, the speech model) keeps on this device, shown on
/// the app's Storage screen without the screen depending on that package (ARCH §17.10, ux.md §4.8).
///
/// The app root hands the contributors to the Storage screen. Each is listed under its [group],
/// after the screen's own rows of that group, in the order given.
abstract class StorageContributor {
  const StorageContributor();

  /// Stable id (widget keys, tests).
  String get id;

  /// Section header, e.g. `Video editor` (spoken in the summary; rows are grouped by [group]).
  String get section;

  /// The Storage screen group the row is listed under.
  StorageGroup get group => StorageGroup.caches;

  /// Row title, e.g. `Video editor projects`.
  String get title;

  /// One or two sentences on what it holds and what clearing does (shown under the section).
  String get subtitle;

  /// Row icon.
  IconData get icon;

  /// The current usage first, then a new value whenever it changes (e.g. after [clearAction]). Each
  /// call starts a fresh measurement.
  Stream<StorageContributorUsage> watchUsage();

  /// The clean-up offered here, or null when it can't be cleared from Storage (editor projects are
  /// deleted in the editor's Projects screen).
  StorageClearAction? get clearAction => null;

  /// Opens the screen that manages this storage, or null.
  StorageOpenAction? get openAction => null;

  /// Absolute folders inside the app's cache folders that this contributor owns: the Storage
  /// screen's own cache figure leaves them out and its "Clear cache" never deletes them.
  Set<String> get ownedPaths => const {};
}
