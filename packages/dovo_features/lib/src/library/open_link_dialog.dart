import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

/// Asks for a link of any kind (a video, a stream, a photo or a document); resolves to the parsed
/// ref ([MediaUrl.tryParseLink]), or null when cancelled. `openAnyLink` opens it.
Future<MediaRef?> showDovoOpenLinkDialog(BuildContext context) => showDovoDialog<MediaRef>(
      context,
      builder: (context) => const _DovoOpenLinkDialog(
        title: 'Open link',
        message: 'Paste the address of a video, stream, photo or document: HTTP(S), HLS, DASH, RTSP, RTMP and more.',
        hint: 'https://example.com/file',
        confirmLabel: 'Open',
        confirmIcon: DovoIcons.openExternal,
        anyKind: true,
      ),
    );

/// Asks for a stream or video link to add to a video playlist; resolves to the parsed playable ref
/// ([MediaUrl.tryParse]), or null when cancelled.
Future<MediaRef?> showDovoAddLinkDialog(BuildContext context) => showDovoDialog<MediaRef>(
      context,
      builder: (context) => const _DovoOpenLinkDialog(
        title: 'Add link',
        message: 'Paste the address of a video or live stream: HTTP(S), HLS, DASH, RTSP, RTMP and more.',
        hint: 'https://example.com/video.mp4',
        confirmLabel: 'Add',
        confirmIcon: DovoIcons.add,
        anyKind: false,
      ),
    );

class _DovoOpenLinkDialog extends StatefulWidget {
  const _DovoOpenLinkDialog({
    required this.title,
    required this.message,
    required this.hint,
    required this.confirmLabel,
    required this.confirmIcon,
    required this.anyKind,
  });

  final String title;
  final String message;
  final String hint;
  final String confirmLabel;
  final IconData confirmIcon;

  /// Any link ([MediaUrl.tryParseLink]) rather than a playable one ([MediaUrl.tryParse]).
  final bool anyKind;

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

  String? _validate(String text) => widget.anyKind ? MediaUrl.linkValidationError(text) : MediaUrl.validationError(text);

  MediaRef? _parse(String text) => widget.anyKind ? MediaUrl.tryParseLink(text) : MediaUrl.tryParse(text);

  void _onChanged(String _) {
    if (!_attempted) return;
    setState(() => _error = _validate(_controller.text));
  }

  void _submit() {
    final error = _validate(_controller.text);
    final media = error == null ? _parse(_controller.text) : null;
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
      message: widget.message,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DovoTextField(
            controller: _controller,
            hint: widget.hint,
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
