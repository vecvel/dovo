// OWNER: HOM-24
// EXTENDED: HOM-28 (with a PdfToolsScope above it, the top bar gets "Organise pages" and the menu
// "Merge with…"; a Replace from the organiser reopens the file.)
// EXTENDED: HOM-29 (with an annotate engine in the scope and the tool reported, the top bar gets
// "Annotate": an annotate mode over the same native view, with the Cinema B toolbar under the
// pages, undo / redo and Save in the top bar, "<name> (annotated).pdf" saved as a new file
// (Replace for Dovo folder files), and a prompt before unsaved annotations are left.)
// EXTENDED: HOM-30 (with a signature store in the scope too and the sign tool reported, the top bar
// gets "Sign": a sign mode over the same native view (the annotate mode's place input) with the
// signature strip under the pages; tap a page to place the chosen signature, drag it, resize it
// from its round handle, delete it, place it on several pages; Undo / Redo and Save, which burns
// the signatures into "<name> (signed).pdf" as a new file (Replace for Dovo folder files); a
// prompt before unplaced signatures are left. A scope's `startWith: sign` opens it at once.)
// EXTENDED: edit-hub (a scope's `startWith: annotate` opens annotate mode at once.)
// EXTENDED: S4-FIX (FIX-S4Q-1: the top bar's actions move into View options, last first, when the
// bar's width can't fit them next to a readable name; View options always stays in the bar. The
// annotate and sign modes' bars leave out the host's file actions.)
//
// EXTENDED: owner 2026-12-06 (the tools left the top bar and the menu for one "PDF tools" sheet,
// opened from View options like the photo viewer's Photo tools: Organise pages, Annotate, Sign,
// Merge and Compress. The bar keeps what reads the file: Search in PDF, Pages and Contents.)
//
// The PDF viewer screen (HOM plan §8.4, V2-120; ARCH §10.1 "PDF open ≤ 500 ms"): opens the file
// read-only through the PDF plugin (rule 27), asks for the password of an encrypted file in a kit
// sheet, then shows the native view (PDFKit on Apple, the PdfRenderer texture on Android) under the
// documents top bar with search (result list), page thumbnails (wrapping grid), the outline, copy
// of the selected text, the PDF tools sheet (Compress in it when the app passes
// [PdfViewer.onCompress], HOM-31) and "Open in another app". Panels dock on the right on wide windows and
// below the pages on narrow ones. A file the platform can't open calls [PdfViewer.onUnavailable]
// so the router falls back (Quick Look, then the file card). Nothing here logs a name, a path, a
// query, a password or document text (rule 30).

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_library/core.dart';
import 'package:dovo_documents/pdf.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
// Icons only (rule 31 bans Material chrome widgets, not the icon font).

import '../../card/document_format.dart';
import '../../card/document_out.dart';
import '../../card/viewer_bar.dart';
import '../../router/viewer_file.dart';
import '../../text/viewer_parts.dart';
import '../annotate/pdf_annotate_model.dart';
import '../annotate/pdf_annotate_save.dart';
import '../annotate/pdf_annotate_session.dart';
import '../annotate/pdf_annotate_toolbar.dart';
import '../organiser/pdf_tool_launcher.dart';
import '../organiser/pdf_tool_save.dart' show PdfSaveMode;
import '../sign/pdf_sign_model.dart';
import '../sign/pdf_sign_save.dart';
import '../sign/pdf_sign_session.dart';
import '../sign/pdf_sign_toolbar.dart';
import '../../signatures/signature_create_sheet.dart';
import '../../signatures/signature_image.dart' show inkedSignatureFile;
import '../../signatures/signature_list.dart';
import '../../signatures/signature_store.dart';
import 'pdf_password_sheet.dart';
import 'pdf_viewer_panels.dart';

/// Builds the native view of an open document (tests replace the platform view).
typedef PdfViewBuilder = Widget Function(BuildContext context, PdfDocumentInfo document, ValueChanged<PdfViewController> onCreated);

/// Shows the password sheet (tests replace it).
typedef PdfPasswordPrompt = Future<bool> Function(BuildContext context, PdfPasswordAttempt tryPassword);

/// Opens the compress sheet for the open file (HOM-31); [password] is the one it was unlocked
/// with, if any (never logged).
typedef PdfCompressLauncher = Future<void> Function(BuildContext context, ViewerFile file, {String? password});

enum _Panel { none, search, pages, outline }

/// Windows at least this wide dock panels on the right.
const double _dockWidth = 720;

/// The name in the top bar keeps at least this width; actions that don't fit beside it move into
/// View options (FIX-S4Q-1).
const double _minTitleWidth = 64;

/// The width of every top-bar button.
const double _barButtonWidth = 44;

/// One action of the viewer's top bar: a 44 pt button while the bar has room, otherwise an item of
/// View options (FIX-S4Q-1).
final class _BarAction {
  const _BarAction({required this.icon, required this.label, required this.onPressed, this.selected = false});

  final IconData icon;

  /// The button's label and tooltip, and the menu item's label.
  final String label;

  /// Null disables it.
  final VoidCallback? onPressed;

  /// The panel it toggles is open.
  final bool selected;

  Widget button() => DovoIconButton(
        icon: icon,
        size: _barButtonWidth,
        selected: selected,
        semanticLabel: label,
        tooltip: label,
        onPressed: onPressed,
      );

  DovoMenuItem menuItem() => DovoMenuItem(label: label, icon: icon, selected: selected, enabled: onPressed != null, onTap: onPressed);
}

/// One tool of the PDF tools sheet.
final class _SheetTool {
  const _SheetTool(this.id, this.icon, this.title, this.description, this.run);

