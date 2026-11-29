import 'dart:async';
import 'dart:io';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../library/filters/entry_widgets.dart' show formatFileSize;
import '../player/link_save.dart';
import 'link_fetch.dart';

/// Lifecycle of a backgrounded link download shown from Dovo's header icon,
/// active download sheet, and Dynamic Island / Lock Screen Live Activity.
enum BackgroundDownloadStatus {
  downloading,
  completed,
  failed,
  cancelled,
}

@immutable
final class BackgroundDownloadEntry {
  const BackgroundDownloadEntry({
    required this.id,
    required this.title,
    required this.status,
    this.receivedBytes = 0,
    this.totalBytes,
    this.localPath,
    this.failureMessage,
    this.canOpen = false,
  });

  final String id;
  final String title;
  final BackgroundDownloadStatus status;
  final int receivedBytes;
  final int? totalBytes;
  final String? localPath;
  final String? failureMessage;
  final bool canOpen;

  bool get isActive => status == BackgroundDownloadStatus.downloading;

  double? get fraction {
    final total = totalBytes;
    if (total == null || total <= 0) return null;
    return (receivedBytes / total).clamp(0.0, 1.0);
  }

  BackgroundDownloadEntry copyWith({
    BackgroundDownloadStatus? status,
    int? receivedBytes,
    int? totalBytes,
    String? localPath,
    String? failureMessage,
    bool? canOpen,
  }) =>
      BackgroundDownloadEntry(
        id: id,
        title: title,
        status: status ?? this.status,
        receivedBytes: receivedBytes ?? this.receivedBytes,
        totalBytes: totalBytes ?? this.totalBytes,
        localPath: localPath ?? this.localPath,
        failureMessage: failureMessage ?? this.failureMessage,
        canOpen: canOpen ?? this.canOpen,
      );
}

/// Optional platform bridge connecting [BackgroundDownloadsController] to
/// iOS Dynamic Island / Lock Screen Live Activities and Android Foreground
/// Service notifications (overridden in `lib/wiring/link_save_wiring.dart`).
abstract interface class BackgroundDownloadPlatformPort {
  Future<void> beginActivity({
    required String id,
    required String title,
    int? totalBytes,
  });

  Future<void> updateActivity({
    required String id,
    required String title,
    required int receivedBytes,
    int? totalBytes,
  });

  Future<void> endActivity({
    required String id,
    required String title,
    String? destinationPath,
    bool completed = false,
    bool failed = false,
    bool cancelled = false,
  });

  /// Download ids cancelled from an external surface (Lock Screen / Notification).
  Stream<String> get cancelRequests;

  /// Download ids requested to open from an external surface (Lock Screen / Notification).
  Stream<String> get openRequests;
}

final backgroundDownloadPlatformProvider =
    Provider<BackgroundDownloadPlatformPort?>((ref) => null);

final backgroundDownloadsProvider = NotifierProvider<
    BackgroundDownloadsController, List<BackgroundDownloadEntry>>(
  BackgroundDownloadsController.new,
);

