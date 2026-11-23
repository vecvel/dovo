// OWNER: VED-01
//
// The bottom tool tray of Still Photo Mode (ARCH v1.2 §6.1, VED plan §6.1, D-130): Crop, Tone, HSL,
// Curves, Beauty, Masks, Text, Presets, in `PhotoToolId.trayOrder`.
//
// * Gating (hidden, not disabled; ARCH v1.2 §3): a tool shows only when the build and the device
//   offer it ([PhotoToolGate]) and a later ticket has filled its panel slot
//   ([photoToolPanelSlots]). Beauty needs `DANAVIEW_BEAUTY` (and a supported editor device; VED-26
//   adds the Beauty pack and `beautyTier` once INT-102 reports them). An unsupported device shows no
//   tool at all (the launcher's device gate normally stops before the screen opens).
// * Slots: each tool's panel is a [PhotoToolPanelBuilder] registered in [photoToolPanelSlots] by
//   the ticket that builds it (VED-06 Tone, VED-07 HSL, VED-08 Curves, VED-09 Crop, VED-10 Masks,
//   VED-11 Text, VED-12 Presets, VED-26 Beauty), one `// EXTENDED: <ticket>` line each. Tests and
//   the app root may replace the map through [photoToolPanelsProvider].
// * Layout: the kit-style [ToolTile]s of the timeline strip (UX-16) at [PhotoToolTray.height]. When
//   every tile fits they sit centred in one row (no sparse list on wide screens); otherwise the row
//   scrolls horizontally, clipped to the tray. Only the open tool carries a fill; no hover or press
//   effect (owner rule). Tiles are at least 44 px tall and carry their full name as the semantics
//   label.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart' show EditorCapabilities;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../app/editor_launcher.dart' show PhotoEditorSession;
import '../../app/flags_v12.dart';
import '../contracts/tool_ids.dart';
import '../toolbar/tool_tile.dart';

/// Builds the panel of one photo tool for the open [session] (the slot a later ticket fills).
///
/// See ARCH v1.2 §6.1.
typedef PhotoToolPanelBuilder = Widget Function(BuildContext context, PhotoEditorSession session);

/// The panel slots of the photo tray, filled by the tickets that build the tools. A tool without
/// an entry is hidden.
///
/// See ARCH v1.2 §6.1, BUILD_PLAN v1.2 VED-01.
const Map<PhotoToolId, PhotoToolPanelBuilder> photoToolPanelSlots = <PhotoToolId, PhotoToolPanelBuilder>{
  // PhotoToolId.crop: VED-09
  // PhotoToolId.tone: VED-06
  // PhotoToolId.hsl: VED-07
  // PhotoToolId.curves: VED-08
  // PhotoToolId.beauty: VED-26
  // PhotoToolId.masks: VED-10
  // PhotoToolId.text: VED-11
  // PhotoToolId.presets: VED-12
};

/// The panel slots the photo screen reads (default [photoToolPanelSlots]).
///
/// See ARCH v1.2 §6.1.
final photoToolPanelsProvider = Provider<Map<PhotoToolId, PhotoToolPanelBuilder>>(
  (ref) => photoToolPanelSlots,
  name: 'photoToolPanelsProvider',
);

/// Labels and icons of the photo tools (the strings of Still Photo Mode's tray).
///
/// See VED plan §6.1.
abstract final class PhotoToolMeta {
  /// The tray label of [tool].
  static String label(PhotoToolId tool) => switch (tool) {
        PhotoToolId.crop => 'Crop',
        PhotoToolId.tone => 'Tone',
        PhotoToolId.hsl => 'HSL',
        PhotoToolId.curves => 'Curves',
        PhotoToolId.beauty => 'Beauty',
        PhotoToolId.masks => 'Masks',
        PhotoToolId.text => 'Text',
        PhotoToolId.presets => 'Presets',
      };

  /// The full name of [tool] (tooltip and semantics).
  static String semanticLabel(PhotoToolId tool) => switch (tool) {
        PhotoToolId.crop => 'Crop and straighten',
        PhotoToolId.tone => 'Tone',
        PhotoToolId.hsl => 'Colour mixer (HSL)',
        PhotoToolId.curves => 'Curves',
        PhotoToolId.beauty => 'Beauty and retouching',
        PhotoToolId.masks => 'Masks',
        PhotoToolId.text => 'Text and stickers',
        PhotoToolId.presets => 'Presets',
      };

  /// The icon of [tool]. Curves has no icon of its own yet and borrows the S-curve of `ramp`.
  static IconData icon(PhotoToolId tool) => switch (tool) {
        PhotoToolId.crop => DanaviewIcons.crop,
        PhotoToolId.tone => DanaviewIcons.colour,
        PhotoToolId.hsl => DanaviewIcons.adjust,
        PhotoToolId.curves => DanaviewIcons.ramp,
        PhotoToolId.beauty => DanaviewIcons.beauty,
        PhotoToolId.masks => DanaviewIcons.mask,
        PhotoToolId.text => DanaviewIcons.textTool,
        PhotoToolId.presets => DanaviewIcons.palette,
      };
}