  /// Names its row: `pdf-viewer-<id>`.
  final String id;
  final IconData icon;
  final String title;
  final String description;

  /// Null disables it.
  final VoidCallback? run;
}

/// The PDF viewer of [file].
class PdfViewer extends StatefulWidget {
  /// A viewer over [documents].
  const PdfViewer({
    super.key,
    required this.file,
    required this.documents,
    this.capabilities,
    this.fileOut,
    this.onClose,
    this.onUnavailable,
    this.viewBuilder,
    this.passwordPrompt,
    this.onCompress,
    this.annotateTextPrompt,
    this.chooseSaveMode,
  });

  /// The file.
  final ViewerFile file;

  /// Read-only documents (PlatformPdfDocuments in the app).
  final PdfDocuments documents;

  /// What the platform offers; null asks [documents].
  final PdfCapabilities? capabilities;

  /// Getting files out ("Open in another app").
  final FileOutPort? fileOut;

  /// Closes the viewer.
  final VoidCallback? onClose;

  /// The file can't be shown here (damaged, unsupported, no viewer): the router falls back.
  final VoidCallback? onUnavailable;

  /// The native view (default [PdfView]).
  final PdfViewBuilder? viewBuilder;

  /// The password prompt (default [showPdfPasswordSheet]).
  final PdfPasswordPrompt? passwordPrompt;

  /// Opens the compress sheet (HOM-31); null leaves Compress out of the PDF tools.
  final PdfCompressLauncher? onCompress;

  /// Asks for a text box's text while annotating (default a kit prompt; tests replace it).
  final Future<String?> Function(BuildContext context, String? initial)? annotateTextPrompt;

  /// Asks new file or Replace when saving annotations (default the organiser's sheet).
  final Future<PdfSaveMode?> Function(BuildContext context, String newName)? chooseSaveMode;

  @override
  State<PdfViewer> createState() => _PdfViewerState();
}

class _PdfViewerState extends State<PdfViewer> {
  PdfCapabilities _caps = PdfCapabilities.none;
  PdfDocumentInfo? _doc;
  bool _needsPassword = false;

  /// The password the document was unlocked with, for the tools (HOM-28, HOM-31); never logged.
  String? _password;
  bool _failed = false;
  PdfViewController? _view;
  StreamSubscription<PdfViewState>? _stateSub;
  PdfViewState? _state;
  _Panel _panel = _Panel.none;
  List<PdfOutlineEntry>? _outline;
  final GlobalKey _menuKey = GlobalKey();

  // Search.
  final TextEditingController _query = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  PdfSearchStatus _searchStatus = PdfSearchStatus.idle;
  List<PdfSearchHit> _hits = const [];
  bool _truncated = false;
  int _currentHit = -1;
  int _searchGeneration = 0;

  /// Bumped when the file or documents change and on dispose, so a stale open closes its handle.
  int _openGeneration = 0;

  // Annotate (HOM-29).
  PdfAnnotateModel? _annotateModel;
  PdfAnnotateSession? _annotateSession;
  bool _annotateBusy = false;

  // Sign (HOM-30).
  PdfSignModel? _signModel;
  PdfSignSession? _signSession;
  bool _signBusy = false;
  bool _startToolDone = false;

  /// The viewer opened in annotate or sign mode (a scope's `startWith`): leaving it closes the viewer.
  bool _openedInTool = false;
  bool _closing = false;
  bool _menuOpen = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void didUpdateWidget(PdfViewer old) {
    super.didUpdateWidget(old);
    if (old.file != widget.file || old.documents != widget.documents) {
      _password = null; // a new file asks for its own password
      _reopen(old.documents);
    }
  }

  /// Closes the open document of [documents] and opens the file again from the start.
  void _reopen(PdfDocuments documents) {
    _endAnnotate();
    _endSign();
    final doc = _doc;
    if (doc != null) pdfIgnore(documents.close(doc.handle));
    unawaited(_stateSub?.cancel());
    _stateSub = null;
    _searchGeneration++;
    _openGeneration++;
    setState(() {
      _doc = null;
      _view = null;
      _state = null;
      _outline = null;
      _failed = false;
      _needsPassword = false;
      _panel = _Panel.none;
      _hits = const [];
      _currentHit = -1;
      _searchStatus = PdfSearchStatus.idle;
    });
    unawaited(_open());
  }

  @override
  void dispose() {
    _endAnnotate(notify: false);
    _endSign(notify: false);
    unawaited(_stateSub?.cancel());
    _query.dispose();
    _queryFocus.dispose();
    _openGeneration++;
    final doc = _doc;
    if (doc != null) pdfIgnore(widget.documents.close(doc.handle));
    super.dispose();
  }

  Future<void> _open() async {
    final generation = _openGeneration;
    final documents = widget.documents;
    bool stale() => !mounted || generation != _openGeneration;
    try {
      final caps = widget.capabilities ?? await documents.capabilities();
      if (stale()) return;
      _caps = caps;
      if (!_caps.canView) return _unavailable();
      final doc = await documents.open(widget.file.path, password: _password);
      if (stale()) {
        pdfIgnore(documents.close(doc.handle));
        return;
      }
      if (doc.locked && !_caps.passwords) {
        pdfIgnore(documents.close(doc.handle));
        return _unavailable();
      }
      setState(() {
        _doc = doc;
        _needsPassword = doc.locked;
      });
      if (doc.locked) {
        await _askPassword();
      } else {
        unawaited(_loadOutline());
      }
    } on PdfException catch (e) {
      if (stale()) return;
      if (e.code == PdfErrorCode.notFound || e.code == PdfErrorCode.ioError) {
        setState(() => _failed = true);
      } else {
        _unavailable();
      }
    }
  }

