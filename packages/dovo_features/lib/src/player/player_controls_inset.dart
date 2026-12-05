import 'package:flutter/widgets.dart';

/// How many points of the player's bottom its controls cover while they show (0 while they are
/// hidden, locked or gone). The subtitles move up out from under them: the native engine's on iOS
/// (through the video surface) and the ones the player draws itself. The player screen owns the
/// notifier; the controls overlay writes it.
class PlayerControlsInset extends InheritedNotifier<ValueNotifier<double>> {
  const PlayerControlsInset({super.key, required ValueNotifier<double> super.notifier, required super.child});

  /// The inset where [context] is (0 outside a player screen); [context] rebuilds when it changes.
  static double of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PlayerControlsInset>()?.notifier?.value ?? 0;

  /// The notifier the controls overlay writes (null outside a player screen); no dependency.
  static ValueNotifier<double>? notifierOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PlayerControlsInset>()?.notifier;
}