/// Coordinates backgrounded `openAnyLink` downloads, Live Activity sync, cache
/// cleanup, and re-opening progress or completed viewers from the Library header.
class BackgroundDownloadsController
    extends Notifier<List<BackgroundDownloadEntry>> {
  final Map<String, VoidCallback> _cancelCallbacks = {};
  final Map<String, VoidCallback> _reopenCallbacks = {};
  final Map<String, Future<bool?> Function(BuildContext context)> _openCompleted =
      {};
  final Map<String, Directory> _ownedCacheDirs = {};
  final Map<String, DateTime> _lastActivityPush = {};

  /// Callback installed by the root app shell to present a download surface
  /// when the user taps a Lock Screen / Dynamic Island Live Activity or notification.
  void Function(String id)? onExternalOpen;

  StreamSubscription<String>? _cancelSub;
  StreamSubscription<String>? _openSub;

  @override
  List<BackgroundDownloadEntry> build() {
    _cancelSub?.cancel();
    _openSub?.cancel();
    final platform = ref.watch(backgroundDownloadPlatformProvider);
    if (platform != null) {
      _cancelSub = platform.cancelRequests.listen(cancel);
      _openSub = platform.openRequests.listen(_handleExternalOpen);
    }
    ref.onDispose(() {
      _cancelSub?.cancel();
      _openSub?.cancel();
    });
    return const [];
  }

  /// Registers a download whose dialog was dismissed into the background.
  void track({
    required String id,
    required String title,
    required int receivedBytes,
    required int? totalBytes,
    required VoidCallback onCancel,
    required VoidCallback onReopenDialog,
    Directory? ownedCacheFolder,
  }) {
    _cancelCallbacks[id] = onCancel;
    _reopenCallbacks[id] = onReopenDialog;
    if (ownedCacheFolder != null) {
      _ownedCacheDirs[id] = ownedCacheFolder;
    }

    final existingIdx = state.indexWhere((e) => e.id == id);
    final entry = BackgroundDownloadEntry(
      id: id,
      title: title,
      status: BackgroundDownloadStatus.downloading,
      receivedBytes: receivedBytes,
      totalBytes: totalBytes,
    );
    if (existingIdx >= 0) {
      state = [
        for (var i = 0; i < state.length; i++) i == existingIdx ? entry : state[i],
      ];
    } else {
      state = [entry, ...state];
    }

    unawaited(
      ref.read(backgroundDownloadPlatformProvider)?.beginActivity(
            id: id,
            title: title,
            totalBytes: totalBytes,
          ),
    );
  }

  void updateProgress(String id, int receivedBytes, int? totalBytes) {
    final idx = state.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final current = state[idx];
    if (!current.isActive) return;

    state = [
      for (var i = 0; i < state.length; i++)
        i == idx
            ? current.copyWith(
                receivedBytes: receivedBytes,
                totalBytes: totalBytes ?? current.totalBytes,
              )
            : state[i],
    ];

    final now = DateTime.now();
    final last = _lastActivityPush[id];
    if (last == null || now.difference(last).inMilliseconds >= 250) {
      _lastActivityPush[id] = now;
      unawaited(
        ref.read(backgroundDownloadPlatformProvider)?.updateActivity(
              id: id,
              title: current.title,
              receivedBytes: receivedBytes,
              totalBytes: totalBytes ?? current.totalBytes,
            ),
      );
    }
  }

  void markCompleted(
    String id, {
    required String localPath,
    required Future<bool?> Function(BuildContext context) onOpen,
  }) {
    _cancelCallbacks.remove(id);
    _reopenCallbacks.remove(id);
    _openCompleted[id] = onOpen;
    _lastActivityPush.remove(id);

    final idx = state.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final entry = state[idx];
    state = [
      for (var i = 0; i < state.length; i++)
        i == idx
            ? entry.copyWith(
                status: BackgroundDownloadStatus.completed,
                receivedBytes: entry.totalBytes ?? entry.receivedBytes,
                localPath: localPath,
                canOpen: true,
              )
            : state[i],
    ];

    unawaited(
      ref.read(backgroundDownloadPlatformProvider)?.endActivity(
            id: id,
            title: entry.title,
            destinationPath: localPath,
            completed: true,
          ),
    );
  }

  void markFailed(String id, String message) {
    _cancelCallbacks.remove(id);
    _reopenCallbacks.remove(id);
    _openCompleted.remove(id);
    _lastActivityPush.remove(id);
    final dir = _ownedCacheDirs.remove(id);
    if (dir != null) deleteLinkCacheFolder(dir);

    final idx = state.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final entry = state[idx];
    state = [
      for (var i = 0; i < state.length; i++)
        i == idx
            ? entry.copyWith(
                status: BackgroundDownloadStatus.failed,
                failureMessage: message,
              )
            : state[i],
    ];

    unawaited(
      ref.read(backgroundDownloadPlatformProvider)?.endActivity(
            id: id,
            title: entry.title,
            failed: true,
          ),
    );
  }

  void cancel(String id) {
    final cb = _cancelCallbacks.remove(id);
    cb?.call();
    _reopenCallbacks.remove(id);
    _openCompleted.remove(id);
    _lastActivityPush.remove(id);
    final dir = _ownedCacheDirs.remove(id);
    if (dir != null) deleteLinkCacheFolder(dir);

    final idx = state.indexWhere((e) => e.id == id);
    if (idx < 0) {
      // Also forward cancellation to linkSaveController if this id belongs to a Save-to-Dovo task.
      unawaited(ref.read(linkSaveControllerProvider.notifier).cancel(id));
      return;
    }
    final title = state[idx].title;
    state = [for (final e in state) if (e.id != id) e];
    unawaited(
      ref.read(backgroundDownloadPlatformProvider)?.endActivity(
            id: id,
            title: title,
            cancelled: true,
          ),
    );
  }

  void reopenDialog(String id) {
    _reopenCallbacks[id]?.call();
  }

  Future<void> openCompleted(BuildContext context, String id) async {
    final handler = _openCompleted.remove(id);
    final dir = _ownedCacheDirs.remove(id);
    state = [for (final e in state) if (e.id != id) e];
    if (handler == null) {
      if (dir != null) deleteLinkCacheFolder(dir);
      return;
    }
    var retain = false;
    try {
      retain = (await handler(context)) == true;
    } finally {
      if (!retain && dir != null) deleteLinkCacheFolder(dir);
    }
  }

  void dismiss(String id) {
    _cancelCallbacks.remove(id);
    _reopenCallbacks.remove(id);
    _openCompleted.remove(id);
    _lastActivityPush.remove(id);
    final dir = _ownedCacheDirs.remove(id);
    if (dir != null) deleteLinkCacheFolder(dir);
    state = [for (final e in state) if (e.id != id) e];
  }

  void clearFinished() {
    final finishedIds = [
      for (final e in state)
        if (!e.isActive) e.id,
    ];
    for (final id in finishedIds) {
      dismiss(id);
    }
  }

  void _handleExternalOpen(String id) {
    onExternalOpen?.call(id);
  }

  static bool _downloadsSheetOpen = false;

  /// Presents either the specific download's active dialog / completed viewer, or
  /// the unified Downloads sheet when multiple transfers exist or [downloadId] is empty.
  Future<void> openExternalSurface(
    BuildContext context, {
    String? downloadId,
  }) async {
    if (!context.mounted) return;
    if (downloadId != null && downloadId.isNotEmpty) {
      final idx = state.indexWhere((e) => e.id == downloadId);
      if (idx >= 0) {
        final entry = state[idx];
        if (entry.isActive && _reopenCallbacks.containsKey(entry.id)) {
          reopenDialog(entry.id);
          return;
        }
        if (entry.canOpen) {
          await openCompleted(context, entry.id);
          return;
        }
      }
    }
    await openFromHeader(context);
  }

  /// Opens either the active single-task dialog or the unified Downloads sheet.
  Future<void> openFromHeader(BuildContext context) async {
    final saves = ref.read(linkSaveControllerProvider);
    if (state.length == 1 &&
        state.single.isActive &&
        saves.isEmpty &&
        _reopenCallbacks.containsKey(state.single.id)) {
      reopenDialog(state.single.id);
      return;
    }
    if (_downloadsSheetOpen || !context.mounted) return;
    _downloadsSheetOpen = true;
    try {
      await showDovoSheet<void>(
        context,
        title: 'Downloads',
        builder: (ctx) => const _BackgroundDownloadsSheet(),
      );
    } finally {
      _downloadsSheetOpen = false;
    }
  }
}