  void _unavailable() {
    if (!mounted) return;
    setState(() => _failed = true);
    widget.onUnavailable?.call();
  }

  Future<bool> _tryPassword(String password) async {
    final doc = _doc;
    if (doc == null) return false;
    final unlocked = await widget.documents.unlock(doc.handle, password);
    if (unlocked == null || unlocked.locked) return false;
    _password = password;
    if (mounted) {
      setState(() {
        _doc = unlocked;
        _needsPassword = false;
      });
      unawaited(_loadOutline());
    }
    return true;
  }

  Future<void> _askPassword() async {
    if (!mounted) return;
    final prompt = widget.passwordPrompt ?? (context, attempt) => showPdfPasswordSheet(context, tryPassword: attempt);
    await prompt(context, _tryPassword);
  }

  Future<void> _loadOutline() async {
    final doc = _doc;
    if (doc == null || !_caps.outline) return;
    try {
      final outline = await widget.documents.outline(doc.handle);
      if (mounted) setState(() => _outline = outline);
    } on PdfException {
      if (mounted) setState(() => _outline = const []);
    }
  }

  void _onCreated(PdfViewController controller) {
    if (_view != null && _view!.viewId != controller.viewId) {
      _endAnnotate();
      _endSign();
    }
    _view = controller;
    _maybeStartTool();
    unawaited(_stateSub?.cancel());
    _stateSub = controller.states.listen((s) {
      if (mounted) setState(() => _state = s);
    });
    controller.state().then((s) {
      if (mounted) setState(() => _state = s);
    }, onError: (Object _) {});
  }

  // ---------------------------------------------------------------------------------------------
  // Search

