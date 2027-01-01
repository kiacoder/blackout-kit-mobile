import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../tool/vault_disk_experiment.dart';
import '../tool/vault_generation_experiment.dart';
import '../tool/vault_record_experiment.dart';

void main() {
  const id = '0123456789abcdef0123456789abcdef';
  final key = List<int>.generate(32, (i) => i);
  late Directory root;
  late VaultDiskExperiment disk;
  late List<VaultCipherRecord> records;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bk_vault_disk_fixture');
    disk = VaultDiskExperiment(root);
    records = [
      VaultCipherRecord(
          'configs',
          'fixture-id',
          await VaultRecordExperiment().seal(
              key: key,
              box: 'configs',
              recordKey: 'fixture-id',
              plaintext:
                  Uint8List.fromList(utf8.encode('synthetic-secret-canary')))),
    ];
  });
  tearDown(() async => root.delete(recursive: true));

  Future<VaultGenerationState> reopen({bool committed = false}) =>
      VaultDiskExperiment(root)
          .inspect(key: key, generation: id, expectCommitted: committed);

  test(
      'flush and reopen verifies committed ciphertext without plaintext payload',
      () async {
    expect(await reopen(), VaultGenerationState.absent);
    await disk.stageAndCommit(key: key, generation: id, records: records);
    expect(await reopen(committed: true), VaultGenerationState.committed);
    await for (final entity in Directory('${root.path}/$id').list()) {
      if (entity is File) {
        final contents = latin1.decode(await entity.readAsBytes());
        expect(contents, isNot(contains('synthetic-secret-canary')));
        expect(contents, isNot(contains('fixture-id')));
      }
    }
    await expectLater(
      disk.stageAndCommit(key: key, generation: id, records: records),
      throwsStateError,
    );
    expect(await reopen(committed: true), VaultGenerationState.committed);
  });

  for (final boundary in VaultDiskBoundary.values) {
    test('interruption at ${boundary.name} preserves recoverable evidence',
        () async {
      await expectLater(
          disk.stageAndCommit(
              key: key,
              generation: id,
              records: records,
              checkpoint: (step) {
                if (step == boundary) {
                  throw StateError('synthetic interruption');
                }
              }),
          throwsStateError);
      final expected = switch (boundary) {
        VaultDiskBoundary.recordsFlushed => VaultGenerationState.locked,
        VaultDiskBoundary.manifestFlushed ||
        VaultDiskBoundary.readbackVerified =>
          VaultGenerationState.staged,
        VaultDiskBoundary.commitFlushed => VaultGenerationState.committed,
      };
      expect(await reopen(), expected);
      expect(
          await reopen(committed: true),
          boundary == VaultDiskBoundary.commitFlushed
              ? VaultGenerationState.committed
              : VaultGenerationState.locked);
    });
  }

  test('changed ciphertext, extra file, missing marker and wrong key lock',
      () async {
    await disk.stageAndCommit(key: key, generation: id, records: records);
    final directory = Directory('${root.path}/$id');
    final record = File('${directory.path}/record-0.bin');
    final bytes = await record.readAsBytes();
    await record.writeAsBytes(Uint8List.fromList(bytes)..[20] ^= 1);
    expect(await reopen(), VaultGenerationState.locked);
    await record.writeAsBytes(bytes);
    final extra = File('${directory.path}/unexpected.bin');
    await extra.writeAsBytes([1]);
    expect(await reopen(), VaultGenerationState.locked);
    await extra.delete();
    expect(await disk.inspect(key: List.filled(32, 99), generation: id),
        VaultGenerationState.locked);
    await File('${directory.path}/commit.bin').delete();
    expect(await reopen(), VaultGenerationState.staged);
    expect(await reopen(committed: true), VaultGenerationState.locked);
  });

  test('encrypted inventory tampering locks the generation', () async {
    await disk.stageAndCommit(key: key, generation: id, records: records);
    final inventory = File('${root.path}/$id/inventory.bin');
    final original = await inventory.readAsBytes();
    await inventory.writeAsBytes(Uint8List.fromList(original)..[20] ^= 1);
    expect(await reopen(committed: true), VaultGenerationState.locked);
    await inventory.writeAsBytes(original);
    expect(await reopen(committed: true), VaultGenerationState.committed);
  });

  test('writer captures key and record bytes before yielding', () async {
    final suppliedKey = List<int>.of(key);
    final pending =
        disk.stageAndCommit(key: suppliedKey, generation: id, records: records);
    suppliedKey.fillRange(0, suppliedKey.length, 0);
    records.first.envelope.fillRange(0, records.first.envelope.length, 0);
    await pending;
    expect(await reopen(committed: true), VaultGenerationState.committed);
  });

  test('tampering before readback prevents commit creation', () async {
    await expectLater(
        disk.stageAndCommit(
            key: key,
            generation: id,
            records: records,
            checkpoint: (step) {
              if (step == VaultDiskBoundary.manifestFlushed) {
                File('${root.path}/$id/record-0.bin').writeAsBytesSync([1, 2]);
              }
            }),
        throwsA(anything));
    expect(await File('${root.path}/$id/commit.bin').exists(), isFalse);
    expect(await reopen(), VaultGenerationState.locked);
  });

  test(
      'independent expected identity never accepts missing committed generation',
      () async {
    expect(await reopen(committed: true), VaultGenerationState.locked);
    expect(await disk.inspect(key: key, generation: '../invalid'),
        VaultGenerationState.locked);
  });
}
