// OWNER: HOM-10
//
// How the library writes durations and months for people: one home for the Home's grids, the info
// sheets and the media packages (ENGINE_TODO §7.2, nothing written twice). Sizes are dovo_data's
// (`formatDataSize`), as the video editor writes them too. Pure Dart.

/// `1:02:03` or `4:05`.
String formatClock(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$s' : '$m:$s';
}

const _months = [
  'January', 'February', 'March', 'April', 'May', 'June', //
  'July', 'August', 'September', 'October', 'November', 'December',
];

/// The English name of [month] (1–12).
String photoMonthName(int month) => _months[(month - 1).clamp(0, 11)];
