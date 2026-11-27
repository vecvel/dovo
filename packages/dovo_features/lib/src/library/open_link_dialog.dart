import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

/// Asks for a stream or video link; resolves to the parsed remote ref, or null when cancelled.
Future<MediaRef?> showDovoOpenLinkDialog(
  BuildContext context, {
  String title = 'Open link',
  String confirmLabel = 'Play',
  IconData confirmIcon = DovoIcons.play,
}) {
  return showDovoDialog<MediaRef>(
    context,
    builder: (context) => _DovoOpenLinkDialog(
      title: title,
      confirmLabel: confirmLabel,
      confirmIcon: confirmIcon,
    ),
  );
}

class _DovoOpenLinkDialog extends StatefulWidget {
  const _DovoOpenLinkDialog({
    required this.title,
    required this.confirmLabel,
    required this.confirmIcon,
  });

  final String title;
  final String confirmLabel;
  final IconData confirmIcon;

  @override
  State<_DovoOpenLinkDialog> createState() => _DovoOpenLinkDialogState();
}

class _DovoOpenLinkDialogState extends State<_DovoOpenLinkDialog> {
  final _controller = TextEditingController();
  String? _error;
  bool _attempted = false;

  /// Whether the clipboard holds text (Paste is off when it doesn't).
  bool _canPaste = false;

  @override
  void initState() {
    super.initState();
    Clipboard.hasStrings().then((has) {
      if (mounted) setState(() => _canPaste = has);
    }, onError: (Object _) {});
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String _) {
    if (!_attempted) return;
    setState(() => _error = MediaUrl.validationError(_controller.text));
  }

  void _submit() {
    final error = MediaUrl.validationError(_controller.text);
    final media = error == null ? MediaUrl.tryParse(_controller.text) : null;
    if (media == null) {
      setState(() {
        _attempted = true;
        _error = error ?? 'Enter a valid link.';
      });
      return;
    }
    Navigator.of(context).pop(media);
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) return setState(() => _canPaste = false);
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _onChanged(text);
  }

  @override
  Widget build(BuildContext context) {
    return DovoDialog(
      icon: DovoIcons.link,
      title: widget.title,
      message: 'Paste the address of a video or live stream: HTTP(S), HLS, DASH, RTSP, RTMP and more.',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DovoTextField(
            controller: _controller,
            hint: 'https://example.com/video.mp4',
            prefixIcon: DovoIcons.link,
            errorText: _error,
            autofocus: true,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            onChanged: _onChanged,
            onSubmitted: (_) => _submit(),
            semanticLabel: 'Link',
          ),
          // The dialog keeps 16 under its content before the actions: the same above the Paste
          // button, so its padding is even on both sides.
          const SizedBox(height: DovoSpacing.lg),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: DovoButton.ghost(
              label: 'Paste',
              icon: DovoIcons.paste,
              size: DovoButtonSize.sm,
              onPressed: _canPaste ? _paste : null,
            ),
          ),
        ],
      ),
      actions: [
        DovoButton.secondary(label: 'Cancel', onPressed: () => Navigator.of(context).pop()),
        DovoButton.primary(label: widget.confirmLabel, icon: widget.confirmIcon, onPressed: _submit),
      ],
    );
  }
}
