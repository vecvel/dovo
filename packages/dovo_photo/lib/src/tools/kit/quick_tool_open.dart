// Opening a photo tool on photos already chosen: from the viewer's ⋯ menu (the photo on screen) or
// the library's selection bar (the selected photos). [showQuickToolChooser] lists the tools that
// take that many photos, in hub order, with the ones the app shell runs (Rotate photo, Photos to
// PDF); [openQuickTool] pushes a tool's screen.

import 'dart:async';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart' show MaterialPageRoute;

import 'quick_tool.dart';
import 'quick_tool_input.dart';
import 'quick_tool_port.dart';

/// Pushes [tool]'s screen on [inputs].
Future<void> openQuickTool(BuildContext context, QuickToolDefinition tool, List<QuickToolInput> inputs) {
  final builder = tool.builder;
  if (builder == null || inputs.isEmpty) return Future<void>.value();
  return Navigator.of(context, rootNavigator: true).push<void>(
    MaterialPageRoute<void>(builder: (context) => builder(context, tool, inputs)),
  );
}

/// The photo tools that take [count] photos, in hub order: those of [tools] with their own screen
/// and the ones [port]'s app shell runs ([QuickToolsPort.shellTools]).
List<QuickToolDefinition> quickToolsFor(List<QuickToolDefinition> tools, int count, {QuickToolsPort port = const QuickToolsPort()}) {
  final offered = {
    for (final t in tools)
      if (t.builder != null) t.id: t,
    if (port.runShellTool != null)
      for (final t in port.shellTools) t.id: t,
  };
  return [
    for (final id in QuickToolId.values)
      if (offered[id] case final t? when t.id.section == QuickToolSection.photo && t.inputs.accepts(count)) t,
  ];
}

/// Asks which of [tools] (and the app shell's tools, [QuickToolsPort.shellTools]) to run on
/// [inputs], then opens it or has the app shell run it. Nothing shows when none takes them.
Future<void> showQuickToolChooser(BuildContext context, List<QuickToolDefinition> tools, List<QuickToolInput> inputs) async {
  final port = ProviderScope.containerOf(context, listen: false).read(quickToolsPortProvider);
  final offered = quickToolsFor(tools, inputs.length, port: port);
  if (offered.isEmpty) return;
  final chosen = await showDovoSheet<QuickToolDefinition>(
    context,
    title: 'Photo tools',
    // Several photos get a line saying how many; it stays over the tools, which scroll under it
    // when they don't fit. One photo needs no line.
    builder: (sheetContext) => DovoSheetBody(
      top: inputs.length == 1
          ? null
          : Padding(
              padding: const EdgeInsets.only(bottom: DovoSpacing.md),
              child: Text('For ${inputs.length} photos', style: DovoTextStyles.bodySecondary),
            ),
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
  );
  if (chosen == null || !context.mounted) return;
  if (chosen.builder == null) return port.runShellTool?.call(context, chosen, inputs);
  await openQuickTool(context, chosen, inputs);
}
