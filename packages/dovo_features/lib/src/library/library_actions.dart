import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../controllers/providers.dart';
import 'library_providers.dart';
import 'media_picker.dart';

/// Replaces the queue with [items] and starts playing. [shuffle] starts at a random item and
/// shuffles the rest, keeping the original order to restore when shuffle is turned off.
void dovoPlayItems(WidgetRef ref, List<MediaRef> items, {int startIndex = 0, bool shuffle = false}) {
  if (items.isEmpty) return;
  final queue = ref.read(queueControllerProvider.notifier);
  final start = shuffle ? math.Random().nextInt(items.length) : startIndex;
  queue.playFrom(items, startIndex: start).catchError((Object e) {
    debugPrint('[Library] playFrom failed: $e');
  });
  if (shuffle) queue.setShuffle(true);
}

String dovoErrorMessage(Object error) => switch (error) {
      MediaPickerException(:final message) => message,
      VideoPlaylistException(:final message) => message,
      _ => 'Something went wrong. Please try again.',
    };

void showDovoError(BuildContext context, Object error) {
  if (error is! MediaPickerException && error is! VideoPlaylistException) debugPrint('[Library] $error');
  DovoToast.show(context, dovoErrorMessage(error), kind: DovoToastKind.error, icon: DovoIcons.error);
}

void showDovoSuccess(BuildContext context, String message) {
  DovoToast.show(context, message, kind: DovoToastKind.success, icon: DovoIcons.checkCircle);
}

/// Asks for a name and creates the video playlist; returns its stored name, or null when cancelled.
Future<String?> promptNewVideoPlaylist(BuildContext context, WidgetRef ref) async {
  final library = ref.read(libraryControllerProvider.notifier);
  final name = await showDovoPrompt(
    context,
    title: 'New video playlist',
    hint: 'Video playlist name',
    confirmLabel: 'Create',
    prefixIcon: DovoIcons.videoPlaylist,
    validator: (value) => library.validateVideoPlaylistName(value),
  );
  if (name == null) return null;
  try {
    return await library.createVideoPlaylist(name);
  } on VideoPlaylistException catch (e) {
    if (context.mounted) showDovoError(context, e);
    return null;
  }
}

/// Returns the new name, or null when cancelled or unchanged.
Future<String?> promptRenameVideoPlaylist(BuildContext context, WidgetRef ref, String name) async {
  final library = ref.read(libraryControllerProvider.notifier);
  final newName = await showDovoPrompt(
    context,
    title: 'Rename video playlist',
    initialValue: name,
    hint: 'Video playlist name',
    confirmLabel: 'Rename',
    prefixIcon: DovoIcons.videoPlaylist,
    validator: (value) => library.validateVideoPlaylistName(value, renaming: name),
  );
  if (newName == null || newName == name) return null;
  try {
    return await library.renameVideoPlaylist(name, newName);
  } on VideoPlaylistException catch (e) {
    if (context.mounted) showDovoError(context, e);
    return null;
  }
}

/// Asks before deleting a video playlist; deleting never touches its videos.
Future<bool> confirmDeleteVideoPlaylist(BuildContext context, String name) {
  return showDovoConfirm(
    context,
    title: 'Delete video playlist',
    message: '"$name" will be deleted. The videos stay on disk.',
    confirmLabel: 'Delete',
    destructive: true,
    icon: DovoIcons.delete,
  );
}

/// Adds [items] to [videoVideoPlaylist] and reports the result as a toast.
Future<void> addToVideoPlaylistWithFeedback(
  BuildContext context,
  WidgetRef ref,
  String videoPlaylist,
  List<MediaRef> items,
) async {
  try {
    final added = await ref.read(libraryControllerProvider.notifier).addToVideoPlaylist(videoPlaylist, items);
    if (!context.mounted) return;
    if (added == 0) {
      DovoToast.show(
        context,
        items.length == 1 ? 'Already in $videoPlaylist' : 'These videos are already in $videoPlaylist',
        icon: DovoIcons.info,
      );
    } else {
      showDovoSuccess(
        context,
        items.length == 1 ? 'Added to $videoPlaylist' : 'Added ${added == 1 ? '1 video' : '$added videos'} to $videoPlaylist',
      );
    }
  } on VideoPlaylistException catch (e) {
    if (context.mounted) showDovoError(context, e);
  }
}
