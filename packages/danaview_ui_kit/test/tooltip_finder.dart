// find.byTooltip for package:material_ui tooltips.
//
// flutter_test's CommonFinders.byTooltip matches a RawTooltip by its semantics tooltip, and
// checks Tooltip.message directly only for the Tooltip of package:flutter/material.dart. A
// material_ui Tooltip with excludeFromSemantics (every kit control with a semantic label) gives
// its RawTooltip no semantics tooltip, so the stock finder misses it. This finder applies the
// same rules to the material_ui Tooltip.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

extension MaterialUiTooltipFinder on CommonFinders {
  /// The RawTooltip or material_ui Tooltip widgets whose message is [message].
  Finder tooltip(Pattern message, {bool skipOffstage = true}) {
    bool matches(String text) => message is RegExp ? message.hasMatch(text) : text == message;
    return byWidgetPredicate((widget) {
      if (widget is Tooltip) {
        final text = widget.message ?? widget.richMessage!.toPlainText();
        if ((widget.excludeFromSemantics ?? false) || text.isEmpty) return matches(text);
      }
      return widget is RawTooltip && matches(widget.semanticsTooltip ?? '');
    }, description: 'tooltip "$message"', skipOffstage: skipOffstage);
  }
}
