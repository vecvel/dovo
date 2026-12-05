// Remove background (ENGINE_TODO §3D photo tools): the subject of one or many photos kept on a
// clear background, white, a colour or a green screen, with an optional soft edge and the edge
// moved in or out; or, in signature mode, a photo of a signature on paper made into clear ink
// cropped to the ink and added to Saved signatures, so it can be placed when signing PDFs.
//
// The subject comes from the system (the engine's ImageSubject, shown only where the engine finds
// subjects). A soft or moved edge is a matte made from the subject, blurred and levelled, handed
// back to the chain as an input. A signature's matte is the photo's lightness with the paper
// evened out and levelled at a threshold measured on a small copy (background_mattes.dart): engine
// operations, not the subject finder, which knows nothing of ink. Signature mode works on the
// photo on screen; the other modes on every photo.

import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_render/image.dart';

import '../kit/quick_tool.dart';
import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_output.dart';
import '../kit/quick_tool_preview.dart';
import '../kit/quick_tool_run.dart';
import '../kit/quick_tool_screen.dart';
import '../kit/quick_tool_spec.dart';
import '../kit/quick_tool_widgets.dart';
import 'background_mattes.dart';

/// Remove background, for the catalog: where the engine finds subjects.
const removeBackgroundTool = QuickToolDefinition(
  id: QuickToolId.removeBackground,
  title: 'Remove background',
  description: 'Clear, white, colour or signature',
  icon: DovoIcons.removeBackground,
  keywords: ['background', 'cut out', 'cutout', 'subject', 'transparent', 'erase', 'green screen', 'chroma', 'signature', 'sticker'],
  needs: _findsSubjects,
  builder: _screen,
);

bool _findsSubjects(ImageFeatures features) => features.subject;

Widget _screen(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) =>
    QuickToolScreen<RemoveBackgroundSettings>(tool: tool, spec: const RemoveBackgroundSpec(), inputs: inputs);

/// Adds a clear PNG to the PDF Sign tool's Saved signatures.
typedef SavedSignatureAdder = Future<void> Function(Uint8List png);

/// Saved signatures, where signing PDFs is wired; null hides "Add to Saved signatures".
final savedSignatureAdderProvider = Provider<SavedSignatureAdder?>((ref) => null, name: 'savedSignatureAdderProvider');

/// What goes behind the subject.
enum BackgroundMode {
  /// Nothing: clear.
  clear('Clear'),

  /// White.
  white('White'),

  /// A colour.
  colour('Colour'),

  /// Chroma green, for keying in a video editor.
  greenScreen('Green screen'),

  /// A signature on paper: clear paper, the ink kept.
  signature('Signature');

  const BackgroundMode(this.label);

  /// The chip label.
  final String label;
}

/// A signature's ink colour.
enum SignatureInkColour {
  /// As photographed.
  original('Original', null),

  /// Black.
  black('Black', 0xFF111111),

  /// Dark blue.
  blue('Blue', 0xFF1A2F8A);

  const SignatureInkColour(this.label, this.argb);

  /// The chip label.
  final String label;

  /// The colour (null: the photo's own).
  final int? argb;
}

/// The chroma green of a green screen (#00B140).
const int greenScreenColour = 0xFF00B140;

/// Remove background's settings.
@immutable
final class RemoveBackgroundSettings {
  /// The settings; [softness] 0 to 10 and [refine] -10 to 10.
  const RemoveBackgroundSettings({
    this.mode = BackgroundMode.clear,
    this.colour = 0xFFDCE8F5,
    this.softness = 0,
    this.refine = 0,
    this.ink = SignatureInkColour.original,
    this.addToSignatures = true,
  });

  /// What goes behind.
  final BackgroundMode mode;

  /// The colour behind in [BackgroundMode.colour] (ARGB).
  final int colour;

  /// How soft the edge is, 0 (sharp) to 10.
  final int softness;

  /// The edge moved in (negative) or out; for a signature, fainter strokes kept (positive).
  final int refine;

  /// A signature's ink.
  final SignatureInkColour ink;

  /// Whether a signature is also added to Saved signatures.
  final bool addToSignatures;

  /// A copy with the fields given.
  RemoveBackgroundSettings copyWith({BackgroundMode? mode, int? colour, int? softness, int? refine, SignatureInkColour? ink, bool? addToSignatures}) =>
      RemoveBackgroundSettings(
        mode: mode ?? this.mode,
        colour: colour ?? this.colour,
        softness: softness ?? this.softness,
        refine: refine ?? this.refine,
        ink: ink ?? this.ink,
        addToSignatures: addToSignatures ?? this.addToSignatures,
      );

