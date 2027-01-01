import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:blackout_kit_mobile/services/tester_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reliability consumes a lazy result inventory once', () {
    final tester = TesterService();
    const rows = [
      TestResult(configHash: 'a', successCount: 1, totalCount: 3),
      TestResult(configHash: 'b', successCount: 3, totalCount: 3),
      TestResult(configHash: 'c', status: TestStatus.failed),
      TestResult(configHash: 'd', successCount: 0, totalCount: 0),
    ];
    var starts = 0;
    var reads = 0;
    Iterable<TestResult> lazy() sync* {
      starts++;
      for (final row in rows) {
        reads++;
        yield row;
      }
    }
    final expected = rows.fold(0.0, (sum, r) => sum + r.reliability) / rows.length;
    expect(tester.getAverageReliability(lazy()), expected);
    expect(starts, 1);
    expect(reads, rows.length);
    expect(tester.getAverageReliability(const <TestResult>[]), 0);
    final map = {for (final row in rows) row.configHash: row};
    expect(tester.getAverageReliability(map.values), expected);
  });
}
