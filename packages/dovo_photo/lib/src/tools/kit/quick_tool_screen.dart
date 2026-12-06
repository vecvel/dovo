// The shared screen of every photo tool (ENGINE_TODO §3D), a pushed page in the library's chrome:
// Back, the tool's title and its one line; the live preview of the photo on screen; the photos
// (a strip with Add and Remove, or Change for a one-photo tool); the tool's own options; the shared
// output panel (format, quality, details); where to save; and the run button pinned at the bottom.
//
// Running replaces the button with "Converting 2 of 5…", the bar and Cancel, and locks the page:
// the tool's jobs run one at a time on full-size pictures (quick_tool_run.dart), then the files go
// where the user chose (quick_tool_save.dart) and the result sheet says what happened. The preview
// sources are closed before a run, so a preview never holds memory while a full-size job runs.
// Cancel stops the job running and keeps nothing. Originals are never written; the files a run
// makes live in a temporary folder that is removed once the result sheet closes.
//
// The screen is the tool's controls' [QuickToolLink]: while a finger moves something the settings
// shown change with no engine call, the preview drawing the tool's chain itself over the photos'
// copies (quick_tool_live.dart), and one render follows when the finger lifts. A colour row's
// eyedropper scrolls the preview into view and picks on it: from the picture shown, or from the
// photo itself for a tool that replaces what the photo shows ([QuickToolSpec.picksFromPhoto]).

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:dovo_platform/dovo_platform.dart' show DovoLibraryFrame;
import 'package:dovo_render/image.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart' show Scaffold;

import '../../image_engine.dart';
import '../colours/colours_in_photo.dart' show extractPalette;
import 'quick_tool.dart';
import 'quick_tool_input.dart';
import 'quick_tool_link.dart';
import 'quick_tool_live.dart';
import 'quick_tool_output.dart';
import 'quick_tool_port.dart';
import 'quick_tool_preview.dart';
import 'quick_tool_result.dart';
import 'quick_tool_run.dart';
import 'quick_tool_save.dart';
import 'quick_tool_spec.dart';
import 'quick_tool_widgets.dart';

enum _Phase { editing, running, saving }

/// A photo tool's screen: [spec] over [inputs].
class QuickToolScreen<S> extends ConsumerStatefulWidget {
  /// The screen of [tool].
  const QuickToolScreen({super.key, required this.tool, required this.spec, required this.inputs});

  /// The tool (title, line, how many photos).
  final QuickToolDefinition tool;

  /// What it does.
  final QuickToolSpec<S> spec;

  /// The photos it opens with (never empty).
  final List<QuickToolInput> inputs;

  @override
  ConsumerState<QuickToolScreen<S>> createState() => _QuickToolScreenState<S>();
}

class _QuickToolScreenState<S> extends ConsumerState<QuickToolScreen<S>> implements QuickToolLink {
  late List<QuickToolInput> _photos = List.of(widget.inputs);
  int _current = 0;
  ImageFileInfo? _info;
  bool _infoFailed = false;

  /// What every photo says about itself, for a tool that reads them all; the ones that can't be
  /// read are in [_unreadable].
  final Map<QuickToolInput, ImageFileInfo> _infos = {};
  final Set<QuickToolInput> _unreadable = {};

  late S _settings;
  late QuickOutputSettings _output;
  QuickSaveTarget? _target;

  /// Whether the user changed a setting (then the first photo's facts no longer reset them).
  bool _touched = false;
  bool _seeded = false;

  QuickPreviewScheduler? _scheduler;
  QuickPreview? _preview;
  bool _previewBusy = false;
  String? _previewError;

  /// Gestures moving something now; whether the render after the last one is still coming; the
  /// settings and output the preview was last asked for.
  int _liveCount = 0;
  bool _pendingCommit = false;
  final ValueNotifier<bool> _live = ValueNotifier(false);
  (S, QuickOutputSettings)? _requested;

  /// The photos' screen-size copies, drawn by the live layer, and what each says about itself.
  final Map<QuickToolInput, (ui.Image, ImageFileInfo)> _copies = {};

  /// A colour pick running, and the photo's own colours (found for [_coloursOf]).
  QuickPickView? _pick;
  final ValueNotifier<List<DovoSwatchGroup>> _photoColours = ValueNotifier(const []);
  QuickToolInput? _coloursOf;
  final ScrollController _scroll = ScrollController();

