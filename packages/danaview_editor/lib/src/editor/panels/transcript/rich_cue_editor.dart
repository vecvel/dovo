// OWNER: AIS-17
// EXTENDED: AIS-18 (`fieldBuilder`: the style toolbar and ⌘B/⌘I/⌘U around the field)
//
// The rich cue editor (AI_STUDIO_PLAN §4.3 U11): one cue's text edited in place in the transcript.
//
// * An `EditableText` over a `RichCueController` (spans painted by the §4.1 display rules, the
//   composing region unstyled), in a field drawn like the kit's text field. No Material: the
//   selection gestures come from the widgets layer's `TextSelectionGestureDetectorBuilder`, the
//   handles are kit-coloured dots and the context menu is a kit surface with kit buttons (Cut, Copy,
//   Paste, Select all and Split here).
// * Every change that isn't an open IME composition is committed through [RichCueEditor.onCommit]
//   (the transcript sends a coalesced `SetCueText`, so typing within the session's window is one
//   history entry and the model remaps the spans). A blank text is never committed (a caption needs
//   text); the field says so.
// * Keys: Return inserts a line break (the platform's newline); ⌘/Ctrl+Return splits at the cursor
//   ([RichCueEditor.onSplit] with the grapheme index, AIS-05 `SplitCueAtGrapheme`); Backspace with
//   the cursor at the very start joins the cue with the previous one
//   ([RichCueEditor.onMergePrevious]; undoable, no confirmation).
// * When the cue changes underneath (undo, a split, a merge, another editor) the field reloads it;
//   after its own commit it only adopts the model's spans and keeps the cursor and the composing
//   region.

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../../app/strings/transcript_strings.dart';
import 'rich_cue_controller.dart';

/// The keys of the editor's parts (tests).
abstract final class RichCueEditorKeys {
  /// The editable text.
  static const ValueKey<String> field = ValueKey<String>('transcript.editor.field');

  /// Done.
  static const ValueKey<String> done = ValueKey<String>('transcript.editor.done');

  /// The blank-text message.
  static const ValueKey<String> error = ValueKey<String>('transcript.editor.error');

  /// The context menu.
  static const ValueKey<String> menu = ValueKey<String>('transcript.editor.menu');
}

/// Edits [cue]'s text in place (see the file header).
class RichCueEditor extends StatefulWidget {
  /// Creates the editor.
  const RichCueEditor({
    super.key,
    required this.cue,
    required this.onCommit,
    this.enabled = true,
    this.initialCursor,
    this.onSplit,
    this.onMergePrevious,
    this.onDone,
    this.marks = const [],
    this.autofocus = true,
    this.fieldBuilder,
  });

  /// The cue.
  final SubtitleCue cue;

  /// Whether the text can change.
  final bool enabled;

  /// Where the cursor starts (UTF-16; null: the end).
  final int? initialCursor;

  /// Sends the text to the model; true when it was applied.
  final bool Function(String text) onCommit;

  /// Splits the cue before grapheme `k` (0 < k < graphemes); null disables splitting.
  final ValueChanged<int>? onSplit;

  /// Joins the cue with the previous one; null when there is none.
  final VoidCallback? onMergePrevious;

  /// Leaves the editor.
  final VoidCallback? onDone;

  /// Find matches to tint (UTF-16 ranges of the cue's text).
  final List<TextRange> marks;

  /// Whether the field takes focus when it opens.
  final bool autofocus;

  /// Wraps the field (AIS-18: the style toolbar above it and its shortcuts), given the editor's
  /// controller; null shows the field alone.
  final Widget Function(BuildContext context, RichCueController controller, Widget field)? fieldBuilder;

  @override
  State<RichCueEditor> createState() => RichCueEditorState();
}

/// The state of [RichCueEditor] (public for tests: the controller and the focus node).
class RichCueEditorState extends State<RichCueEditor> implements TextSelectionGestureDetectorBuilderDelegate {
  late final RichCueController _controller = RichCueController(cue: widget.cue);
  late final FocusNode _focus = FocusNode(debugLabel: 'RichCueEditor', onKeyEvent: _onKey);
  final GlobalKey<EditableTextState> _editable = GlobalKey<EditableTextState>(debugLabel: 'RichCueEditor.text');
  late final TextSelectionGestureDetectorBuilder _gestures = TextSelectionGestureDetectorBuilder(delegate: this);
  final _KitHandles _handles = _KitHandles();

  /// The controller (tests).
  RichCueController get controller => _controller;

  /// The focus node (tests).
  FocusNode get focusNode => _focus;

  @override
  GlobalKey<EditableTextState> get editableTextKey => _editable;

  @override
  bool get forcePressEnabled => false;

  @override
  bool get selectionEnabled => true;

