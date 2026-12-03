import 'package:flutter_test/flutter_test.dart';
import '../../integration_test/support/frame_summary.dart';

void main() {
  test('frame summary is deterministic and does not mutate input', () {
    final values = List.generate(20, (i) => (20 - i) * 1000);
    final original = List<int>.of(values);
    final report = summarizeFrameMicros(values);
    expect(report['frames'], 20);
    expect(report['median_us'], 10500);
    expect(report['p95_nearest_rank_us'], 19000);
    expect(report['max_us'], 20000);
    expect(report['over_60hz_reference_budget'], 4);
    expect(values, original);
  });

  test('incomplete or negative timing samples are refused', () {
    expect(() => summarizeFrameMicros(List.filled(19, 1000)), throwsStateError);
    expect(() => summarizeFrameMicros(List.filled(20, -1)), throwsStateError);
  });
}
