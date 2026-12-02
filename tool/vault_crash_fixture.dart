// Standalone synthetic child for host process-death tests. No real vault access.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'vault_disk_experiment.dart';
import 'vault_generation_experiment.dart';
import 'vault_record_experiment.dart';

Future<void> main(List<String> args) async {
  if (args.length != 3 || !{'write', 'inspect'}.contains(args[0])) {
    throw ArgumentError('Expected write/inspect, synthetic root, boundary');
  }
  final root = Directory(args[1]);
  if (!await File('${root.path}/synthetic-fixture.marker').exists()) {
    throw StateError('Synthetic fixture marker required');
  }
  final target = Directory('${root.path}/target');
  const id = '0123456789abcdef0123456789abcdef';
  final key = List<int>.generate(32, (i) => i);
  final disk = VaultDiskExperiment(target);
  if (args[0] == 'inspect') {
    final actual = await disk.inspect(key: key, generation: id);
    final expected =
        await disk.inspect(key: key, generation: id, expectCommitted: true);
    stdout.writeln('RECOVERY ${actual.name} ${expected.name}');
    return;
  }
  final stopAt = VaultDiskBoundary.values.byName(args[2]);
  final record = VaultCipherRecord(
      'configs',
      'fixture-id',
      await VaultRecordExperiment().seal(
          key: key,
          box: 'configs',
          recordKey: 'fixture-id',
          plaintext: Uint8List.fromList(utf8.encode('synthetic-only'))));
  await disk.stageAndCommit(
      key: key,
      generation: id,
      records: [record],
      checkpoint: (step) async {
        if (step != stopAt) return;
        stdout.writeln('BOUNDARY ${step.name}');
        await stdout.flush();
        // The parent owns this child and forcibly terminates it here. Blocking
        // on its private stdin prevents progress to the next storage operation.
        stdin.readLineSync();
        throw StateError('Expected parent to terminate synthetic child');
      });
}