  /// The colour behind the subject, or null for clear (and signatures).
  int? get behind => switch (mode) {
        BackgroundMode.white => 0xFFFFFFFF,
        BackgroundMode.colour => colour,
        BackgroundMode.greenScreen => greenScreenColour,
        BackgroundMode.clear || BackgroundMode.signature => null,
      };

  @override
  bool operator ==(Object other) =>
      other is RemoveBackgroundSettings &&
      other.mode == mode &&
      other.colour == colour &&
      other.softness == softness &&
      other.refine == refine &&
      other.ink == ink &&
      other.addToSignatures == addToSignatures;

  @override
  int get hashCode => Object.hash(mode, colour, softness, refine, ink, addToSignatures);
}

/// Keys of Remove background's parts (tests).
abstract final class RemoveBackgroundKeys {
  /// A background chip.
  static ValueKey<String> mode(BackgroundMode m) => ValueKey('remove-background-mode-${m.name}');

  /// The colour swatch.
  static const colour = ValueKey('remove-background-colour');

  /// The sliders.
  static const softness = ValueKey('remove-background-softness');
  static const refine = ValueKey('remove-background-refine');

  /// An ink chip.
  static ValueKey<String> ink(SignatureInkColour c) => ValueKey('remove-background-ink-${c.name}');

  /// "Add to Saved signatures".
  static const addToSignatures = ValueKey('remove-background-add-to-signatures');
}

ImageColour _colour(int argb) => ImageColour(((argb >> 16) & 0xFF) / 255, ((argb >> 8) & 0xFF) / 255, (argb & 0xFF) / 255);

/// Remove background's logic.
final class RemoveBackgroundSpec extends QuickToolSpec<RemoveBackgroundSettings> {
  /// The spec.
  const RemoveBackgroundSpec();

  static const _formats = {QuickOutputFormat.png, QuickOutputFormat.heic, QuickOutputFormat.jpeg};

  @override
  RemoveBackgroundSettings initialSettings(QuickToolContext context) => const RemoveBackgroundSettings();

  @override
  QuickOutputSettings initialOutput(QuickToolContext context) => const QuickOutputSettings(format: QuickOutputFormat.png);

  @override
  QuickOutputPanel? get outputPanel => const QuickOutputPanel(allowed: _formats);

  // A signature is always a clear PNG: the Sign tool places PNGs.
  @override
  QuickOutputPanel? outputPanelFor(RemoveBackgroundSettings settings) =>
      settings.mode == BackgroundMode.signature ? const QuickOutputPanel(formats: false, quality: false, details: false) : outputPanel;

  @override
  String actionLabel(int photos) => photos == 1 ? 'Remove background' : 'Remove $photos backgrounds';

  @override
  String get runningLabel => 'Removing';

