import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'player_controller.dart';
import 'queue_controller.dart';

/// Opens the full-screen player UI from anywhere inside the app tree.
/// The app root overrides this with its router navigation (`/player`).
final dovoOpenPlayerProvider = Provider<VoidCallback?>((ref) => null);

final playbackEngineProvider = Provider<PlaybackEngine>((ref) {
  throw UnimplementedError('playbackEngineProvider must be overridden with a concrete engine');
});

final sessionRepositoryProvider = Provider<SessionRepository>((ref) {
  throw UnimplementedError('sessionRepositoryProvider must be initialized');
});

final libraryRepositoryProvider = Provider<LibraryRepository>((ref) {
  throw UnimplementedError('libraryRepositoryProvider must be initialized');
});

final playerControllerProvider = NotifierProvider<PlayerController, PlayerState>(
  PlayerController.new,
);

final queueControllerProvider = NotifierProvider<QueueController, QueueState>(
  QueueController.new,
);

/// How far, in seconds, a double tap on the left or right of the video seeks.
final doubleTapSeekProvider = NotifierProvider<DoubleTapSeekController, int>(
  DoubleTapSeekController.new,
);

class DoubleTapSeekController extends Notifier<int> {
  DoubleTapSeekController([this._overrideSessionRepo]);

  final SessionRepository? _overrideSessionRepo;
  late final SessionRepository _sessionRepo = _overrideSessionRepo ?? ref.watch(sessionRepositoryProvider);

  @override
  int build() => _sessionRepo.getDoubleTapSeekSeconds();

  Future<void> set(int seconds) async {
    if (seconds <= 0 || seconds == state) return;
    state = seconds;
    await _sessionRepo.saveDoubleTapSeekSeconds(seconds);
  }
}
