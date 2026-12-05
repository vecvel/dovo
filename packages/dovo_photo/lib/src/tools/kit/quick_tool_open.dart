// Opening a photo tool on photos already chosen: from the viewer's ⋯ menu (the photo on screen) or
// the library's selection bar (the selected photos). [showQuickToolChooser] lists the tools that
// take that many photos, grouped as in the hub; [openQuickTool] pushes a tool's screen.

import 'dart:async';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show MaterialPageRoute;

import 'quick_tool.dart';
import 'quick_tool_input.dart';

/// Pushes [tool]'s screen on [inputs].
Future<void> openQuickTool(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) {
  final builder = tool.builder;
  if (builder == null || inputs.isEmpty) return Future<void>.value();
  return Navigator.of(context, rootNavigator: true).push<void>(
    MaterialPageRoute<void>(builder: (context) => builder(context, tool, inputs)),
  );
}

/// The tools of [tools] that take [count] photos.
List<QuickToolDefinition> quickToolsFor(List<QuickToolDefinition> tools, int count) =>
    [for (final t in tools) if (t.builder != null && t.id.section == QuickToolSection.photo && t.inputs.accepts(count)) t];

/// Asks which of [tools] to run on [inputs], then opens it. Nothing shows when none takes them.
Future<void> showQuickToolChooser(BuildContext context, List<QuickToolDefinition> tools, List<QuickToolInput> inputs) async {
  final offered = quickToolsFor(tools, inputs.length);
  if (offered.isEmpty) return;
  final chosen = await showDovoSheet<QuickToolDefinition>(
    context,
    title: 'Photo tools',
    builder: (sheetContext) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          inputs.length == 1 ? 'For this photo' : 'For ${inputs.length} photos',
          style: DovoTextStyles.bodySecondary,
        ),
        const SizedBox(height: DovoSpacing.md),
        Flexible(
          child: SingleChildScrollView(
            child: DovoGroupedList(
              children: [
                for (final tool in offered)
                  DovoListTile(
                    key: ValueKey('quick-tool-choose-${tool.id.name}'),
                    leading: DovoIconTile(tool.icon),
                    title: tool.title,
                    subtitle: tool.description,
                    showChevron: true,
                    borderRadius: BorderRadius.zero,
                    semanticLabel: '${tool.title}, ${tool.description}',
                    onTap: () => Navigator.of(sheetContext).pop(tool),
                  ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
  if (chosen == null || !context.mounted) return;
  await openQuickTool(context, chosen, inputs);
}
