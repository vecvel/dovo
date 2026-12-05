// The app's UI uses no green (owner 2026-11-23): success, done and "good" states follow the primary
// red. Content colours the user picks or that describe content (PDF highlighter, colour pickers,
// subtitle colours and speaker palettes, filter preview swatches) are not UI and are allowed.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Files whose green literals are content colours, not UI.
const _contentColourFiles = {
  'packages/dovo_documents/lib/src/viewers/pdf/annotate/pdf_annotate_model.dart',
  'packages/dovo_documents/lib/src/viewers/pdf/annotate/pdf_annotate_toolbar.dart',
  'packages/dovo_ui_kit/lib/src/components/dovo_color_picker.dart',
  'packages/dovo_ui_kit/lib/src/components/dovo_logo.dart',
  'packages/dovo_video/lib/src/editor/panels/filters_panel.dart',
  'packages/dovo_video/lib/src/core/eval/cue_text_ops.dart',
  'packages/dovo_video/lib/src/core/eval/text_layout_spec.dart',
  'packages/dovo_video/lib/src/core/formats/subtitle_codec.dart',
  'packages/dovo_render/lib/src/fake/engine_contract.dart',
  'packages/dovo_render/lib/src/fake/fake_render_engine.dart',
  // Timeline lane-type colours (audio teal, subtitle sage): a category code, not a state.
  'packages/dovo_video/lib/src/editor/timeline/timeline_style.dart',
  // Photo tools' picture colours: the Mint backdrop gradient and the green-screen background.
  'packages/dovo_photo/lib/src/tools/device_frame/device_frame.dart',
  'packages/dovo_photo/lib/src/tools/remove_background/remove_background.dart',
};

bool _isGreen(int argb) {
  final r = (argb >> 16) & 0xFF, g = (argb >> 8) & 0xFF, b = argb & 0xFF, a = argb >>> 24;
  if (a < 0x40) return false;
  final max = [r, g, b].reduce((x, y) => x > y ? x : y), min = [r, g, b].reduce((x, y) => x < y ? x : y);
  if (max - min < 0x40 || max != g) return false;
  return g > r + 0x20 && g > b;
}

void main() {
  test('no green colour in app UI code', () {
    final roots = [Directory('lib'), ...Directory('packages').listSync().whereType<Directory>().map((d) => Directory('${d.path}/lib'))];
    final literal = RegExp(r'0x([0-9A-Fa-f]{8})');
    final hits = <String>[];
    for (final root in roots.where((d) => d.existsSync())) {
      for (final f in root.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
        final path = f.path.replaceAll(r'\', '/');
        if (_contentColourFiles.contains(path)) continue;
        for (final m in literal.allMatches(f.readAsStringSync())) {
          if (_isGreen(int.parse(m[1]!, radix: 16))) hits.add('$path: 0x${m[1]}');
        }
      }
    }
    expect(hits, isEmpty, reason: 'use the theme (success is the primary red)');
  });
}