/// Which photo tools the build and the device offer (ARCH v1.2 §3: unsupported tools are hidden,
/// not disabled).
///
/// See ARCH v1.2 §6.1, D-130.
@immutable
final class PhotoToolGate {
  /// Creates a gate. [unsupported] lists tools the device can't run.
  const PhotoToolGate({required this.beauty, this.editorSupported = true, this.unsupported = const {}});

  /// The gate of a device with [caps] (null while they load: the launcher already checked the
  /// device gate) in a build whose `DANAVIEW_BEAUTY` is [beauty] (default: the effective flag).
  factory PhotoToolGate.of(EditorCapabilities? caps, {bool? beauty}) => PhotoToolGate(
        beauty: beauty ?? EditorFlagsV12.beautyEnabled,
        editorSupported: caps?.supported ?? true,
      );

  /// `DANAVIEW_BEAUTY`.
  final bool beauty;

  /// Whether the device runs the editor engine at all (stills render through it).
  final bool editorSupported;

  /// Tools the device can't run.
  final Set<PhotoToolId> unsupported;

  /// Whether [tool] may show.
  bool allows(PhotoToolId tool) {
    if (!editorSupported || unsupported.contains(tool)) return false;
    if (tool.needsBeauty && !beauty) return false;
    return true;
  }

  /// The tools of the tray: allowed by this gate and with a filled slot in [panels], in tray order.
  List<PhotoToolId> visibleTools(Map<PhotoToolId, PhotoToolPanelBuilder> panels) => [
        for (final tool in PhotoToolId.tray(beauty: beauty))
          if (allows(tool) && panels.containsKey(tool)) tool,
      ];

  @override
  bool operator ==(Object other) =>
      other is PhotoToolGate &&
      other.beauty == beauty &&
      other.editorSupported == editorSupported &&
      other.unsupported.length == unsupported.length &&
      other.unsupported.containsAll(unsupported);

  @override
  int get hashCode => Object.hash(beauty, editorSupported, Object.hashAllUnordered(unsupported));

  @override
  String toString() => 'PhotoToolGate(beauty: $beauty, supported: $editorSupported, unsupported: ${unsupported.map((t) => t.name).join(',')})';
}

/// The bottom tool tray of Still Photo Mode.
///
/// See ARCH v1.2 §6.1, VED plan §6.1.
class PhotoToolTray extends StatelessWidget {
  /// Creates the tray of [tools]; [selected] is the open tool.
  const PhotoToolTray({super.key, required this.tools, required this.selected, required this.onSelect});

  /// Height of the tray (tiles are this tall minus the vertical padding, ≥ 44 px).
  static const double height = 64;

  /// Vertical padding around the tiles.
  static const double verticalPadding = 4;

  /// Space between tiles.
  static const double gap = 2;

  /// The tools shown, in tray order.
  final List<PhotoToolId> tools;

  /// The open tool, or null.
  final PhotoToolId? selected;

  /// Opens [tool] (or closes it when it is already open).
  final ValueChanged<PhotoToolId> onSelect;

  /// The key of [tool]'s tile.
  static ValueKey<String> tileKey(PhotoToolId tool) => ValueKey('photo.tool.${tool.name}');

  @override
  Widget build(BuildContext context) {
    if (tools.isEmpty) return const SizedBox.shrink();
    final textScaler = MediaQuery.textScalerOf(context);
    const tileHeight = height - 2 * verticalPadding;
    final widths = [for (final tool in tools) ToolTile.widthFor(PhotoToolMeta.label(tool), textScaler)];
    final total = widths.fold<double>(0, (a, b) => a + b) + gap * (tools.length - 1);
    final tiles = [
      for (var i = 0; i < tools.length; i++)
        Padding(
          padding: EdgeInsets.only(left: i == 0 ? 0 : gap),
          child: ToolTile(
            key: tileKey(tools[i]),
            height: tileHeight,
            width: widths[i],
            data: ToolTileData(
              key: 'photo.${tools[i].name}',
              label: PhotoToolMeta.label(tools[i]),
              tooltip: PhotoToolMeta.semanticLabel(tools[i]),
              icon: PhotoToolMeta.icon(tools[i]),
              selected: selected == tools[i],
              onTap: () => onSelect(tools[i]),
            ),
          ),
        ),
    ];
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: PhotoTrayStrings.trayLabel,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          color: DanaviewColors.background,
          border: Border(top: DanaviewBorders.subtle),
        ),
        child: SizedBox(
          height: height,
          child: LayoutBuilder(
            builder: (context, constraints) {
              const side = DanaviewSpacing.sm;
              final fits = total + 2 * side <= constraints.maxWidth;
              if (fits) {
                return Center(child: Row(mainAxisSize: MainAxisSize.min, children: tiles));
              }
              return ClipRect(
                child: SingleChildScrollView(
                  key: const ValueKey('photo.tray.scroll'),
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: side, vertical: verticalPadding),
                  child: Row(children: tiles),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Copy of the tray.
///
/// See VED plan §6.1.
abstract final class PhotoTrayStrings {
  /// Semantics label of the tray.
  static const String trayLabel = 'Photo tools';
}
