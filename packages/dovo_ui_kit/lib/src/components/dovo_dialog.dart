import 'package:material_ui/material_ui.dart';

import '../foundation/dovo_internal.dart';
import '../icons/dovo_icon.dart';
import '../theme/dovo_depth.dart';
import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_button.dart';
import 'dovo_button_bar.dart';
import 'dovo_surface.dart';
import 'dovo_text_field.dart';

/// The dialog is its own route: read providers inside [builder] with Consumer/ref.watch so it stays live.
Future<T?> showDovoDialog<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  bool useRootNavigator = true,
}) {
  final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
  return navigator.push<T>(
    _DovoDialogRoute<T>(
      builder: builder,
      dismissible: barrierDismissible,
      capturedThemes: InheritedTheme.capture(from: context, to: navigator.context),
    ),
  );
}

class _DovoDialogRoute<T> extends PopupRoute<T> {
  _DovoDialogRoute({
    required this.builder,
    required this.dismissible,
    required this.capturedThemes,
  });

  final WidgetBuilder builder;
  final bool dismissible;
  final CapturedThemes capturedThemes;

  CurvedAnimation? _curved;

  @override
  Color? get barrierColor => DovoColors.scrim;

  @override
  bool get barrierDismissible => dismissible;

  @override
  String? get barrierLabel => 'Dismiss';

  @override
  Duration get transitionDuration => DovoMotion.normal;

  @override
  Duration get reverseTransitionDuration => DovoMotion.fast;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) {
    return capturedThemes.wrap(_DovoDialogFrame(child: Builder(builder: builder)));
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final curved = _curved ??= CurvedAnimation(
      parent: animation,
      curve: DovoMotion.curve,
      reverseCurve: Curves.easeInCubic,
    );
    return FadeTransition(
      opacity: curved,
      child: ScaleTransition(
        scale: Tween<double>(begin: 0.94, end: 1).animate(curved),
        child: child,
      ),
    );
  }

  @override
  void dispose() {
    _curved?.dispose();
    super.dispose();
  }
}

class _DovoDialogFrame extends StatelessWidget {
  const _DovoDialogFrame({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return dovoOverlayScope(
      context,
      SafeArea(
        child: AnimatedPadding(
          duration: DovoMotion.fast,
          curve: DovoMotion.curve,
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom) +
              const EdgeInsets.all(DovoSpacing.xl),
          child: MediaQuery.removeViewInsets(
            context: context,
            removeBottom: true,
            child: Center(child: child),
          ),
        ),
      ),
    );
  }
}

class DovoDialog extends StatelessWidget {
  const DovoDialog({
    super.key,
    this.icon,
    this.iconColor = DovoColors.primaryLight,
    this.title,
    this.message,
    this.content,
    this.actions = const [],
    this.maxWidth = 420,
  });

  final IconData? icon;

  final Color iconColor;
  final String? title;
  final String? message;
  final Widget? content;

  /// Cancel first, primary last; laid out by [DovoButtonBar].
  final List<Widget> actions;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final body = <Widget>[
      if (icon != null) ...[
        Container(
          width: 44,
          height: 44,
          alignment: Alignment.center,
          // Neutral icon tile (§7); the icon carries any status colour.
          decoration: DovoDepth.iconTile(borderRadius: DovoRadius.controlAll),
          child: DovoIcon(icon, size: 22, color: iconColor),
        ),
        const SizedBox(height: 14),
      ],
      if (title != null)
        Semantics(
          header: true,
          child: Text(title!, style: DovoTextStyles.sheetTitle),
        ),
      if (message != null) ...[
        if (title != null) const SizedBox(height: 6),
        Text(message!, style: DovoTextStyles.subhead),
      ],
      if (content != null) ...[
        if (title != null || message != null) const SizedBox(height: 16),
        content!,
      ],
    ];

    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: DovoSurface(
        color: DovoColors.surface,
        borderRadius: DovoRadius.sheetAll,
        shadow: DovoShadow.soft,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(20, 20, 20, actions.isEmpty ? 20 : 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: body,
                ),
              ),
            ),
            if (actions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: DovoButtonBar(children: actions),
              ),
          ],
        ),
      ),
    );
  }
}

Future<bool> showDovoConfirm(
  BuildContext context, {
  required String title,
  String? message,
  String confirmLabel = 'Confirm',
  String cancelLabel = 'Cancel',
  bool destructive = false,
  IconData? icon,
}) async {
  final result = await showDovoDialog<bool>(
    context,
    builder: (context) => DovoDialog(
      icon: icon,
      iconColor: destructive ? DovoColors.destructive : DovoColors.primaryLight,
      title: title,
      message: message,
      actions: [
        DovoButton.secondary(
          label: cancelLabel,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        DovoButton(
          label: confirmLabel,
          variant: destructive ? DovoButtonVariant.destructive : DovoButtonVariant.primary,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    ),
  );
  return result ?? false;
}

/// Resolves to the trimmed (and [validator]-approved) text, or null when cancelled.
Future<String?> showDovoPrompt(
  BuildContext context, {
  required String title,
  String? message,
  String? hint,
  String? initialValue,
  String confirmLabel = 'Save',
  String cancelLabel = 'Cancel',
  String? Function(String value)? validator,
  TextInputType keyboardType = TextInputType.text,
  IconData? prefixIcon,
}) {
  return showDovoDialog<String>(
    context,
    builder: (context) => _DovoPromptDialog(
      title: title,
      message: message,
      hint: hint,
      initialValue: initialValue,
      confirmLabel: confirmLabel,
      cancelLabel: cancelLabel,
      validator: validator,
      keyboardType: keyboardType,
      prefixIcon: prefixIcon,
    ),
  );
}

class _DovoPromptDialog extends StatefulWidget {
  const _DovoPromptDialog({
    required this.title,
    required this.message,
    required this.hint,
    required this.initialValue,
    required this.confirmLabel,
    required this.cancelLabel,
    required this.validator,
    required this.keyboardType,
    required this.prefixIcon,
  });

  final String title;
  final String? message;
  final String? hint;
  final String? initialValue;
  final String confirmLabel;
  final String cancelLabel;
  final String? Function(String value)? validator;
  final TextInputType keyboardType;
  final IconData? prefixIcon;

  @override
  State<_DovoPromptDialog> createState() => _DovoPromptDialogState();
}

class _DovoPromptDialogState extends State<_DovoPromptDialog> {
  late final TextEditingController _controller = TextEditingController(text: widget.initialValue)
    ..selection = TextSelection(baseOffset: 0, extentOffset: widget.initialValue?.length ?? 0);
  String? _error;
  bool _attempted = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String _) {
    if (!_attempted) return;
    setState(() => _error = widget.validator?.call(_controller.text.trim()));
  }

  void _submit() {
    final value = _controller.text.trim();
    final error = widget.validator?.call(value);
    if (error != null) {
      setState(() {
        _attempted = true;
        _error = error;
      });
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    return DovoDialog(
      title: widget.title,
      message: widget.message,
      content: DovoTextField(
        controller: _controller,
        hint: widget.hint,
        prefixIcon: widget.prefixIcon,
        errorText: _error,
        autofocus: true,
        keyboardType: widget.keyboardType,
        textInputAction: TextInputAction.done,
        onChanged: _onChanged,
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        DovoButton.secondary(
          label: widget.cancelLabel,
          onPressed: () => Navigator.of(context).pop(),
        ),
        DovoButton.primary(label: widget.confirmLabel, onPressed: _submit),
      ],
    );
  }
}
