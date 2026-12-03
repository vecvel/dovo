// OWNER: ST-01
//
// Small statistics the speed-test providers share for latency and throughput samples.

/// The [p] quantile (0..1) of [values], interpolated between neighbours; [values] must not be empty.
double percentileOf(List<double> values, double p) {
  final sorted = [...values]..sort();
  final rank = (sorted.length - 1) * p;
  final lower = rank.floor();
  final upper = rank.ceil();
  if (lower == upper) return sorted[lower];
  return sorted[lower] + (sorted[upper] - sorted[lower]) * (rank - lower);
}

double medianOf(List<double> values) => percentileOf(values, 0.5);

/// Mean absolute change between consecutive samples; 0 for fewer than two.
double jitterOf(List<double> values) {
  if (values.length < 2) return 0;
  var total = 0.0;
  for (var i = 1; i < values.length; i++) {
    total += (values[i] - values[i - 1]).abs();
  }
  return total / (values.length - 1);
}