  @override
  void initState() {
    super.initState();
    final c = widget.cue.text;
    final at = (widget.initialCursor ?? c.length).clamp(0, c.length);
    _controller
      ..selection = TextSelection.collapsed(offset: at)
      ..marks = widget.marks
      ..addListener(_onChanged);
  }

  @override
  void didUpdateWidget(RichCueEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget;
    final cue = widget.cue;
    if (old.cue.id != cue.id) {
      _flush(old.cue);
      _controller.load(cue, cursor: widget.initialCursor);
    } else if (!identical(old.cue, cue)) {
      if (cue.text == _controller.lastCommitted) {
        _controller.adopt(cue);
      } else if (!_controller.isComposing) {
        _controller.load(cue, cursor: widget.initialCursor);
      }
    }
    if (!identical(old.marks, widget.marks)) _controller.marks = widget.marks;
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _flush(widget.cue);
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (!widget.enabled) return;
    final pending = _controller.pendingCommit;
    if (pending == null) return;
    if (widget.onCommit(pending)) _controller.markCommitted(pending);
  }

  /// Sends any uncommitted text (leaving, splitting, joining).
  void _flush(SubtitleCue cue) {
    if (!widget.enabled || cue.id != widget.cue.id) return;
    final pending = _controller.pendingCommit;
    if (pending != null && widget.onCommit(pending)) _controller.markCommitted(pending);
  }

  /// Whether a split at the cursor is possible now.
  bool get canSplit {
    if (widget.onSplit == null || !widget.enabled || _controller.isComposing) return false;
    final k = _controller.graphemeCursor;
    return k != null && k > 0 && k < _controller.graphemeCount;
  }

  /// Splits at the cursor (⌘/Ctrl+Return, the menu's Split here).
  void split() {
    if (!canSplit) {
      DanaviewToast.show(context, TranscriptStrings.splitNeedsCursor, icon: DanaviewIcons.info);
      return;
    }
    final k = _controller.graphemeCursor!;
    _flush(widget.cue);
    widget.onSplit!(k);
  }

  /// Joins with the previous cue (Backspace at the start).
  void mergePrevious() {
    final merge = widget.onMergePrevious;
    if (merge == null || !widget.enabled) return;
    _flush(widget.cue);
    merge();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    final command = keyboard.isMetaPressed || keyboard.isControlPressed;
    if ((key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) && command) {
      if (event is KeyDownEvent) split();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace && !command && !keyboard.isAltPressed) {
      final s = _controller.selection;
      if (s.isValid && s.isCollapsed && s.baseOffset == 0 && !_controller.isComposing && widget.onMergePrevious != null) {
        if (event is KeyDownEvent) mergePrevious();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  Widget _contextMenu(BuildContext context, EditableTextState state) {
    final items = <(String, VoidCallback)>[];
    for (final item in state.contextMenuButtonItems) {
      final onPressed = item.onPressed;
      if (onPressed == null) continue;
      final label = switch (item.type) {
        ContextMenuButtonType.cut => TranscriptStrings.cut,
        ContextMenuButtonType.copy => TranscriptStrings.copy,
        ContextMenuButtonType.paste => TranscriptStrings.paste,
        ContextMenuButtonType.selectAll => TranscriptStrings.selectAll,
        _ => item.label,
      };
      if (label == null || label.isEmpty) continue;
      items.add((label, onPressed));
    }
    if (canSplit) {
      items.add((
        TranscriptStrings.splitHere,
        () {
          state.hideToolbar();
          split();
        },
      ));
    }
    if (items.isEmpty) return const SizedBox.shrink();
    final anchors = state.contextMenuAnchors;
    return _KitTextMenu(anchors: anchors, items: items);
  }

  Widget _wrapField(Widget field) => widget.fieldBuilder?.call(context, _controller, field) ?? field;

  @override
  Widget build(BuildContext context) {
    final style = DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.textPrimary);
    final badges = cueStyleBadges(widget.cue);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _wrapField(ListenableBuilder(
          listenable: _focus,
          builder: (context, child) => DecoratedBox(
            decoration: ShapeDecoration(
              color: _focus.hasFocus ? DanaviewColors.fieldActive : DanaviewColors.surfaceElevated,
              shape: DanaviewDepth.shape(DanaviewRadius.controlAll),
            ),
            position: DecorationPosition.background,
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: const ShapeDecoration(
                shape: DanaviewDepthBorder(
                  borderRadius: DanaviewRadius.controlAll,
                  side: DanaviewBorders.hairline,
                  highlight: DanaviewColors.highlight,
                ),
              ),
              child: child,
            ),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: DanaviewSpacing.controlHeight),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              child: Semantics(
                key: RichCueEditorKeys.field,
                label: TranscriptStrings.editor,
                hint: TranscriptStrings.editorKeys,
                child: _gestures.buildGestureDetector(
                  behavior: HitTestBehavior.translucent,
                  child: EditableText(
                    key: _editable,
                    controller: _controller,
                    focusNode: _focus,
                    readOnly: !widget.enabled,
                    autofocus: widget.autofocus && widget.enabled,
                    style: style,
                    cursorColor: DanaviewColors.primary,
                    backgroundCursorColor: DanaviewColors.textMuted,
                    cursorRadius: const Radius.circular(2),
                    selectionColor: DanaviewColors.primaryTonal,
                    selectionControls: _handles,
                    contextMenuBuilder: _contextMenu,
                    rendererIgnoresPointer: true,
                    enableInteractiveSelection: true,
                    keyboardType: TextInputType.multiline,
                    textInputAction: TextInputAction.newline,
                    maxLines: null,
                    minLines: 1,
                    textCapitalization: TextCapitalization.sentences,
                  ),
                ),
              ),
            ),
          ),
        )),
        ListenableBuilder(
          listenable: _controller,
          builder: (context, _) {
            final blank = _controller.text.trim().isEmpty && !_controller.isComposing;
            if (!blank) return const SizedBox.shrink();
            return Padding(
              key: RichCueEditorKeys.error,
              padding: const EdgeInsets.only(top: DanaviewSpacing.xs, left: 4, right: 4),
              child: Text(
                TranscriptStrings.emptyText,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: DanaviewTextStyles.caption.copyWith(fontFamily: DanaviewFonts.family, color: DanaviewColors.errorLight),
              ),
            );
          },
        ),
        const SizedBox(height: DanaviewSpacing.xs),
        Row(
          children: [
            Expanded(
              child: badges.isEmpty
                  ? const SizedBox.shrink()
                  : ClipRect(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (final b in badges) ...[
                              DanaviewBadge(b, color: DanaviewColors.textSecondary, icon: DanaviewIcons.font),
                              const SizedBox(width: DanaviewSpacing.xs),
                            ],
                          ],
                        ),
                      ),
                    ),
            ),
            const SizedBox(width: DanaviewSpacing.sm),
            DanaviewButton.secondary(
              key: RichCueEditorKeys.done,
              label: TranscriptStrings.done,
              size: DanaviewButtonSize.sm,
              onPressed: widget.onDone,
            ),
          ],
        ),
      ],
    );
  }
}

