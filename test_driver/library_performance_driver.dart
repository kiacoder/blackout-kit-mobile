import 'dart:convert';
import 'dart:io';

import 'package:integration_test/integration_test_driver.dart';

Future<void> main() async {
  final destination = Platform.environment['BLACKOUT_UI_FRAME_OUTPUT'];
  if (destination == null || destination.isEmpty) {
    throw StateError('Private UI lab output path required');
  }
  await integrationDriver(
    timeout: const Duration(minutes: 4),
    responseDataCallback: (data) async {
      if (data == null || data['blackout_library_frames'] == null) {
        throw StateError('Missing successful UI lab report');
      }
      final file = File(destination);
      await file.create(exclusive: true);
      await file.writeAsString(jsonEncode(data), flush: true);
    },
  );
}
