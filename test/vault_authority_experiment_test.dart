import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../tool/vault_authority_experiment.dart';
import '../tool/vault_disk_experiment.dart';
import '../tool/vault_generation_experiment.dart';
import '../tool/vault_record_experiment.dart';

class _Anchor implements VaultAuthorityStore {
  String? value = 'legacy';
  bool unavailable = false;
  bool loseWrite = false;

  @override
  Future<String?> read() async {
    if (unavailable) throw StateError('synthetic unavailable');
    return value;
  }

  @override
  Future<bool> compareAndSet(String? expected, String next) async {
    if (unavailable) throw StateError('synthetic unavailable');
    if (value != expected) return false;
    if (!loseWrite) value = next;
    return true;
  }
}

void main() {
  const id = '0123456789abcdef0123456789abcdef';
  const other = 'abcdef0123456789abcdef0123456789';
  final key = List<int>.generate(32, (i) => i);
  late Directory root;
  late VaultDiskExperiment disk;
  late _Anchor anchor;
  late VaultAuthorityExperiment authority;
  late List<VaultCipherRecord> records;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bk_authority_fixture');
    disk = VaultDiskExperiment(root);
    anchor = _Anchor();
    authority = VaultAuthorityExperiment(disk, anchor);
    records = [
      VaultCipherRecord(
          'configs',
          'fixture-id',
          await VaultRecordExperiment().seal(
              key: key,
              box: 'configs',
              recordKey: 'fixture-id',
              plaintext: Uint8List.fromList([1, 2, 3]))),
    ];
  });
  tearDown(() async => root.delete(recursive: true));

  Future<VaultAuthorityState> inspect({bool legacy = true}) =>
      authority.inspect(key, legacyAvailable: legacy);
  Future<void> stage([String generation = id]) =>
      disk.stageAndCommit(key: key, generation: generation, records: records);
  Future<bool> verify(List<VaultCipherRecord> candidate) async {
    if (candidate.length != 1 ||
        candidate.single.recordKey != 'fixture-id' ||
        candidate.single.box != 'configs') return false;
    final actual = await VaultRecordExperiment().open(
        key: key,
        box: candidate.single.box,
        recordKey: candidate.single.recordKey,
        envelope: candidate.single.envelope);
    try {
      return actual.length == 3 &&
          actual[0] == 1 &&
          actual[1] == 2 &&
          actual[2] == 3;
    } finally {
      actual.fillRange(0, actual.length, 0);
    }
  }

  Future<void> promote(
          {Future<bool> Function(List<VaultCipherRecord>)? verifier}) =>
      authority.promote(
          key: key, generation: id, verifySource: verifier ?? verify);

  test('only explicit trusted legacy state authorizes legacy', () async {
    expect(await inspect(), VaultAuthorityState.legacy);
    expect(await inspect(legacy: false), VaultAuthorityState.recoveryRequired);
    anchor.value = null;
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
    await expectLater(authority.reserve(id), throwsStateError);
    anchor.value = 'invalid';
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
    anchor.unavailable = true;
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
  });

  test('commit marker alone never promotes a pending generation', () async {
    await authority.reserve(id);
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
    await stage();
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
    await promote();
    expect(anchor.value, matches(RegExp('^committed:$id:[0-9a-f]{64}\$')));
    expect(await inspect(), VaultAuthorityState.committed);
    await expectLater(authority.reserve(other), throwsStateError);
  });

  test('failed source comparison preserves pending authority', () async {
    await authority.reserve(id);
    await stage();
    await expectLater(promote(verifier: (_) async => false), throwsStateError);
    expect(anchor.value, 'pending:$id');
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
    await promote();
    expect(await inspect(), VaultAuthorityState.committed);
  });

  test('lost anchor and missing selected generation never fall back', () async {
    await authority.reserve(id);
    await stage();
    await promote();
    await stage(other);
    await Directory('${root.path}/$id').delete(recursive: true);
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
    anchor.value = null;
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
  });

  test('failed persisted reservation or publication is not accepted', () async {
    anchor.loseWrite = true;
    await expectLater(authority.reserve(id), throwsStateError);
    anchor.loseWrite = false;
    await authority.reserve(id);
    await stage();
    anchor.loseWrite = true;
    await expectLater(promote(), throwsStateError);
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
  });

  test('candidate tamper during source comparison prevents promotion',
      () async {
    await authority.reserve(id);
    await stage();
    await expectLater(promote(verifier: (candidate) async {
      final result = await verify(candidate);
      await File('${root.path}/$id/record-0.bin').writeAsBytes([1, 2]);
      return result;
    }), throwsFormatException);
    expect(anchor.value, 'pending:$id');
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
  });

  Future<void> replaceWithDifferentValidCandidate() async {
    final replacement = await Directory('${root.path}/replacement').create();
    final alternate = VaultCipherRecord(
        'configs',
        'fixture-id',
        await VaultRecordExperiment().seal(
            key: key,
            box: 'configs',
            recordKey: 'fixture-id',
            plaintext: Uint8List.fromList([4, 5, 6])));
    await VaultDiskExperiment(replacement)
        .stageAndCommit(key: key, generation: id, records: [alternate]);
    await Directory('${root.path}/$id').rename('${root.path}/original');
    await Directory('${replacement.path}/$id').rename('${root.path}/$id');
  }

  test('different authenticated content with the same ID cannot be promoted',
      () async {
    await authority.reserve(id);
    await stage();
    await expectLater(promote(verifier: (candidate) async {
      final result = await verify(candidate);
      await replaceWithDifferentValidCandidate();
      return result;
    }), throwsStateError);
    expect(anchor.value, 'pending:$id');
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
  });

  test(
      'same-ID authenticated replacement cannot override committed fingerprint',
      () async {
    await authority.reserve(id);
    await stage();
    await promote();
    await replaceWithDifferentValidCandidate();
    expect(await disk.inspect(key: key, generation: id, expectCommitted: true),
        VaultGenerationState.committed);
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
  });

  test('changed authority during comparison cannot be overwritten', () async {
    await authority.reserve(id);
    await stage();
    await expectLater(promote(verifier: (candidate) async {
      anchor.value = 'pending:$other';
      return verify(candidate);
    }), throwsStateError);
    expect(anchor.value, 'pending:$other');
    expect(await inspect(), VaultAuthorityState.recoveryRequired);
  });
}