  _Phase _phase = _Phase.editing;
  QuickToolRun? _run;
  QuickToolProgress _progress = const QuickToolProgress(0, 0);
  bool _cancelling = false;

  ImageEngine? get _engine => ref.read(imageEngineProvider);

  QuickToolContext get _context => QuickToolContext(
        photos: _photos,
        current: _current,
        info: _info,
        features: _engine?.features ?? ImageFeatures.none,
        infos: widget.spec.readsAllPhotos ? [for (final p in _photos) _infos[p]] : const [],
        estimate: _preview?.estimatedBytes,
      );

  /// Whether every photo a tool that reads them all has been opened (or found unreadable).
  bool get _allRead => !widget.spec.readsAllPhotos || _photos.every((p) => _infos.containsKey(p) || _unreadable.contains(p));

  @override
  void initState() {
    super.initState();
    if (!quickLiveResizerLoaded) unawaited(loadQuickLiveResizer());
    _settings = widget.spec.initialSettings(_context);
    _output = widget.spec.initialOutput(_context);
    final engine = _engine;
    if (engine != null) {
      _scheduler = QuickPreviewScheduler(
        engine: engine,
        onPreview: (p) {
          if (!mounted) return;
          setState(() {
            _preview = p;
            _previewError = null;
            _pendingCommit = false;
          });
        },
        onError: (code) {
          if (mounted) {
            setState(() {
              _previewError = quickToolFailureReason(code);
              _pendingCommit = false;
            });
          }
        },
        onCopy: _onCopy,
        onBusy: (busy) {
          if (mounted && busy != _previewBusy) setState(() => _previewBusy = busy);
        },
      );
      unawaited(_loadCurrent());
    }
  }

