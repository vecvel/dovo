// Whether the Files Home's search is open (owner request 2026-11-22): focusing the search field
// opens it, and while it is open with an empty query the Home lists every file (what the filter
// menu's "Show: All" used to show). Cancel, picking a tab or tapping Library again closes it.

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// True while the Home's search is open.
final homeSearchOpenProvider = NotifierProvider<_HomeSearchOpenNotifier, bool>(_HomeSearchOpenNotifier.new);

class _HomeSearchOpenNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}
