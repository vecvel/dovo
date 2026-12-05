import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Marks a bar fixed to the screen's bottom edge (the tab bar, the selection bar) so toasts and
/// other overlays never cover it (owner 2026-11-23). It reports its laid-out height while its
/// route is the current one and it is on stage; [DovoBottomChrome.visibleHeight] is the tallest.
class DovoBottomChrome extends StatefulWidget {
  const DovoBottomChrome({super.key, this.shown = true, required this.child});

  /// False while the bar is hidden (faded out with the rest of the chrome): it counts 0 then.
  final bool shown;

  final Widget child;

  static final Set<_DovoBottomChromeState> _shown = <_DovoBottomChromeState>{};

  /// The height (safe area included) of the bottom bar on screen now, or 0 when none shows: the
  /// player, a pushed full-screen page or a sheet over the tabs covers their bar, so it counts 0.
  static double visibleHeight() {
    var height = 0.0;
    for (final chrome in _shown) {
      if (!chrome.mounted || !chrome.widget.shown) continue;
      final context = chrome.context;
      if (!(ModalRoute.of(context)?.isCurrent ?? true)) continue;
      if (!TickerMode.valuesOf(context).enabled) continue;
      if (chrome._height > height) height = chrome._height;
    }
    return height;
  }

  @override
  State<DovoBottomChrome> createState() => _DovoBottomChromeState();
}

class _DovoBottomChromeState extends State<DovoBottomChrome> {
  double _height = 0;

  @override
  void initState() {
    super.initState();
    DovoBottomChrome._shown.add(this);
  }

  @override
  void dispose() {
    DovoBottomChrome._shown.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _HeightReporter(onHeight: (h) => _height = h, child: widget.child);
}

class _HeightReporter extends SingleChildRenderObjectWidget {
  const _HeightReporter({required this.onHeight, super.child});

  final ValueChanged<double> onHeight;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderHeightReporter(onHeight);

  @override
  void updateRenderObject(BuildContext context, _RenderHeightReporter renderObject) => renderObject.onHeight = onHeight;
}

class _RenderHeightReporter extends RenderProxyBox {
  _RenderHeightReporter(this.onHeight);

  ValueChanged<double> onHeight;

  @override
  void performLayout() {
    super.performLayout();
    onHeight(size.height);
  }
}