  @override
  void dispose() {
    _run?.cancel();
    unawaited(_scheduler?.dispose());
    _pick?.onDone(null);
    for (final (image, _) in _copies.values) {
      image.dispose();
    }
    // The scheduler's release closes its copies after this; they are gone already.
    _copies.clear();
    _live.dispose();
    _photoColours.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Keeps each photo's copy as a picture the live layer draws.
  void _onCopy(QuickToolInput input, ImagePixels? pixels, ImageFileInfo? info) {
    if (pixels == null || info == null) {
      _copies.remove(input)?.$1.dispose();
      return;
    }
    unawaited(decodeQuickPixels(pixels).then((image) {
      if (!mounted) {
        image.dispose();
        return;
      }
      _copies.remove(input)?.$1.dispose();
      _copies[input] = (image, info);
    }));
  }

  // ---- QuickToolLink ----------------------------------------------------------------------------

  @override
  ValueListenable<bool> get live => _live;

  @override
  void beginLive() {
    if (_liveCount++ == 0) {
      _live.value = true;
      setState(() {});
    }
  }

  @override
  void endLive() {
    if (_liveCount == 0 || --_liveCount > 0) return;
    _live.value = false;
    final (S, QuickOutputSettings)? asked = _requested;
    final changed = asked == null || asked.$1 != _settings || asked.$2 != _output;
    // The engine renders the settings now shown, once; the live layer fades into its picture.
    setState(() => _pendingCommit = changed && _requestPreview());
  }

  @override
  ValueListenable<List<DovoSwatchGroup>> get photoColours {
    final info = _info;
    final photo = _photos.isEmpty ? null : _photos[_current];
    if (photo != null && info != null && _coloursOf != photo) {
      _coloursOf = photo;
      scheduleMicrotask(() => _findColours(photo, info));
    }
    return _photoColours;
  }

  Future<void> _findColours(QuickToolInput photo, ImageFileInfo info) async {
    final engine = _engine;
    if (engine == null) return;
    try {
      final palette = await extractPalette(engine, photo.path, info, quickPhotoColourCount);
      if (!mounted || _coloursOf != photo) return;
      _photoColours.value = [
        DovoSwatchGroup(quickPhotoColoursLabel, [for (final c in palette) Color(0xFF000000 | c.rgb)]),
      ];
    } on Object {
      // No colours of the photo to offer; the picker has its own.
    }
  }

  @override
  Future<Color?> pickColour() async {
    final scheduler = _scheduler;
    if (scheduler == null || _pick != null || _photos.isEmpty || _phase != _Phase.editing) return null;
    ImagePixels? pixels;
    if (widget.spec.picksFromPhoto) {
      try {
        pixels = await scheduler.photoPixels(_photos[_current]);
      } on Object {
        pixels = null;
      }
    } else {
      pixels = _preview?.pixels;
    }
    if (pixels == null || !mounted) return null;
    // The preview heads the page: in view for the pick.
    if (_scroll.hasClients && _scroll.offset > 0) {
      await _scroll.animateTo(0, duration: const Duration(milliseconds: 220), curve: Curves.easeOutCubic);
    }
    if (!mounted) return null;
    final done = Completer<Color?>();
    setState(() => _pick = (
          pixels: pixels!,
          onDone: (c) {
            if (mounted) setState(() => _pick = null);
            if (!done.isCompleted) done.complete(c);
          },
        ));
    return done.future;
  }

  /// What the live layer draws now: the tool's preview chain over the copies, while a gesture
  /// moves something or its render is coming; null when there is none to draw.
  QuickLiveView? _liveView() {
    if (_liveCount == 0 && !_pendingCommit) return null;
    final request = widget.spec.preview(_context, _settings, _output);
    final build = request?.build;
    if (request == null || build == null) return null;
    final images = <ui.Image>[];
    final infos = <ImageFileInfo>[];
    for (final input in request.inputs) {
      final copy = _copies[input];
      if (copy == null) return null;
      images.add(copy.$1);
      infos.add(copy.$2);
    }
    final scene = QuickLiveScene.of(build(infos), [for (final i in images) Size(i.width.toDouble(), i.height.toDouble())]);
    if (scene == null || (scene.resizes && !quickLiveResizerLoaded)) return null;
    return (scene: scene, images: images);
  }

  /// Opens the photo on screen, then previews it.
  Future<void> _loadCurrent() async {
    final scheduler = _scheduler;
    if (scheduler == null || _photos.isEmpty) return;
    final photo = _photos[_current];
    setState(() {
      _info = null;
      _infoFailed = false;
      _preview = null;
      _previewError = null;
    });
    if (_coloursOf != photo) {
      _coloursOf = null;
      _photoColours.value = const [];
    }
    try {
      final info = await (widget.spec.inspect(photo) ?? scheduler.info(photo));
      if (!mounted || _photos.isEmpty || _photos[_current] != photo) return;
      setState(() {
        _info = info;
        if (widget.spec.readsAllPhotos) _infos[photo] = info;
        // The first photo's facts pick the starting settings (Convert: a JPEG starts as PNG).
        if (!_seeded && !_touched) {
          _settings = widget.spec.initialSettings(_context);
          _output = widget.spec.initialOutput(_context);
        }
        _seeded = true;
      });
      _requestPreview();
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _infoFailed = true;
        if (widget.spec.readsAllPhotos) _unreadable.add(photo);
        _previewError = quickToolFailureReason(e is ImageEngineException ? e.code : ImageErrorCode.invalid);
      });
    }
    unawaited(_readAll());
  }

  /// Reads what every photo says about itself, one file at a time (a tool that reads them all).
  Future<void> _readAll() async {
    final scheduler = _scheduler;
    if (scheduler == null || !widget.spec.readsAllPhotos) return;
    for (final photo in List.of(_photos)) {
      if (_infos.containsKey(photo) || _unreadable.contains(photo)) continue;
      try {
        final info = await (widget.spec.inspect(photo) ?? scheduler.describe(photo));
        if (!mounted) return;
        setState(() => _infos[photo] = info);
      } on Object {
        if (!mounted) return;
        setState(() => _unreadable.add(photo));
      }
      _requestPreview();
    }
  }

  /// Asks for the preview of the settings shown; false when none is asked for.
  bool _requestPreview() {
    final scheduler = _scheduler;
    if (scheduler == null || _info == null || _phase != _Phase.editing) return false;
    final request = widget.spec.preview(_context, _settings, _output);
    _requested = (_settings, _output);
    if (request == null) return false;
    scheduler.request(request);
    return true;
  }

  void _setSettings(S settings) {
    setState(() {
      _settings = settings;
      _touched = true;
    });
    // While a finger moves something the live layer draws it; the engine renders when it lifts.
    if (_liveCount == 0) _requestPreview();
  }

  void _setOutput(QuickOutputSettings output) {
    setState(() {
      _output = output;
      _touched = true;
    });
    _requestPreview();
  }

  /// Moves the photo at [from] to [to] (its index once moved).
  void _reorder(int from, int to) {
    if (from == to || _phase != _Phase.editing) return;
    final current = _photos[_current];
    setState(() {
      _photos = [..._photos];
      _photos.insert(to, _photos.removeAt(from));
      _current = _photos.indexOf(current);
      _touched = true;
    });
    _requestPreview();
  }

  /// Replaces the photo on screen (a tool that already has as many photos as it takes).
  Future<void> _change() async {
    final pick = ref.read(quickToolsPortProvider).pick;
    if (pick == null) return;
    final picked = await pick(context, title: 'Choose a photo', multiple: false, accepts: widget.tool.accepts);
    if (!mounted || picked.isEmpty || _photos.contains(picked.first)) return;
    setState(() => _photos = [..._photos]..[_current] = picked.first);
    unawaited(_loadCurrent());
  }

  void _select(int index) {
    if (index == _current || _phase != _Phase.editing) return;
    setState(() => _current = index);
    unawaited(_loadCurrent());
  }

  Future<void> _add() async {
    final pick = ref.read(quickToolsPortProvider).pick;
    if (pick == null) return;
    final single = !widget.tool.inputs.multiple;
    final picked = await pick(
      context,
      title: switch (widget.tool.accepts) {
        QuickToolAccepts.photos => single ? 'Choose a photo' : 'Add photos',
        QuickToolAccepts.pdfs => single ? 'Choose a PDF' : 'Add PDFs',
      },
      multiple: !single,
      accepts: widget.tool.accepts,
    );
    if (!mounted || picked.isEmpty) return;
    if (single) {
      setState(() {
        _photos = [picked.first];
        _current = 0;
      });
    } else {
      final known = _photos.toSet();
      final max = widget.tool.inputs.max;
      final added = [for (final p in picked) if (known.add(p)) p];
      setState(() {
        _photos = [..._photos, ...added];
        if (max != null && _photos.length > max) _photos = _photos.sublist(_photos.length - max);
        _current = math.min(_current, _photos.length - 1);
      });
    }
    unawaited(_loadCurrent());
  }

  void _remove() {
    if (_photos.length <= widget.tool.inputs.min) return;
    final removed = _photos[_current];
    setState(() {
      _photos = [..._photos]..removeAt(_current);
      _current = math.min(_current, _photos.length - 1);
    });
    unawaited(_scheduler?.release(keep: widget.spec.readsAllPhotos ? _photos : [_photos[_current]]));
    if (removed != _photos[_current]) unawaited(_loadCurrent());
  }

  Future<void> _start() async {
    final engine = _engine;
    final scheduler = _scheduler;
    final target = _targetIn(_targets);
    if (engine == null || scheduler == null || target == null || _phase != _Phase.editing) return;
    final port = ref.read(quickToolsPortProvider);
    final photos = List.of(_photos);
    final jobs = widget.spec.jobs(_context, _settings, _output);
    if (jobs.isEmpty) return;
    setState(() {
      _phase = _Phase.running;
      _cancelling = false;
      _progress = QuickToolProgress(0, jobs.length);
    });
    // Previews hold their sources open: close them before full-size work.
    await scheduler.release();
    Directory? dir;
    try {
      // Synchronous, like the runner's file steps (widget tests run inside a fake clock).
      dir = Directory.systemTemp.createTempSync('dovo_photo_tool_');
      final run = _run = QuickToolRun(engine: engine, photos: photos, jobs: jobs, directory: dir.path);
      final result = await run.run(onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      });
      _run = null;
      if (!mounted || result.cancelled) return;
      setState(() => _phase = _Phase.saving);
      final note = result.outputs.isEmpty ? null : await widget.spec.afterRun(context, _context, _settings, result);
      if (!mounted) return;
      final outcome = await saveQuickToolOutputs(port, result.outputs, photos, target);
      if (!mounted) return;
      setState(() => _phase = _Phase.editing);
      final done = await showQuickToolResult(context, result: result, outcome: outcome, photos: photos, port: port, note: note);
      if (done && mounted) {
        Navigator.of(context).maybePop();
        return;
      }
    } on Object {
      if (mounted) DovoToast.show(context, 'The photos couldn’t be processed. Try again.', kind: DovoToastKind.error);
    } finally {
      _run = null;
      if (dir != null) _deleteFolder(dir);
      if (mounted) {
        if (_phase != _Phase.editing) setState(() => _phase = _Phase.editing);
        _requestPreview();
      }
    }
  }

  void _cancel() {
    final run = _run;
    if (run == null || _cancelling) return;
    setState(() => _cancelling = true);
    run.cancel();
  }

  List<QuickSaveTarget> get _targets => quickSaveTargets(ref.read(quickToolsPortProvider));

  /// The place picked, else the tool's preferred one, else the first of [targets].
  QuickSaveTarget? _targetIn(List<QuickSaveTarget> targets) {
    if (_target case final t? when targets.contains(t)) return t;
    if (widget.spec.preferredTarget case final t? when targets.contains(t)) return t;
    return targets.firstOrNull;
  }

  List<QuickOutputFormat> _formats(QuickOutputPanel panel) {
    final allowed = panel.allowed;
    return [
      for (final f in QuickOutputFormat.available(_engine?.features ?? ImageFeatures.none))
        if (allowed == null || allowed.contains(f)) f,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final port = ref.watch(quickToolsPortProvider);
    final tool = widget.tool;
    final editing = _phase == _Phase.editing;
    return PopScope(
      canPop: editing,
      child: Scaffold(
        backgroundColor: DovoColors.background,
        body: DovoLibraryFrame(
          topBar: DovoLibraryTopBar(
            title: tool.title,
            subtitle: tool.description,
            onBack: editing ? () => Navigator.of(context).maybePop() : null,
          ),
          body: _engine == null ? _unavailable(context) : QuickToolScope(link: this, child: _body(context, port, editing)),
        ),
      ),
    );
  }

  Widget _unavailable(BuildContext context) => SafeArea(
        top: false,
        child: Center(
          child: Padding(
            padding: DovoSpacing.pageInsets(MediaQuery.sizeOf(context).width),
            child: const DovoEmptyState(
              icon: DovoIcons.photoOff,
              title: 'Not available here',
              message: 'Photo tools need Dovo’s image engine, which this device doesn’t have.',
            ),
          ),
        ),
      );

  Widget _body(BuildContext context, QuickToolsPort port, bool editing) {
    final spec = widget.spec;
    final panel = spec.outputPanelFor(_settings);
    final targets = quickSaveTargets(port);
    final target = _targetIn(targets);
    final ctx = _context;
    final options = spec.options(context, ctx, _settings, _setSettings);
    final previewHeight = (MediaQuery.sizeOf(context).height * 0.38).clamp(200.0, 440.0);
    final card = QuickPreviewView(
      preview: _preview,
      busy: _previewBusy,
      error: _previewError,
      height: previewHeight,
      live: _liveView(),
      pick: _pick,
    );
    final preview = spec.previewView(context, ctx, _settings, _setSettings, card) ?? card;
    final media = MediaQuery.of(context);
    return Column(
      children: [
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final insets = DovoSpacing.pageInsets(constraints.maxWidth);
              _fitPreview(constraints.maxWidth * previewHeight * media.devicePixelRatio * media.devicePixelRatio);
              return AbsorbPointer(
                absorbing: !editing,
                // Chip rows scroll over the page insets to the screen's edges.
                child: DovoStripBleed(
                  padding: insets.left,
                  child: DovoFrameScrollView(
                    controller: _scroll,
                    padding: const EdgeInsets.only(bottom: DovoSpacing.lg),
                    children: [
                      // Edge to edge right under the title bar; the settings keep the page insets.
                      preview,
                      const SizedBox(height: DovoSpacing.md),
                      // Each setting is its own lazily built item, in the page insets.
                      for (final setting in <Widget>[
                        ..._photoRows(port),
                        if (options != null) ...[options, const SizedBox(height: DovoSpacing.xs)],
                        if (panel != null)
                          QuickOutputPanelView(
                            panel: panel,
                            settings: _output,
                            formats: _formats(panel),
                            hasLocation: _info?.hasLocation ?? false,
                            current: switch (_info) {
                              final info? => _output.formatFor(info),
                              null => null,
                            },
                            estimate: _preview?.estimatedBytes,
                            onChanged: editing ? _setOutput : null,
                          ),
                        if (target != null)
                          QuickSaveTargetRow(
                            targets: targets,
                            selected: target,
                            port: port,
                            onChanged: editing ? (t) => setState(() => _target = t) : null,
                          ),
                      ])
                        Padding(padding: EdgeInsets.only(left: insets.left, right: insets.right), child: setting),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        _bottomBar(context, target),
      ],
    );
  }

  /// Sizes previews to the band: at most its pixels, at most [quickPreviewMaxPixels].
  void _fitPreview(double pixels) {
    final scheduler = _scheduler;
    if (scheduler == null || !pixels.isFinite) return;
    final fitted = pixels.round().clamp(1 << 18, quickPreviewMaxPixels);
    if ((fitted - scheduler.maxPixels).abs() < scheduler.maxPixels ~/ 8) return;
    scheduler.maxPixels = fitted;
    // A different band size (rotation, a split view): the next frame asks again at that size.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _requestPreview();
    });
  }

  List<Widget> _photoRows(QuickToolsPort port) {
    final tool = widget.tool;
    final multiple = tool.inputs.multiple;
    final count = _photos.length;
    final canRemove = multiple && count > tool.inputs.min;
    final full = tool.inputs.max != null && count >= tool.inputs.max!;
    final canAdd = port.pick != null && (!full || !multiple);
    // A tool that holds as many photos as it takes (Compare's two) changes the one on screen.
    final canChange = port.pick != null && multiple && full;
    return [
      // As tall as its link, whether the link shows or not, so the strip never jumps.
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: DovoControlSizes.compact),
        child: Row(
          children: [
            Expanded(
              child: Text(
                multiple ? quickPhotoCount(count) : (_photos.firstOrNull?.name ?? 'Photo'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: DovoFlowText.section,
              ),
            ),
            if (canRemove) DovoButton.text(key: QuickToolKeys.remove, label: 'Remove', size: DovoButtonSize.sm, onPressed: _remove),
            if (!multiple && canAdd) DovoButton.text(key: QuickToolKeys.add, label: 'Change', size: DovoButtonSize.sm, onPressed: () => unawaited(_add())),
            if (canChange) DovoButton.text(key: QuickToolKeys.change, label: 'Change', size: DovoButtonSize.sm, onPressed: () => unawaited(_change())),
          ],
        ),
      ),
      if (multiple) ...[
        QuickPhotoStrip(
          photos: _photos,
          current: _current,
          onSelect: _select,
          thumbnail: port.thumbnail,
          onAdd: canAdd ? () => unawaited(_add()) : null,
          onReorder: widget.spec.reorderable && count > 1 ? _reorder : null,
        ),
        const SizedBox(height: DovoSpacing.sm),
      ] else
        const SizedBox(height: DovoSpacing.xs),
    ];
  }

  Widget _bottomBar(BuildContext context, QuickSaveTarget? target) {
    final insets = DovoSpacing.pageInsets(MediaQuery.sizeOf(context).width);
    final bottom = MediaQuery.paddingOf(context).bottom;
    // Nothing to run (a tool still working out what it makes) leaves the button off.
    final ready = (_info != null || _infoFailed) && _allRead && _photos.isNotEmpty && widget.spec.jobs(_context, _settings, _output).isNotEmpty;
    final Widget child = switch (_phase) {
      _Phase.editing => DovoButton.primary(
          key: QuickToolKeys.run,
          label: widget.spec.actionLabel(_photos.length),
          expand: true,
          onPressed: ready && target != null ? () => unawaited(_start()) : null,
        ),
      _Phase.running => QuickRunProgress(
          label: _cancelling
              ? 'Cancelling…'
              : _progress.total <= 1
                  ? '${widget.spec.runningLabel}…'
                  : '${widget.spec.runningLabel} ${math.min(_progress.done + 1, _progress.total)} of ${_progress.total}…',
          fraction: _progress.fraction,
          onCancel: _cancelling ? null : _cancel,
        ),
      _Phase.saving => Row(
          children: [
            const DovoSpinner(size: 20, semanticLabel: 'Saving'),
            const SizedBox(width: DovoSpacing.sm),
            Text('Saving…', style: DovoTextStyles.bodySecondary),
          ],
        ),
    };
    // A bar on the screen's bottom edge: toasts show above it.
    return DovoBottomChrome(
      child: DecoratedBox(
        decoration: const BoxDecoration(
          color: DovoColors.background,
          border: Border(top: BorderSide(color: DovoColors.barSeparator, width: DovoBorders.width)),
        ),
        child: Padding(
          padding: insets.copyWith(top: DovoSpacing.md, bottom: math.max(bottom, DovoSpacing.md)),
          child: child,
        ),
      ),
    );
  }
}

void _deleteFolder(Directory dir) {
  try {
    dir.deleteSync(recursive: true);
  } on FileSystemException {
    // Already gone.
  }
}
