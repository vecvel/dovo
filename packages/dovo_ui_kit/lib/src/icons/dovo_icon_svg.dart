import 'dovo_icon_data.dart';

/// [drawing] as a standalone SVG document: 24 × 24, drawn in `currentColor`.
///
/// Strokes use the icons' 1.8 rounded stroke (or their own width) and fills are even-odd. An erase becomes a mask over
/// everything drawn before it, so the file looks the way [DovoIcon] paints the icon.
String dovoIconSvg(DovoIconDrawing drawing) {
  final defs = StringBuffer();
  var body = <String>[];
  var cuts = 0;
  for (final p in drawing.paths) {
    switch (p.kind) {
      case DovoIconPathKind.stroke:
        body.add(p.width == DovoIconPath.strokeWidth
            ? '<path d="${p.data}"/>'
            : '<path d="${p.data}" stroke-width="${_number(p.width)}"/>');
      case DovoIconPathKind.fill:
        body.add('<path d="${p.data}" fill="currentColor" fill-rule="evenodd" stroke="none"/>');
      case DovoIconPathKind.erase:
        final id = '${drawing.name}-cut${++cuts}';
        defs.write('<mask id="$id" maskUnits="userSpaceOnUse" x="-2" y="-2" width="28" height="28">'
            '<rect x="-2" y="-2" width="28" height="28" fill="#fff" stroke="none"/>'
            '<path d="${p.data}" stroke="#000" stroke-width="${_number(p.width)}"/></mask>');
        body = ['<g mask="url(#$id)">${body.join()}</g>'];
    }
  }
  final out = StringBuffer()
    ..writeln('<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" '
        'stroke="currentColor" stroke-width="${_number(DovoIconPath.strokeWidth)}" stroke-linecap="round" '
        'stroke-linejoin="round" overflow="visible">');
  if (defs.isNotEmpty) out.writeln('  <defs>$defs</defs>');
  for (final element in body) {
    out.writeln('  $element');
  }
  out.writeln('</svg>');
  return out.toString();
}

String _number(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();
