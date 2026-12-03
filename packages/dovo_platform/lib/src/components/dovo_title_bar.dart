import 'dart:io';

import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoIcon, DovoIcons;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../platform_bridge.dart';

// dovo_platform does not depend on the design system, so its colors mirror the Dovo tokens.
const Color _background = Color(0xFF07080C);
const Color _hairline = Color(0x14FFFFFF);
const Color _textSecondary = Color(0xFFA0A6BC);
const Color _primary = Color(0xFF5E60EE);
const Color _primaryLight = Color(0xFF818CF8);

class DovoTitleBar extends StatelessWidget {
  static const double height = 38;

  /// Hidden, along with the app mark, when null (e.g. while the player is locked).
  final String? title;
  final Widget? trailing;
  final bool isAlwaysOnTop;
  final VoidCallback? onToggleAlwaysOnTop;

  const DovoTitleBar({
    super.key,
    this.title,
    this.trailing,
    this.isAlwaysOnTop = false,
    this.onToggleAlwaysOnTop,
  });

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || (!Platform.isMacOS && !Platform.isWindows && !Platform.isLinux)) {
      return const SizedBox.shrink();
    }

    final isMac = Platform.isMacOS;
    final title = this.title;

    return Container(
      height: height,
      padding: EdgeInsets.only(left: isMac ? 78 : 12, right: 8),
      decoration: const BoxDecoration(
        color: _background,
        border: Border(bottom: BorderSide(color: _hairline, width: 0.8)),
      ),
      child: Stack(
        children: [
          const Positioned.fill(
            child: _DovoDragToMoveArea(
              child: SizedBox.expand(),
            ),
          ),
          Row(
            children: [
              if (!isMac && title != null)
                const Padding(
                  padding: EdgeInsets.only(right: 8),
                  child: DovoIcon(DovoIcons.play, color: _primary, size: 18),
                ),
              Expanded(
                child: title == null
                    ? const SizedBox.shrink()
                    : IgnorePointer(
                        child: Text(
                          title,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: _textSecondary,
                          ),
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
              ),
              if (onToggleAlwaysOnTop != null)
                _TitleBarButton(
                  icon: isAlwaysOnTop ? DovoIcons.pinFilled : DovoIcons.pin,
                  color: isAlwaysOnTop ? _primaryLight : _textSecondary,
                  tooltip: isAlwaysOnTop ? 'Unpin window (T)' : 'Pin window on top (T)',
                  onPressed: onToggleAlwaysOnTop!,
                ),
              if (trailing != null) trailing!,
              if (Platform.isWindows || Platform.isLinux) ...[
                const SizedBox(width: 4),
                _TitleBarButton(
                  icon: DovoIcons.windowMinimize,
                  tooltip: 'Minimize',
                  onPressed: PlatformBridge.minimizeWindow,
                ),
                _TitleBarButton(
                  icon: DovoIcons.windowMaximize,
                  tooltip: 'Maximize',
                  onPressed: () async {
                    if (await PlatformBridge.isWindowMaximized()) {
                      await PlatformBridge.unmaximizeWindow();
                    } else {
                      await PlatformBridge.maximizeWindow();
                    }
                  },
                ),
                _TitleBarButton(
                  icon: DovoIcons.close,
                  tooltip: 'Close',
                  onPressed: PlatformBridge.closeWindow,
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _DovoDragToMoveArea extends StatelessWidget {
  const _DovoDragToMoveArea({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        if (event.buttons == kPrimaryMouseButton) {
          PlatformBridge.startWindowDrag();
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onDoubleTap: () async {
          if (Platform.isWindows || Platform.isLinux) {
            if (await PlatformBridge.isWindowMaximized()) {
              await PlatformBridge.unmaximizeWindow();
            } else {
              await PlatformBridge.maximizeWindow();
            }
          }
        },
        child: child,
      ),
    );
  }
}

/// Small circular icon button. Owner rule: no hover or press effect (no tint, no ripple); the
/// tooltip and the click cursor stay.
class _TitleBarButton extends StatelessWidget {
  const _TitleBarButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.color = _textSecondary,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onPressed,
            child: SizedBox(
              width: 34,
              height: DovoTitleBar.height,
              child: Center(
                child: SizedBox(
                  width: 28,
                  height: 28,
                  child: DovoIcon(icon, size: 16, color: color),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
