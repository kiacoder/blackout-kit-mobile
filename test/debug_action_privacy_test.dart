import 'package:blackout_kit_mobile/services/debug_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('unknown action names and their fields are withheld', () {
    final debug = DebugService();
    debug.logAction('private-action-canary\nforged event', {'count': 137});
    for (final output in [
      debug.getLogsAsString(),
      debug.exportLogsAsText(),
      debug.getDebugInfo().toString(),
    ]) {
      expect(output, contains('Unrecognized diagnostic action withheld'));
      expect(output, isNot(contains('private-action-canary')));
      expect(output, isNot(contains('forged event')));
      expect(output, isNot(contains('count=137')));
    }
  });

  test('action logs retain aggregate fields but never free-form values', () {
    final debug = DebugService();
    debug.logAction('scan_verified', {
      'config': 'private-config-canary',
      'source': 'private-source-canary',
      'reason': 'private-error-canary',
      'hosts': ['private-host-canary'],
      'count': 3,
      'value': true,
      'attempted': 'private-counter-canary',
      'private-key-canary': 1,
    });
    for (final output in [
      debug.getLogsAsString(),
      debug.exportLogsAsText(),
      debug.getDebugInfo().toString(),
    ]) {
      expect(output, contains('scan_verified'));
      expect(output, contains('count=3'));
      expect(output, contains('value=true'));
      expect(output, isNot(contains('private-')));
    }
  });
}
