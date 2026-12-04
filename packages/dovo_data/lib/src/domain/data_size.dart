// How Dovo writes data sizes for people (`12.4 MB`): one home for the library, the app's tools and
// the media packages (ENGINE_TODO §7.2, nothing written twice). Pure Dart.

/// Joins a value and its unit so a narrow line never strands the unit (`5` / `MB`).
const String unitSpace = ' ';

/// [value] with up to [decimals] places and no trailing zeros: `2.25`, `1.5`, `675`.
String trimmedDecimals(double value, int decimals) {
  final text = value.toStringAsFixed(decimals);
  if (!text.contains('.')) return text;
  return text.replaceFirst(RegExp(r'\.?0+$'), '');
}

/// `850 bytes`, `12.4 MB`, `2.25 GB`, in decimal units as storage and data plans count them.
String formatDataSize(num bytes) {
  if (bytes < 1000) {
    final whole = bytes.round();
    return whole == 1 ? '1${unitSpace}byte' : '$whole${unitSpace}bytes';
  }
  const units = ['KB', 'MB', 'GB', 'TB', 'PB'];
  var value = bytes / 1000;
  var unit = 0;
  // 999.6 would print as "1000 KB" with no decimals, so it moves up a unit first.
  while (value >= 999.5 && unit < units.length - 1) {
    value /= 1000;
    unit++;
  }
  final decimals = value >= 100 ? 0 : (value >= 10 ? 1 : 2);
  return '${trimmedDecimals(value, decimals)}$unitSpace${units[unit]}';
}
