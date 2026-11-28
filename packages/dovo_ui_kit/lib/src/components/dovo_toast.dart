import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_bottom_chrome.dart';
import 'dovo_button.dart';
import 'dovo_surface.dart';
import '../icons/dovo_icon.dart';
import '../icons/dovo_icons.dart';

enum DovoToastKind { info, success, error }

abstract final class DovoToast {
  static OverlayEntry? _current;

  /// Replaces any visible toast; tapping dismisses it.
  ///
  /// [bottomOffset] is the gap above the bottom safe area, e.g. to clear a control bar.
  /// When [topOffset] is set the toast sits that far below the top safe area instead.
  /// With [messageListenable] the text follows its value while the toast shows (a progress
  /// toast: "Saving… 42 %"); [message] is the text until then and for semantics.
  static void show(
    BuildContext context,
    String message, {
    IconData? icon,
    DovoToastKind kind = DovoToastKind.info,
    Duration duration = const Duration(milliseconds: 2400),
    double bottomOffset = 24,
    double? topOffset,
    String? actionLabel,
    VoidCallback? onAction,
    ValueListenable<String>? messageListenable,
  }) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    dismiss();
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (context) => _DovoToastView(
        message: message,
        icon: icon,
        kind: kind,
        duration: duration,
        bottomOffset: bottomOffset,
        topOffset: topOffset,
        actionLabel: actionLabel,
        onAction: onAction,
        messageListenable: messageListenable,
        onDone: () {
          if (_current == entry) dismiss();
        },
        onDisposed: () {
          if (_current == entry) _current = null;
        },
      ),
    );
    _current = entry;
    overlay.insert(entry);
  }

  static void dismiss() {
    final entry = _current;
    _current = null;
    if (entry == null) return;
    entry
      ..remove()
      ..dispose();
  }
}

class _DovoToastView extends StatefulWidget {
  const _DovoToastView({
    required this.message,
    required this.icon,
    required this.kind,
    required this.duration,
    required this.bottomOffset,
    required this.topOffset,
    required this.onDone,
    required this.onDisposed,
    this.actionLabel,
    this.onAction,
    this.messageListenable,
  });

  /// The live text, when it changes while the toast shows.
  final ValueListenable<String>? messageListenable;

  /// Optional `primaryLight` text action ("Undo"); tapping it runs [onAction] and dismisses.
  final String? actionLabel;
  final VoidCallback? onAction;

  final String message;
  final IconData? icon;
  final DovoToastKind kind;
  final Duration duration;
  final double bottomOffset;
  final double? topOffset;
  final VoidCallback onDone;

  /// Fires when the host overlay goes away before the toast finished.
  final VoidCallback onDisposed;

  @override
  State<_DovoToastView> createState() => _DovoToastViewState();
}

class _DovoToastViewState extends State<_DovoToastView> with SingleTickerProviderStateMixin {
  static const Duration _transition = DovoMotion.normal;

  late final AnimationController _controller;
  late final Animation<double> _visibility;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: _transition * 2 + widget.duration)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed) widget.onDone();
      })
      ..forward();
    _visibility = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween(begin: 0.0, end: 1.0).chain(CurveTween(curve: DovoMotion.curve)),
        weight: _weight(_transition),
      ),
      TweenSequenceItem(tween: ConstantTween(1.0), weight: _weight(widget.duration)),
      TweenSequenceItem(
        tween: Tween(begin: 1.0, end: 0.0).chain(CurveTween(curve: Curves.easeInCubic)),
        weight: _weight(_transition),
      ),
    ]).animate(_controller);
  }

  double _weight(Duration d) => d.inMilliseconds.toDouble().clamp(1, double.infinity);

  @override
  void dispose() {
    widget.onDisposed();
    _controller.dispose();
    super.dispose();
  }

  void _dismissNow() {
    final total = _controller.duration!.inMilliseconds;
    final fadeOutStart = (total - _transition.inMilliseconds) / total;
    // Setting the value stops the controller, so it runs on from there to the fade-out's end (a
    // tapped action used to leave the toast frozen on screen).
    if (_controller.value < fadeOutStart) _controller.value = fadeOutStart;
    unawaited(_controller.forward());
  }

  Widget _text(String message) => Text(
        message,
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w500,
          height: 1.3,
          color: DovoColors.textPrimary,
        ),
      );

  Widget _message() {
    final live = widget.messageListenable;
    if (live == null) return _text(widget.message);
    return ValueListenableBuilder<String>(valueListenable: live, builder: (context, value, _) => _text(value));
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    // §8: a status mark (§2.3 allows a dot or an icon plus words), the message and an optional
    // primaryLight action. Errors are orange; info is neutral.
    final (IconData defaultIcon, Color accent) = switch (widget.kind) {
      DovoToastKind.info => (DovoIcons.info, DovoColors.textSecondary),
      DovoToastKind.success => (DovoIcons.checkCircle, DovoColors.success),
      DovoToastKind.error => (DovoIcons.error, DovoColors.error),
    };
    // With the keyboard up the band above it belongs to the focused field and a dialog's
    // buttons, so the toast moves to the top.
    final keyboardUp = media.viewInsets.bottom > 0;
    final topOffset = widget.topOffset ?? (keyboardUp ? 16.0 : null);
    final top = topOffset == null ? null : media.padding.top + topOffset;
    // Never over a bottom bar on screen (the tab bar, the selection bar): above it by the gap.
    final chrome = DovoBottomChrome.visibleHeight();
    final bottom = chrome > 0
        ? chrome + math.min(widget.bottomOffset, DovoSpacing.md)
        : media.padding.bottom + widget.bottomOffset;
    final slide = top == null ? 16.0 : -16.0;

    return Positioned(
      left: media.padding.left + 16,
      right: media.padding.right + 16,
      top: top,
      bottom: top == null ? bottom : null,
      child: dovoOverlayScope(
        context,
        Center(
          child: AnimatedBuilder(
            animation: _visibility,
            builder: (context, child) => Opacity(
              opacity: _visibility.value,
              child: Transform.translate(offset: Offset(0, (1 - _visibility.value) * slide), child: child),
            ),
            child: Semantics(
              liveRegion: true,
              container: true,
              child: GestureDetector(
                onTap: _dismissNow,
                child: DovoSurface(
                  color: DovoColors.surfaceElevated,
                  borderRadius: DovoRadius.toastAll,
                  shadow: DovoShadow.card,
                  padding: EdgeInsets.only(left: 16, right: widget.actionLabel == null ? 16 : 4, top: 4, bottom: 4),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: DovoControlSizes.md),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        DovoIcon(widget.icon ?? defaultIcon, size: DovoIconSizes.md, color: accent),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: _message(),
                          ),
                        ),
                        if (widget.actionLabel != null) ...[
                          const SizedBox(width: 4),
                          DovoButton.text(
                            label: widget.actionLabel!,
                            size: DovoButtonSize.sm,
                            onPressed: () {
                              widget.onAction?.call();
                              _dismissNow();
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