  @override
  Widget? options(BuildContext context, QuickToolContext tool, RemoveBackgroundSettings settings, ValueChanged<RemoveBackgroundSettings> update) {
    final signature = settings.mode == BackgroundMode.signature;
    final canAdd = ProviderScope.containerOf(context, listen: false).read(savedSignatureAdderProvider) != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DovoExportOptionRow(
          label: 'Background',
          caption: _modeCaption(settings.mode, photos: tool.photos.length),
          child: DovoExportChoices(
            choices: [
              for (final m in BackgroundMode.values)
                DovoExportChoice(
                  key: RemoveBackgroundKeys.mode(m),
                  label: m.label,
                  selected: m == settings.mode,
                  onTap: () => update(settings.copyWith(mode: m)),
                ),
            ],
          ),
        ),
        if (settings.mode == BackgroundMode.colour)
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.md),
            child: Row(
              children: [
                Expanded(child: Text('Colour', style: DovoFlowText.section)),
                DovoColorField(
                  key: RemoveBackgroundKeys.colour,
                  label: 'Background colour',
                  color: Color(settings.colour),
                  onChanged: (c) => update(settings.copyWith(colour: c.toARGB32() | 0xFF000000)),
                ),
              ],
            ),
          ),
        if (signature)
          DovoExportOptionRow(
            label: 'Ink',
            child: DovoExportChoices(
              choices: [
                for (final c in SignatureInkColour.values)
                  DovoExportChoice(
                    key: RemoveBackgroundKeys.ink(c),
                    label: c.label,
                    selected: c == settings.ink,
                    onTap: () => update(settings.copyWith(ink: c)),
                  ),
              ],
            ),
          ),
        QuickSliderRow(
          key: RemoveBackgroundKeys.softness,
          label: 'Soft edge',
          value: settings.softness.toDouble(),
          min: 0,
          max: 10,
          divisions: 10,
          valueText: settings.softness == 0 ? 'Off' : '${settings.softness}',
          onChanged: (v) => update(settings.copyWith(softness: v.round())),
        ),
        QuickSliderRow(
          key: RemoveBackgroundKeys.refine,
          label: signature ? 'Faint strokes' : 'Refine edge',
          value: settings.refine.toDouble(),
          min: -10,
          max: 10,
          divisions: 20,
          valueText: settings.refine > 0 ? '+${settings.refine}' : settings.refine < 0 ? '−${-settings.refine}' : '0',
          caption: signature ? 'Right keeps fainter strokes; left clears more of the paper.' : 'Left trims the edge in; right takes in more around it.',
          onChanged: (v) => update(settings.copyWith(refine: v.round())),
        ),
        if (signature && canAdd)
          Padding(
            padding: const EdgeInsets.only(bottom: DovoSpacing.lg),
            child: DovoGroupedList(
              children: [
                DovoSwitchRow(
                  key: RemoveBackgroundKeys.addToSignatures,
                  title: 'Add to Saved signatures',
                  subtitle: 'Ready to place when you sign a PDF.',
                  value: settings.addToSignatures,
                  onChanged: (v) => update(settings.copyWith(addToSignatures: v)),
                ),
              ],
            ),
          ),
      ],
    );
  }

  @override
  QuickPreviewRequest? preview(QuickToolContext context, RemoveBackgroundSettings settings, QuickOutputSettings output) {
    final info = context.info;
    if (info == null) return null;
    final photo = context.photo;
    if (settings.mode == BackgroundMode.signature) return QuickPreviewRequest.built((c) => _signature(c, photo, settings));
    if (_refined(settings)) return QuickPreviewRequest.built((c) => _refinedSubject(c, photo, settings, output));
    return QuickPreviewRequest(inputs: [photo], chain: output.chainFor(info, ops: [const ImageSubject(), ..._behind(settings)]));
  }

  @override
  List<QuickToolJob> jobs(QuickToolContext context, RemoveBackgroundSettings settings, QuickOutputSettings output) {
    if (settings.mode == BackgroundMode.signature) {
      final photo = context.photo;
      return [
        QuickToolJob.built(
          inputs: [context.current],
          name: _outputName(photo.name, signature: true),
          builder: (c) => _signature(c, photo, settings),
        ),
      ];
    }
    return [
      for (var i = 0; i < context.photos.length; i++)
        if (_refined(settings))
          QuickToolJob.built(
            inputs: [i],
            name: _outputName(context.photos[i].name),
            builder: (c) => _refinedSubject(c, context.photos[i], settings, output),
          )
        else
          QuickToolJob.single(
            i,
            name: _outputName(context.photos[i].name),
            chain: (info) => output.chainFor(info, ops: [const ImageSubject(), ..._behind(settings)]),
          ),
    ];
  }

  @override
  Future<QuickRunNote?> afterRun(BuildContext context, QuickToolContext tool, RemoveBackgroundSettings settings, QuickToolRunResult result) async {
    if (settings.mode != BackgroundMode.signature || !settings.addToSignatures) return null;
    final add = ProviderScope.containerOf(context, listen: false).read(savedSignatureAdderProvider);
    if (add == null) return null;
    try {
      // Synchronous, like the runner's file steps (widget tests run inside a fake clock).
      await add(File(result.outputs.first.path).readAsBytesSync());
      return const QuickRunNote('Added to Saved signatures.');
    } on Object {
      return const QuickRunNote('The signature couldn’t be added to Saved signatures.', failed: true);
    }
  }
}

/// The new file's name without its extension: "beach cutout", "note signature".
String _outputName(String source, {bool signature = false}) {
  final name = quickToolOutputName(source, suffix: signature ? 'signature' : 'cutout', extension: 'x');
  return name.substring(0, name.length - 2);
}

String _modeCaption(BackgroundMode mode, {required int photos}) => switch (mode) {
      BackgroundMode.clear => 'The subject on a clear background; a JPEG gets white instead.',
      BackgroundMode.white => 'The subject on white.',
      BackgroundMode.colour => 'The subject on a colour you choose.',
      BackgroundMode.greenScreen => 'The subject on chroma green, for keying out in a video editor.',
      BackgroundMode.signature => photos > 1
          ? 'Clear ink from a photo of a signature on paper, cropped to the ink. Works on the photo on screen.'
          : 'Clear ink from a photo of a signature on paper, cropped to the ink.',
    };