/// Kit-coloured selection handles: a dot under each end of the selection (touch platforms).
class _KitHandles extends TextSelectionControls with TextSelectionHandleControls {
  static const double _size = 22;
  static const double _dot = 12;

  @override
  Widget buildHandle(BuildContext context, TextSelectionHandleType type, double textLineHeight, [VoidCallback? onTap]) {
    if (type == TextSelectionHandleType.collapsed) return const SizedBox(width: _size, height: _size);
    return const SizedBox(
      width: _size,
      height: _size,
      child: Center(
        child: DecoratedBox(
          decoration: BoxDecoration(color: DanaviewColors.primary, shape: BoxShape.circle),
          child: SizedBox(width: _dot, height: _dot),
        ),
      ),
    );
  }

  @override
  Offset getHandleAnchor(TextSelectionHandleType type, double textLineHeight) => const Offset(_size / 2, 0);

  @override
  Size getHandleSize(double textLineHeight) => const Size(_size, _size);
}

/// The editor's context menu: a kit surface with one kit button per action, placed above the
/// selection (below when there's no room), scrolling sideways when it is wider than the screen.
class _KitTextMenu extends StatelessWidget {
  const _KitTextMenu({required this.anchors, required this.items});

  final TextSelectionToolbarAnchors anchors;
  final List<(String, VoidCallback)> items;

  static const double _gap = 8;

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final top = padding.top + DanaviewSpacing.sm;
    // The anchors are global; the layout below sits inside the screen padding.
    final local = Offset(DanaviewSpacing.sm, top);
    final above = anchors.primaryAnchor.translate(0, -_gap);
    final below = (anchors.secondaryAnchor ?? anchors.primaryAnchor).translate(0, _gap);
    return Padding(
      padding: EdgeInsets.fromLTRB(DanaviewSpacing.sm, top, DanaviewSpacing.sm, DanaviewSpacing.sm),
      child: CustomSingleChildLayout(
        delegate: TextSelectionToolbarLayoutDelegate(
          anchorAbove: above - local,
          anchorBelow: below - local,
          fitsAbove: above.dy - top > DanaviewSpacing.controlHeight + 12,
        ),
        child: DanaviewSurface(
          key: RichCueEditorKeys.menu,
          color: DanaviewColors.surfaceElevatedHigher,
          borderRadius: DanaviewRadius.mediaAll,
          shadow: DanaviewShadow.soft,
          padding: const EdgeInsets.all(4),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (label, onPressed) in items)
                  DanaviewButton.ghost(label: label, size: DanaviewButtonSize.sm, onPressed: onPressed),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