/// True whenever any download (Open link or Save to Dovo) is active or ready to open.
final hasHeaderDownloadsProvider = Provider<bool>((ref) {
  final bg = ref.watch(backgroundDownloadsProvider);
  final saves = ref.watch(linkSaveControllerProvider);
  return bg.isNotEmpty || saves.isNotEmpty;
});

/// Opens either the active single-task dialog or the unified Downloads sheet
/// showing Open-link downloads and Save-to-Dovo transfers with Cancel & Open.
Future<void> openDownloadsFromHeader(BuildContext context, WidgetRef ref) =>
    ref.read(backgroundDownloadsProvider.notifier).openFromHeader(context);

class _BackgroundDownloadsSheet extends ConsumerWidget {
  const _BackgroundDownloadsSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bgEntries = ref.watch(backgroundDownloadsProvider);
    final saveState = ref.watch(linkSaveControllerProvider);
    final hasFinished = bgEntries.any((e) => !e.isActive);

    if (bgEntries.isEmpty && saveState.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Text(
          'No active downloads.',
          style: DovoTextStyles.bodySecondary,
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final entry in bgEntries) ...[
          _DownloadRow(
            title: entry.title,
            fraction: entry.fraction,
            subtitle: switch (entry.status) {
              BackgroundDownloadStatus.downloading => entry.totalBytes == null
                  ? formatFileSize(entry.receivedBytes)
                  : '${formatFileSize(entry.receivedBytes)} of ${formatFileSize(entry.totalBytes!)}',
              BackgroundDownloadStatus.completed => 'Ready to open',
              BackgroundDownloadStatus.failed => entry.failureMessage ?? 'Download failed',
              BackgroundDownloadStatus.cancelled => 'Cancelled',
            },
            isActive: entry.isActive,
            canOpen: entry.canOpen,
            onCancel: entry.isActive
                ? () => ref.read(backgroundDownloadsProvider.notifier).cancel(entry.id)
                : null,
            onOpen: entry.canOpen
                ? () {
                    final nav = Navigator.of(context, rootNavigator: true);
                    Navigator.of(context).pop();
                    unawaited(
                      ref.read(backgroundDownloadsProvider.notifier).openCompleted(
                            nav.context,
                            entry.id,
                          ),
                    );
                  }
                : null,
            onDismiss: !entry.isActive
                ? () => ref.read(backgroundDownloadsProvider.notifier).dismiss(entry.id)
                : null,
          ),
          const SizedBox(height: DovoSpacing.md),
        ],
        for (final save in saveState.values) ...[
          _DownloadRow(
            title: 'Saving video to Dovo',
            fraction: save.totalBytes != null && save.totalBytes! > 0
                ? (save.receivedBytes / save.totalBytes!).clamp(0.0, 1.0)
                : null,
            subtitle: save.totalBytes == null
                ? formatFileSize(save.receivedBytes)
                : '${formatFileSize(save.receivedBytes)} of ${formatFileSize(save.totalBytes!)}',
            isActive: true,
            canOpen: false,
            onCancel: () =>
                unawaited(ref.read(linkSaveControllerProvider.notifier).cancel(save.id)),
          ),
          const SizedBox(height: DovoSpacing.md),
        ],
        if (hasFinished)
          DovoButton.ghost(
            label: 'Clear finished',
            onPressed: () =>
                ref.read(backgroundDownloadsProvider.notifier).clearFinished(),
          ),
      ],
    );
  }
}