  Future<void> _search(String raw) async {
    final query = raw.trim();
    final generation = ++_searchGeneration;
    final view = _view;
    if (query.isEmpty || view == null) {
      if (view != null) pdfIgnore(view.clearSearch());
      setState(() {
        _searchStatus = PdfSearchStatus.idle;
        _hits = const [];
        _currentHit = -1;
      });
      return;
    }
    setState(() => _searchStatus = PdfSearchStatus.searching);
    try {
      final result = await view.search(query);
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _searchStatus = PdfSearchStatus.done;
        _hits = result.hits;
        _truncated = result.truncated;
        _currentHit = -1;
      });
      if (result.hits.isNotEmpty) _selectHit(0);
    } on PdfException catch (e) {
      if (!mounted || generation != _searchGeneration || e.code == PdfErrorCode.cancelled) return;
      setState(() {
        _searchStatus = PdfSearchStatus.failed;
        _hits = const [];
      });
    }
  }

  void _selectHit(int index) {
    if (index < 0 || index >= _hits.length) return;
    setState(() => _currentHit = index);
    final view = _view;
    if (view != null) pdfIgnore(view.showSearchHit(_hits[index]));
  }

  void _togglePanel(_Panel panel) {
    final next = _panel == panel ? _Panel.none : panel;
    if (_panel == _Panel.search && next != _Panel.search) {
      _searchGeneration++;
      final view = _view;
      if (view != null) {
        pdfIgnore(view.cancelSearch());
        pdfIgnore(view.clearSearch());
      }
    }
    setState(() => _panel = next);
    if (next == _Panel.search) _queryFocus.requestFocus();
  }

  void _goTo(int page) {
    final view = _view;
    if (view != null) pdfIgnore(view.goToPage(page));
  }

  Future<void> _organise(PdfToolsEnvironment tools) async {
    final saved = await openPdfOrganiser(context, tools, widget.file, password: _password);
    if (mounted && saved != null && saved.replaced) _reopen(widget.documents);
  }

  Future<void> _mergeWith(PdfToolsEnvironment tools) => openPdfMerge(context, tools, [PdfMergeItem.ofFile(widget.file, password: _password)], pickFirst: true);

  // ---------------------------------------------------------------------------------------------
  // Annotate (HOM-29)

  bool get _annotating => _annotateModel != null;

  /// "Annotate" shows where the scope has an engine and the platform reports the tool (its viewer
  /// mode and save both work there).
  bool _canAnnotate(PdfToolsEnvironment? tools) => tools?.annotate != null && _caps.tools.contains(PdfTool.annotate);

  void _toast(String message, {bool error = false}) {
    if (!mounted) return;
    DovoToast.show(
      context,
      message,
      kind: error ? DovoToastKind.error : DovoToastKind.success,
      icon: error ? DovoIcons.error : null,
    );
  }

  Future<String?> _askText(String? initial) {
    final prompt = widget.annotateTextPrompt;
    if (prompt != null) return prompt(context, initial);
    return showDovoPrompt(
      context,
      title: initial == null ? 'Add text' : 'Edit text',
      hint: 'Type your note',
      initialValue: initial,
      confirmLabel: initial == null ? 'Add' : 'Save',
    );
  }

  Future<void> _startAnnotate(PdfToolsEnvironment tools) async {
    final engine = tools.annotate;
    final view = _view;
    final doc = _doc;
    if (engine == null || view == null || doc == null || _annotating || _signing) return;
    if (_panel != _Panel.none) _togglePanel(_panel);
    final model = PdfAnnotateModel();
    final session = PdfAnnotateSession(
      engine: engine,
      viewId: view.viewId,
      model: model,
      pageSizes: doc.pageSizes,
      askText: _askText,
      onError: (_) => _toast('Annotations couldn’t be shown. Try again.', error: true),
    );
    model.addListener(_onAnnotateChanged);
    setState(() {
      _annotateModel = model;
      _annotateSession = session;
    });
    try {
      await session.start();
    } on PdfException {
      _endAnnotate();
      _toast('Annotate isn’t available for this PDF.', error: true);
    }
  }

  void _onAnnotateChanged() {
    if (mounted) setState(() {});
  }

  /// Leaves annotate mode without asking (the preview goes, the session is dropped).
  void _endAnnotate({bool notify = true}) {
    final model = _annotateModel;
    final session = _annotateSession;
    if (model == null) return;
    _annotateModel = null;
    _annotateSession = null;
    _annotateBusy = false;
    model.removeListener(_onAnnotateChanged);
    unawaited(session?.stop().whenComplete(model.dispose) ?? Future<void>.sync(model.dispose));
    if (notify && mounted) setState(() {});
  }

  /// True when nothing unsaved would be lost, or the user chose to discard it.
  Future<bool> _confirmDiscardAnnotations() async {
    final model = _annotateModel;
    if (model == null || !model.isDirty) return true;
    return showDovoConfirm(
      context,
      title: 'Discard annotations?',
      message: 'Your annotations haven’t been saved.',
      confirmLabel: 'Discard',
      destructive: true,
    );
  }

  /// The viewer's back button and the system back: unsaved annotations or signatures ask first.
  /// Leaving annotate or sign mode returns to the pages it was opened from; a mode the viewer opened
  /// in (the file menu's "Sign…", the Edit hub) closes the viewer with it.
  Future<void> _close() async {
    if (_closing) return;
    _closing = true;
    var waitForRebuild = false;
    try {
      if (_annotating) {
        if (_annotateBusy || !await _confirmDiscardAnnotations() || !mounted) return;
        _endAnnotate();
        if (!_openedInTool) return;
        waitForRebuild = true;
      }
      if (_signing) {
        if (_signBusy || !await _confirmDiscardSignatures() || !mounted) return;
        _endSign();
        if (!_openedInTool) return;
        waitForRebuild = true;
      }
    } finally {
      _closing = false;
    }
    void finishClose() {
      if (!mounted) return;
      final close = widget.onClose;
      if (close != null) {
        close();
      } else {
        unawaited(Navigator.of(context).maybePop());
      }
    }

    if (waitForRebuild) {
      // Wait for PopScope to rebuild with canPop: true before widget.onClose calls maybePop(),
      // otherwise ModalRoute still sees the previous canPop: false and loops into _close().
      WidgetsBinding.instance.addPostFrameCallback((_) => finishClose());
    } else {
      finishClose();
    }
  }

  Future<void> _markup(PdfAnnotationKind kind) async {
    final session = _annotateSession;
    final view = _view;
    if (session == null) return;
    try {
      // The markup buttons are off until text is selected (with a hint). A selection the page can't
      // measure marks nothing and the screen wouldn't change, so that one case says so.
      final marked = await session.markup(kind);
      if (marked > 0) {
        if (view != null) pdfIgnore(view.clearSelection());
      } else {
        _toast('Couldn’t mark this text. Try selecting it again.', error: true);
      }
    } on PdfException {
      _toast('That didn’t work. Try again.', error: true);
    }
  }

  void _deleteSelected() {
    final model = _annotateModel;
    final id = model?.selectedId;
    if (model != null && id != null) model.remove(id);
  }

  void _editSelected() {
    final id = _annotateModel?.selectedId;
    final session = _annotateSession;
    if (id != null && session != null) unawaited(session.editText(id));
  }

  Future<void> _saveAnnotations(PdfToolsEnvironment tools) async {
    final model = _annotateModel;
    final engine = tools.annotate;
    if (model == null || engine == null || !model.isDirty || _annotateBusy) return;
    setState(() => _annotateBusy = true);
    try {
      final saved = await savePdfAnnotations(
        context,
        environment: tools,
        engine: engine,
        file: widget.file,
        password: _password,
        annotations: [
          for (final i in model.items)
            if (i.annotation case final a?) a,
        ],
        chooseSaveMode: widget.chooseSaveMode,
      );
      if (saved == null || !mounted) return;
      _endAnnotate();
      _toast(saved.replaced ? 'Replaced ${saved.displayName}' : 'Saved as ${saved.displayName}');
      if (saved.replaced) _reopen(widget.documents);
    } on PdfException catch (e) {
      _toast(pdfAnnotateErrorMessage(e), error: true);
    } on Object {
      _toast('The annotations couldn’t be saved. Try again.', error: true);
    } finally {
      if (mounted && _annotateBusy) setState(() => _annotateBusy = false);
    }
  }

  Widget _annotateTopBar(PdfToolsEnvironment tools, PdfAnnotateModel model) {
    final idle = !_annotateBusy;
    return DocumentTopBar(
      title: 'Annotate',
      subtitle: widget.file.displayName,
      onClose: () => unawaited(_close()),
      actions: [
        DovoIconButton(
          key: const ValueKey('pdf-annotate-undo'),
          icon: DovoIcons.undo,
          size: 44,
          semanticLabel: 'Undo',
          tooltip: 'Undo',
          onPressed: idle && model.canUndo ? model.undo : null,
        ),
        DovoIconButton(
          key: const ValueKey('pdf-annotate-redo'),
          icon: DovoIcons.redo,
          size: 44,
          semanticLabel: 'Redo',
          tooltip: 'Redo',
          onPressed: idle && model.canRedo ? model.redo : null,
        ),
        const SizedBox(width: DovoSpacing.xs),
        DovoButton.primary(
          key: const ValueKey('pdf-annotate-save'),
          label: 'Save',
          size: DovoButtonSize.sm,
          semanticLabel: 'Save annotations',
          onPressed: idle && model.isDirty ? () => unawaited(_saveAnnotations(tools)) : null,
        ),
        const SizedBox(width: DovoSpacing.sm),
      ],
    );
  }

  // ---------------------------------------------------------------------------------------------
  // Sign (HOM-30)

  bool get _signing => _signModel != null;

  /// "Sign" shows where the scope has an annotate engine and a signature store and the platform
  /// reports the sign tool (the place input and the burn-in save both work there).
  bool _canSign(PdfToolsEnvironment? tools) => tools?.annotate != null && tools?.signatures != null && _caps.tools.contains(PdfTool.sign);

  /// Opens the tool the scope asks for (the file menu's "Sign…", the Edit hub's "Annotate" and
  /// "Sign"), once, when the pages show.
  void _maybeStartTool() {
    if (_startToolDone) return;
    final start = PdfToolsScope.startToolOf(context);
    if (start == null) return;
    _startToolDone = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final tools = PdfToolsScope.maybeOf(context);
      switch (start) {
        case PdfViewerStartTool.annotate:
          if (tools != null && _canAnnotate(tools)) {
            _openedInTool = true;
            unawaited(_startAnnotate(tools));
          }
        case PdfViewerStartTool.sign:
          if (tools != null && _canSign(tools)) {
            _openedInTool = true;
            unawaited(_startSign(tools));
          }
      }
    });
  }

  Future<void> _startSign(PdfToolsEnvironment tools) async {
    final engine = tools.annotate;
    final store = tools.signatures;
    final view = _view;
    final doc = _doc;
    if (engine == null || store == null || view == null || doc == null || doc.locked || _signing || _annotating) return;
    // The ink chosen last time comes back.
    final colors = tools.colors;
    await colors?.load();
    if (!mounted || _signing || _annotating || _view != view) return;
    if (_panel != _Panel.none) _togglePanel(_panel);
    final model = PdfSignModel()..ink = colors?.signInk;
    final session = PdfSignSession(
      engine: engine,
      viewId: view.viewId,
      model: model,
      pageSizes: doc.pageSizes,
      onNeedSignature: () => unawaited(_newSignature(tools)),
      onError: (_) => _toast('Signatures couldn’t be shown. Try again.', error: true),
    );
    model.addListener(_onSignChanged);
    setState(() {
      _signModel = model;
      _signSession = session;
    });
    try {
      await session.start();
    } on PdfException {
      _endSign();
      _toast('Signing isn’t available for this PDF.', error: true);
      return;
    }
    // The newest saved signature is ready to place; without one, "New signature" opens. A
    // signature chosen in the strip while the viewer was getting ready stays chosen.
    final saved = await store.list().catchError((Object _) => <SavedSignature>[]);
    if (!mounted || _signModel != model || model.signature != null) return;
    if (saved.isNotEmpty) {
      model.signature = saved.first;
    } else {
      await _newSignature(tools);
    }
  }

  void _onSignChanged() {
    if (mounted) setState(() {});
    final model = _signModel;
    if (model == null) return;
    _inkSignatures(model);
    // The chosen ink is kept for next time.
    if (mounted) PdfToolsScope.maybeOf(context)?.colors?.signInk = model.ink;
  }

  /// Recoloured signature images being made, so each is made once.
  final Set<(String, int)> _inking = {};

  /// Makes the recoloured images the sign session needs (the chosen signature's and the selected
  /// stamp's in the chosen ink) and hands them to [model].
  void _inkSignatures(PdfSignModel model) {
    for (final need in model.inkNeeded) {
      if (!_inking.add(need)) continue;
      final (source, color) = need;
      unawaited(inkedSignatureFile(source, color).then((path) {
        if (_signModel == model) model.addInked(source, color, path);
      }, onError: (Object _) {
        if (mounted && _signModel == model) _toast('That colour couldn’t be applied. Try again.', error: true);
      }).whenComplete(() => _inking.remove(need)));
    }
  }

  /// Leaves sign mode without asking (the preview goes, the session is dropped).
  void _endSign({bool notify = true}) {
    final model = _signModel;
    final session = _signSession;
    if (model == null) return;
    _signModel = null;
    _signSession = null;
    _signBusy = false;
    model.removeListener(_onSignChanged);
    unawaited(session?.stop().whenComplete(model.dispose) ?? Future<void>.sync(model.dispose));
    if (notify && mounted) setState(() {});
  }

  /// True when no placed signature would be lost, or the user chose to discard them.
  Future<bool> _confirmDiscardSignatures() async {
    final model = _signModel;
    if (model == null || !model.isDirty) return true;
    return showDovoConfirm(
      context,
      title: 'Discard signatures?',
      message: 'The signatures you placed haven’t been saved.',
      confirmLabel: 'Discard',
      destructive: true,
    );
  }

  bool _choosingSignature = false;

  Future<void> _newSignature(PdfToolsEnvironment tools) async {
    final store = tools.signatures;
    if (store == null || _choosingSignature || !mounted) return;
    _choosingSignature = true;
    try {
      final saved = await showSignatureCreateSheet(context, store: store, fonts: tools.signatureFonts, pickPhoto: tools.pickSignaturePhoto, pickFile: tools.pickSignatureFile);
      final model = _signModel;
      if (saved != null && model != null && mounted) model.signature = saved;
    } finally {
      _choosingSignature = false;
    }
  }

  Future<void> _manageSignatures(PdfToolsEnvironment tools) async {
    final store = tools.signatures;
    final model = _signModel;
    if (store == null || model == null) return;
    final chosen = await showSavedSignaturesSheet(context, store: store, inUse: model.pathsInUse);
    if (!mounted || _signModel != model) return;
    if (chosen != null) {
      model.signature = chosen;
    } else if (model.signature != null && !(await store.list()).any((s) => s.id == model.signature!.id)) {
      // The chosen signature was deleted.
      if (mounted && _signModel == model) model.signature = null;
    }
  }

  void _deleteSelectedSignature() {
    final model = _signModel;
    final id = model?.selectedId;
    if (model != null && id != null) model.remove(id);
  }

  Future<void> _saveSignatures(PdfToolsEnvironment tools) async {
    final model = _signModel;
    final engine = tools.annotate;
    if (model == null || engine == null || !model.isDirty || _signBusy) return;
    setState(() => _signBusy = true);
    try {
      final saved = await savePdfSignatures(
        context,
        environment: tools,
        engine: engine,
        file: widget.file,
        password: _password,
        stamps: model.stamps,
        chooseSaveMode: widget.chooseSaveMode,
      );
      if (saved == null || !mounted) return;
      _endSign();
      _toast(saved.replaced ? 'Signed and replaced ${saved.displayName}' : 'Saved as ${saved.displayName}');
      if (saved.replaced) _reopen(widget.documents);
    } on PdfException catch (e) {
      _toast(pdfSignErrorMessage(e), error: true);
    } on Object {
      _toast('The signed copy couldn’t be saved. Try again.', error: true);
    } finally {
      if (mounted && _signBusy) setState(() => _signBusy = false);
    }
  }

  Widget _signTopBar(PdfToolsEnvironment tools, PdfSignModel model) {
    final idle = !_signBusy;
    return DocumentTopBar(
      title: 'Sign',
      subtitle: widget.file.displayName,
      onClose: () => unawaited(_close()),
      actions: [
        DovoIconButton(
          key: const ValueKey('pdf-sign-undo'),
          icon: DovoIcons.undo,
          size: 44,
          semanticLabel: 'Undo',
          tooltip: 'Undo',
          onPressed: idle && model.canUndo ? model.undo : null,
        ),
        DovoIconButton(
          key: const ValueKey('pdf-sign-redo'),
          icon: DovoIcons.redo,
          size: 44,
          semanticLabel: 'Redo',
          tooltip: 'Redo',
          onPressed: idle && model.canRedo ? model.redo : null,
        ),
        const SizedBox(width: DovoSpacing.xs),
        DovoButton.primary(
          key: const ValueKey('pdf-sign-save'),
          label: 'Save',
          size: DovoButtonSize.sm,
          semanticLabel: 'Save signed copy',
          onPressed: idle && model.isDirty ? () => unawaited(_saveSignatures(tools)) : null,
        ),
        const SizedBox(width: DovoSpacing.sm),
      ],
    );
  }

  Future<void> _copy() async {
    final view = _view;
    if (view == null) return;
    // Copy is off without a selection; only a copy that happened says so.
    final ok = await view.copySelection().catchError((Object _) => false);
    if (ok && mounted) DovoToast.show(context, 'Copied');
  }

  // ---------------------------------------------------------------------------------------------
  // Build

  String _subtitle() {
    final doc = _doc;
    if (doc == null || doc.locked) return documentTypeLabel(widget.file);
    final count = doc.pageCount == 1 ? '1 page' : '${formatCount(doc.pageCount)} pages';
    final state = _state;
    if (state == null) return 'PDF · $count';
    return 'Page ${state.pageIndex + 1} of ${formatCount(doc.pageCount)}';
  }

  /// How many of the viewer's own actions fit in a top bar [width] wide, beside the back button,
  /// a name at least [_minTitleWidth] wide, View options and the host's actions (FIX-S4Q-1).
  int _barSlots(BuildContext context, double width) {
    if (!width.isFinite) return 1 << 20;
    final insets = MediaQuery.paddingOf(context);
    // The file menu sits inside View options when the host offers it there (one "⋯").
    final hosts = DocumentHostActions.fileActionsOf(context) != null ? 0 : DocumentHostActions.of(context).length;
    final fixed = insets.left +
        insets.right +
        DovoSpacing.xs * 2 + // the bar's padding
        (widget.onClose != null ? _barButtonWidth : DovoSpacing.sm) +
        DovoSpacing.xs * 2 + // around the name
        _minTitleWidth +
        (hosts + 1) * _barButtonWidth; // the host's actions and View options
    return math.max(0, ((width - fixed) / _barButtonWidth).floor());
  }

  /// The top bar's actions in bar order; the last ones move into View options first.
  List<_BarAction> _barActions({required bool ready}) {
    VoidCallback? panel(_Panel p) => ready ? () => _togglePanel(p) : null;
    return [
      if (_caps.search) _BarAction(icon: DovoIcons.search, label: 'Search in PDF', selected: _panel == _Panel.search, onPressed: panel(_Panel.search)),
      _BarAction(icon: DovoIcons.grid, label: 'Pages', selected: _panel == _Panel.pages, onPressed: panel(_Panel.pages)),
      if (_caps.outline && (_outline?.isNotEmpty ?? false))
        _BarAction(icon: DovoIcons.contents, label: 'Contents', selected: _panel == _Panel.outline, onPressed: panel(_Panel.outline)),
    ];
  }

  /// The tools this file can take here, in sheet order.
  List<_SheetTool> _sheetTools(PdfToolsEnvironment? tools) {
    final doc = _doc;
    final unlocked = doc != null && !doc.locked;
    final viewing = unlocked && _view != null;
    return [
      if (tools != null && canOrganise(_caps.tools))
        _SheetTool('organise', DovoIcons.organise, 'Organise pages', 'Reorder, rotate and remove pages', unlocked ? () => unawaited(_organise(tools)) : null),
      if (_canAnnotate(tools))
        _SheetTool('annotate', DovoIcons.annotate, 'Annotate', 'Highlight, draw and add notes', viewing ? () => unawaited(_startAnnotate(tools!)) : null),
      if (_canSign(tools)) _SheetTool('sign', DovoIcons.sign, 'Sign', 'Add your signature', viewing ? () => unawaited(_startSign(tools!)) : null),
      if (tools != null && tools.pickMergeInputs != null && _caps.tools.contains(PdfTool.merge))
        _SheetTool('merge', DovoIcons.merge, 'Merge', 'Join this PDF with other files', unlocked ? () => unawaited(_mergeWith(tools)) : null),
      if (widget.onCompress case final compress? when _caps.tools.contains(PdfTool.compress))
        _SheetTool(
          'compress',
          DovoIcons.compress,
          'Compress',
          'Make the file smaller',
          unlocked ? () => unawaited(compress(_menuKey.currentContext ?? context, widget.file, password: _password)) : null,
        ),
    ];
  }

  /// Asks which of [offered] to run, then runs it.
  Future<void> _chooseTool(List<_SheetTool> offered) async {
    final chosen = await showDovoSheet<_SheetTool>(
      context,
      title: 'PDF tools',
      builder: (sheetContext) => DovoSheetBody(
        child: DovoGroupedList(
          children: [
            for (final tool in offered)
              DovoListTile(
                key: ValueKey('pdf-viewer-${tool.id}'),
                leading: DovoIconTile(tool.icon),
                title: tool.title,
                subtitle: tool.description,
                showChevron: true,
                enabled: tool.run != null,
                borderRadius: BorderRadius.zero,
                semanticLabel: '${tool.title}, ${tool.description}',
                onTap: () => Navigator.of(sheetContext).pop(tool),
              ),
          ],
        ),
      ),
    );
    if (mounted) chosen?.run?.call();
  }

  List<DovoMenuEntry> _menu(PdfToolsEnvironment? tools, {List<_BarAction> moved = const []}) {
    final doc = _doc;
    final port = widget.fileOut;
    final open = doc != null && !doc.locked && _view != null;
    final mode = _state?.displayMode ?? PdfDisplayMode.continuous;
    final sheetTools = _sheetTools(tools);
    return [
      if (moved.isNotEmpty) ...[
        for (final a in moved) a.menuItem(),
        const DovoMenuDivider(),
      ],
      if (sheetTools.isNotEmpty) ...[
        DovoMenuItem(
          label: 'PDF tools',
          icon: DovoIcons.pdf,
          subtitle: 'Organise, annotate, sign and more',
          enabled: sheetTools.any((t) => t.run != null),
          onTap: () => unawaited(_chooseTool(sheetTools)),
        ),
        const DovoMenuDivider(),
      ],
      if (_caps.selection && doc != null && doc.allowsCopying)
        DovoMenuItem(
          label: 'Copy selected text',
          icon: DovoIcons.copy,
          enabled: open && (_state?.hasSelection ?? false),
          onTap: () => unawaited(_copy()),
        ),
      DovoMenuItem(label: 'Fit width', icon: DovoIcons.fitPage, enabled: open, onTap: () => pdfIgnore(_view!.zoomToFit())),
      if (_caps.platformView) ...[
        const DovoMenuHeader('Layout'),
        for (final (m, label) in const [
          (PdfDisplayMode.continuous, 'Scroll'),
          (PdfDisplayMode.singlePage, 'Single page'),
          (PdfDisplayMode.twoUpContinuous, 'Two pages'),
        ])
          DovoMenuItem(label: label, selected: mode == m, enabled: open, onTap: () => pdfIgnore(_view!.setDisplayMode(m))),
      ],
      if (port != null && port.capabilities.canOpenIn) ...[
        const DovoMenuDivider(),
        DovoMenuItem(
          label: 'Open in another app',
          icon: DovoIcons.openExternal,
          onTap: () => unawaited(openInAnotherApp(_menuKey.currentContext ?? context, port, widget.file)),
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final doc = _doc;
    final ready = doc != null && !doc.locked;
    final tools = PdfToolsScope.maybeOf(context);
    final annotate = _annotateModel;
    final sign = _signModel;
    final Widget topBar;
    // The annotate and sign modes' bars (Back, Undo, Redo, Save) leave out the host's file actions:
    // they act on the file as saved, not on the unsaved marks, and at 280 pt the bar has no room
    // for them next to Save (FIX-S4Q-1).
    if (annotate != null && tools != null) {
      topBar = DocumentHostActions(actions: const [], child: _annotateTopBar(tools, annotate));
    } else if (sign != null && tools != null) {
      topBar = DocumentHostActions(actions: const [], child: _signTopBar(tools, sign));
    } else {
      topBar = _viewerTopBar(tools, ready: ready);
    }
    return PopScope(
      // In annotate or sign mode back goes through [_close]: it leaves the mode (asking first when
      // something is unsaved) before the viewer closes.
      canPop: annotate == null && sign == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: ColoredBox(
        color: DovoColors.background,
        child: Column(
          children: [
            topBar,
            Expanded(child: ClipRect(child: _body(context, doc))),
          ],
        ),
      ),
    );
  }

  Widget _viewerTopBar(PdfToolsEnvironment? tools, {required bool ready}) {
    final actions = _barActions(ready: ready);
    return LayoutBuilder(
      builder: (context, constraints) {
        final fit = math.min(actions.length, _barSlots(context, constraints.maxWidth));
        return DocumentTopBar(
          title: widget.file.displayName,
          subtitle: _subtitle(),
          onClose: widget.onClose == null ? null : () => unawaited(_close()),
          actions: [
            for (final a in actions.take(fit)) a.button(),
            ViewerOptionsButton(
              key: _menuKey,
              entries: _menu(tools, moved: actions.sublist(fit)),
              onMenuOpenChanged: (open) {
                if (mounted && _menuOpen != open) setState(() => _menuOpen = open);
              },
            ),
          ],
        );
      },
    );
  }

  Widget _body(BuildContext context, PdfDocumentInfo? doc) {
    if (_failed) {
      final port = widget.fileOut;
      return DovoEmptyState(
        icon: DovoIcons.error,
        iconColor: DovoColors.textSecondary,
        title: 'Can\'t show this PDF',
        message: 'Dovo couldn\'t open it.',
        actions: [
          if (port != null && port.capabilities.canOpenIn)
            Builder(
              builder: (context) => DovoButton.tonal(
                label: 'Open in another app',
                icon: DovoIcons.openExternal,
                semanticLabel: 'Open in another app',
                onPressed: () => openInAnotherApp(context, port, widget.file),
              ),
            ),
        ],
      );
    }
    if (doc == null) return const DocumentLoading();
    if (_needsPassword) {
      return DovoEmptyState(
        icon: DovoIcons.lock,
        iconColor: DovoColors.textSecondary,
        title: 'This PDF is protected',
        message: 'Enter its password to open it.',
        actions: [
          DovoButton.primary(label: 'Enter password', semanticLabel: 'Enter password', onPressed: () => unawaited(_askPassword())),
        ],
      );
    }
    final build = widget.viewBuilder ?? (context, d, onCreated) => PdfView(document: d, onCreated: onCreated, interactive: !_menuOpen);
    final view = IgnorePointer(
      ignoring: _menuOpen,
      child: KeyedSubtree(key: ValueKey('pdf-view-${doc.handle}'), child: build(context, doc, _onCreated)),
    );
    final annotate = _annotateModel;
    final tools = PdfToolsScope.maybeOf(context);
    // The view keeps its place in the tree when annotate mode adds the toolbar under it, so the
    // native view (and its annotate session) survives.
    if (_panel == _Panel.none) {
      return Column(
        children: [
          Expanded(child: view),
          if (annotate != null)
            PdfAnnotateToolbar(
              key: const ValueKey('pdf-annotate-toolbar'),
              model: annotate,
              hasTextSelection: _state?.hasSelection ?? false,
              enabled: !_annotateBusy,
              onMarkup: (kind) => unawaited(_markup(kind)),
              onDeleteSelected: _deleteSelected,
              onEditSelected: _editSelected,
              colors: tools?.colors,
            ),
          if (_signModel case final sign? when tools != null && tools.signatures != null)
            PdfSignToolbar(
              key: const ValueKey('pdf-sign-toolbar'),
              model: sign,
              store: tools.signatures!,
              enabled: !_signBusy,
              onNew: () => unawaited(_newSignature(tools)),
              onManage: () => unawaited(_manageSignatures(tools)),
              onDeleteSelected: _deleteSelectedSignature,
              colors: tools.colors,
            ),
        ],
      );
    }
    return LayoutBuilder(
      builder: (context, c) {
        final panel = DecoratedBox(
          decoration: BoxDecoration(
            color: DovoColors.surface,
            border: c.maxWidth >= _dockWidth ? const Border(left: DovoBorders.hairline) : const Border(top: DovoBorders.hairline),
          ),
          // What the panel draws first (the search field, the first thumbnail or outline row) sits
          // 12 pt under the line above it, like every sheet.
          child: DovoSheetTopGap(child: _panelBody(doc)),
        );
        if (c.maxWidth >= _dockWidth) {
          final width = (c.maxWidth * 0.36).clamp(300.0, 400.0);
          return Row(children: [Expanded(child: view), SizedBox(width: width, child: panel)]);
        }
        final height = (c.maxHeight * 0.48).clamp(160.0, 420.0);
        // Typing a search lifts the panel onto the keyboard: its colour runs on behind it.
        return Column(children: [
          Expanded(child: view),
          SizedBox(height: height, child: DovoKeyboardSkirt(color: DovoColors.surface, child: panel)),
        ]);
      },
    );
  }

  Widget _panelBody(PdfDocumentInfo doc) {
    switch (_panel) {
      case _Panel.search:
        return PdfSearchPanel(
          controller: _query,
          focusNode: _queryFocus,
          status: _searchStatus,
          hits: _hits,
          truncated: _truncated,
          current: _currentHit,
          onQuery: (q) => unawaited(_search(q)),
          onSelect: _selectHit,
        );
      case _Panel.pages:
        return PdfPagesPanel(
          pageCount: doc.pageCount,
          pageSizes: doc.pageSizes,
          currentPage: _state?.pageIndex ?? 0,
          load: (page, w, h) => widget.documents.thumbnail(doc.handle, page, maxWidth: w, maxHeight: h),
          onSelect: _goTo,
        );
      case _Panel.outline:
        return PdfOutlinePanel(entries: _outline ?? const [], onSelect: _goTo);
      case _Panel.none:
        return const SizedBox.shrink();
    }
  }
}
