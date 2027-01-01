/// Pure aggregation for profile-mode engine frame timings.
Map<String, Object> summarizeFrameMicros(List<int> values) {
  if (values.length < 20 || values.any((value) => value < 0)) {
    throw StateError('Insufficient or invalid frame timing samples');
  }
  final sorted = List<int>.of(values)..sort();
  final n = sorted.length;
  final median = n.isOdd
      ? sorted[n ~/ 2].toDouble()
      : (sorted[n ~/ 2 - 1] + sorted[n ~/ 2]) / 2;
  return {
    'frames': n,
    'median_us': median,
    'p95_nearest_rank_us': sorted[(n * 95 + 99) ~/ 100 - 1],
    'max_us': sorted.last,
    'over_60hz_reference_budget': values.where((v) => v > 16667).length,
  };
}