class _DownloadRow extends StatelessWidget {
  const _DownloadRow({
    required this.title,
    required this.fraction,
    required this.subtitle,
    required this.isActive,
    required this.canOpen,
    this.onCancel,
    this.onOpen,
    this.onDismiss,
  });

  final String title;
  final double? fraction;
  final String subtitle;
  final bool isActive;
  final bool canOpen;
  final VoidCallback? onCancel;
  final VoidCallback? onOpen;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(DovoSpacing.md),
      decoration: BoxDecoration(
        color: DovoColors.surfaceElevated,
        borderRadius: DovoRadius.controlAll,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const DovoIcon(DovoIcons.download, size: 18, color: DovoColors.primaryLight),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: DovoTextStyles.body,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (onCancel != null)
                DovoButton.ghost(
                  label: 'Cancel',
                  size: DovoButtonSize.sm,
                  onPressed: onCancel,
                )
              else if (onOpen != null)
                DovoButton.primary(
                  label: 'Open',
                  size: DovoButtonSize.sm,
                  onPressed: onOpen,
                )
              else if (onDismiss != null)
                DovoButton.ghost(
                  label: 'Dismiss',
                  size: DovoButtonSize.sm,
                  onPressed: onDismiss,
                ),
            ],
          ),
          if (isActive) ...[
            const SizedBox(height: DovoSpacing.sm),
            DovoProgressBar(value: fraction),
          ],
          const SizedBox(height: DovoSpacing.xs),
          Text(subtitle, style: DovoTextStyles.footnote),
        ],
      ),
    );
  }
}
