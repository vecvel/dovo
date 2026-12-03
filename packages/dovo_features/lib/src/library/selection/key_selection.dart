// OWNER: HOM-12
//
// A screen-local multi-select over string keys, in the order the user picked them. Used by
// screens whose selection is their own (a video playlist, Continue watching), not the Home's
// shared selection.

import 'package:material_ui/material_ui.dart';

/// Selection mode and the picked keys (in pick order) for a [State].
mixin KeySelectionState<T extends StatefulWidget> on State<T> {
  /// Whether selection mode is on.
  bool selecting = false;

  /// The picked keys, in the order they were picked.
  final List<String> selectedKeys = [];

  /// Turns selection mode on with nothing picked, or with [initialKey].
  void enterSelection([String? initialKey]) {
    setState(() {
      selecting = true;
      selectedKeys.clear();
      if (initialKey != null) selectedKeys.add(initialKey);
    });
  }

  /// Turns selection mode off and drops the picks.
  void exitSelection() {
    if (!selecting && selectedKeys.isEmpty) return;
    setState(() {
      selecting = false;
      selectedKeys.clear();
    });
  }

  /// Picks or unpicks [key].
  void toggleSelected(String key) {
    setState(() {
      if (!selectedKeys.remove(key)) selectedKeys.add(key);
    });
  }

  /// Picks every key in [allKeys], or none when all are already picked.
  void toggleSelectAll(List<String> allKeys) {
    setState(() {
      if (selectedKeys.length == allKeys.length) {
        selectedKeys.clear();
      } else {
        selectedKeys
          ..clear()
          ..addAll(allKeys);
      }
    });
  }
}