bool _refined(RemoveBackgroundSettings s) => s.softness != 0 || s.refine != 0;

List<ImageOp> _behind(RemoveBackgroundSettings s) => [
      if (s.behind case final argb?) ImageShape(wholePicture, _colour(argb), paint: const ImagePaint(operator: ImageOperator.destinationOver)),
    ];

/// The subject with a soft or moved edge: its matte, at the size subjects are found at, blurred
/// and levelled, encoded and read back as input 1.
Future<QuickBuiltChain> _refinedSubject(QuickChainContext c, QuickToolInput photo, RemoveBackgroundSettings settings, QuickOutputSettings output) async {
  final source = await c.open(photo);
  final info = source.info;
  final (w, h) = fitPixels(info.displayWidth, info.displayHeight, subjectMattePixels);
  final edge = SubjectEdge.of(w > h ? w : h, softness: settings.softness, refine: settings.refine);
  final matte = ImageChain.input(ops: [
    const ImageOrient.upright(),
    if (w != info.displayWidth) ImageResize(w, h, filter: ImageResizeFilter.area),
    const ImageSubject(),
    // The subject in white over black: the matte as a picture.
    ImageShape(wholePicture, ImageColour.white, paint: const ImagePaint(operator: ImageOperator.sourceIn)),
    ImageShape(wholePicture, ImageColour.black, paint: const ImagePaint(operator: ImageOperator.destinationOver)),
    ...blurOps(w, h, edge.radius),
    ImageLut(levelsCube(edge.low, edge.high)),
  ]).savedAs(const ImageOutput(ImageFileFormat.png, effort: ImagePngEffort.fast, keep: ImageMetadataKeep.colourOnly));
  final made = await c.openBytes(await c.engine.encode(matte, [source], task: c.task));
  final chain = output.chainFor(info, ops: [const ImageMatte(1, source: ImageMatteSource.luminance), ..._behind(settings)]);
  return QuickBuiltChain(chain, [source, made]);
}

/// A signature: the ink's threshold and bounds measured on a small evened-out copy, then the photo
/// cropped to the ink (at most [signatureMaxSide] long), its matte made the same way at that size,
/// and the ink kept where the matte is dark.
Future<QuickBuiltChain> _signature(QuickChainContext c, QuickToolInput photo, RemoveBackgroundSettings settings) async {
  final source = await c.open(photo);
  final info = source.info;
  final (fw, fh) = (info.displayWidth, info.displayHeight);
  final (mw, mh) = fitPixels(fw, fh, signatureMeasurePixels);
  final small = <ImageOp>[const ImageOrient.upright(), if (mw != fw) ImageResize(mw, mh, filter: ImageResizeFilter.area)];
  final measured = await c.engine.preview(ImageChain.input(ops: [...small, ...evenedLightness(small, mw, mh)]), [source], maxPixels: mw * mh, task: c.task);
  final ink = measureSignatureInk(measured, shift: settings.refine * 0.02);
  final crop = ink.cropOf(fw, fh);
  final (ow, oh) = fitSide(crop.width, crop.height, signatureMaxSide);
  final base = <ImageOp>[const ImageOrient.upright(), crop, if (ow != crop.width) ImageResize(ow, oh)];
  final ramp = 0.08 + settings.softness * 0.03;
  final matte = ImageChain.input(ops: [
    ...base,
    ...evenedLightness(base, ow, oh),
    ImageLut(levelsCube(ink.threshold - ramp * 2 / 3, ink.threshold + ramp / 3)),
  ]).savedAs(const ImageOutput(ImageFileFormat.png, effort: ImagePngEffort.fast, keep: ImageMetadataKeep.colourOnly));
  final made = await c.openBytes(await c.engine.encode(matte, [source], task: c.task));
  final chain = ImageChain.input(ops: [
    ...base,
    if (settings.ink.argb case final argb?) ImageShape(wholePicture, _colour(argb)),
    const ImageMatte(1, source: ImageMatteSource.luminance, invert: true),
  ]).savedAs(const ImageOutput(ImageFileFormat.png, keep: ImageMetadataKeep.colourOnly));
  return QuickBuiltChain(chain, [source, made]);
}
