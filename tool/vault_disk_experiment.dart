// Synthetic development fixture only. Never point at the production vault.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'vault_generation_experiment.dart';
import 'vault_record_experiment.dart';

enum VaultDiskBoundary {
  recordsFlushed,
  manifestFlushed,
  readbackVerified,
  commitFlushed
}

/// One immutable generation in an existing, exclusive temporary directory.
/// The caller supplies the expected identity and key independently.
/// Flush/readback is not a guarantee of directory durability on power loss.
class VaultDiskExperiment {
  final Directory root;
  final _codec = VaultGenerationExperiment();
  static const _maxMetadata = VaultRecordExperiment.maxRecordBytes + 32;
  final _recordCodec = VaultRecordExperiment();
  bool _busy = false;

  VaultDiskExperiment(this.root);

  Directory _generation(String id) {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id) ||
        FileSystemEntity.typeSync(root.path, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw const FormatException('Invalid fixture root or generation');
    }
    return Directory('${root.path}/$id');
  }

  File _file(Directory directory, String name) =>
      File('${directory.path}/$name');

  Future<void> _write(Directory directory, String name, List<int> bytes) async {
    final file = _file(directory, name);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const FileSystemException('Fixture file already exists');
    }
    await file.create(exclusive: true);
    await file.writeAsBytes(bytes, flush: true);
  }

  Future<Uint8List> _read(File file, int maximum) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException('Missing or nonregular fixture file');
    }
    final handle = await file.open();
    try {
      final length = await handle.length();
      if (length < 0 || length > maximum) {
        throw const FormatException('Fixture file exceeds bound');
      }
      final bytes = await handle.read(length);
      if (bytes.length != length || (await handle.read(1)).isNotEmpty) {
        throw const FormatException('Fixture changed during read');
      }
      return bytes;
    } finally {
      await handle.close();
    }
  }

  Future<List<VaultCipherRecord>> _records(
      Directory directory, List<int> key, String generation) async {
    final plaintext = await _recordCodec.open(
        key: key,
        box: 'inventory',
        recordKey: generation,
        envelope: await _read(_file(directory, 'inventory.bin'), _maxMetadata));
    final dynamic index;
    try {
      index = jsonDecode(utf8.decode(plaintext));
    } finally {
      plaintext.fillRange(0, plaintext.length, 0);
    }
    if (index is! List || index.length > VaultGenerationExperiment.maxRecords) {
      throw const FormatException('Invalid fixture inventory');
    }
    final records = <VaultCipherRecord>[];
    final seen = <String>{};
    var remaining = VaultGenerationExperiment.maxGenerationBytes;
    for (var i = 0; i < index.length; i++) {
      final entry = index[i];
      if (entry is! List ||
          entry.length != 2 ||
          entry[0] is! String ||
          entry[1] is! String) {
        throw const FormatException('Invalid fixture record identity');
      }
      final box = entry[0] as String;
      final id = entry[1] as String;
      if (!{'configs', 'sources', 'test_results'}.contains(box) ||
          id.isEmpty ||
          utf8.encode(id).length > 1024 ||
          !seen.add(jsonEncode([box, id]))) {
        throw const FormatException('Invalid fixture record context');
      }
      final bytes = await _read(_file(directory, 'record-$i.bin'),
          remaining < _maxMetadata ? remaining : _maxMetadata);
      remaining -= bytes.length;
      records.add(VaultCipherRecord(box, id, bytes));
    }
    return records;
  }

  /// Read and authenticate the exact committed snapshot before returning it.
  /// Only for the exclusively owned synthetic fixture.
  Future<List<VaultCipherRecord>> readCommittedRecords({
    required List<int> key,
    required String generation,
  }) async {
    final directory = _generation(generation);
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FormatException('Committed fixture missing');
    }
    final records = await _records(directory, key, generation);
    final manifest =
        await _read(_file(directory, 'manifest.bin'), _maxMetadata);
    final commit = await _read(_file(directory, 'commit.bin'), _maxMetadata);
    await _verifyFiles(directory, records.length, committed: true);
    if (await _codec.inspect(
            key: key,
            generation: generation,
            records: records,
            manifest: manifest,
            commit: commit,
            expectCommitted: true) !=
        VaultGenerationState.committed) {
      throw const FormatException('Committed fixture authentication failed');
    }
    return records;
  }

  Future<void> _verifyFiles(Directory directory, int count,
      {required bool committed}) async {
    final expected = {
      'inventory.bin',
      'manifest.bin',
      for (var i = 0; i < count; i++) 'record-$i.bin',
      if (committed) 'commit.bin',
    };
    await for (final entity in directory.list(followLinks: false)) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!expected.remove(name) || entity is! File) {
        throw const FormatException('Unexpected fixture file');
      }
    }
    if (expected.isNotEmpty) {
      throw const FormatException('Missing fixture file');
    }
  }

  Future<VaultGenerationState> inspect({
    required List<int> key,
    required String generation,
    bool expectCommitted = false,
  }) async {
    try {
      final directory = _generation(generation);
      final kind =
          await FileSystemEntity.type(directory.path, followLinks: false);
      if (kind == FileSystemEntityType.notFound) {
        return expectCommitted
            ? VaultGenerationState.locked
            : VaultGenerationState.absent;
      }
      if (kind != FileSystemEntityType.directory) {
        return VaultGenerationState.locked;
      }
      final records = await _records(directory, key, generation);
      final manifest =
          await _read(_file(directory, 'manifest.bin'), _maxMetadata);
      final marker = _file(directory, 'commit.bin');
      final markerKind =
          await FileSystemEntity.type(marker.path, followLinks: false);
      final commit = markerKind == FileSystemEntityType.notFound
          ? null
          : await _read(marker, _maxMetadata);
      await _verifyFiles(directory, records.length, committed: commit != null);
      return await _codec.inspect(
          key: key,
          generation: generation,
          records: records,
          manifest: manifest,
          commit: commit,
          expectCommitted: expectCommitted);
    } catch (_) {
      return VaultGenerationState.locked;
    }
  }

  Future<void> stageAndCommit({
    required List<int> key,
    required String generation,
    required List<VaultCipherRecord> records,
    FutureOr<void> Function(VaultDiskBoundary)? checkpoint,
  }) async {
    if (_busy) throw StateError('Fixture writer already active');
    _busy = true;
    Uint8List? secret;
    try {
      if (key.length != 32 || key.any((b) => b < 0 || b > 255)) {
        throw ArgumentError('Invalid fixture key');
      }
      secret = Uint8List.fromList(key);
      final directory = _generation(generation);
      // The codec validates the inventory and authenticates all inputs.
      // Snapshot synchronously, with bounds, before any asynchronous work.
      if (records.length > VaultGenerationExperiment.maxRecords) {
        throw const FormatException('Too many fixture records');
      }
      var size = 0;
      final snapshot = <VaultCipherRecord>[];
      for (final record in records) {
        size += record.envelope.length;
        if (size > VaultGenerationExperiment.maxGenerationBytes ||
            record.envelope.length > _maxMetadata ||
            record.recordKey.isEmpty ||
            utf8.encode(record.recordKey).length > 1024 ||
            !{'configs', 'sources', 'test_results'}.contains(record.box)) {
          throw const FormatException('Fixture inventory exceeds bounds');
        }
        snapshot.add(
            VaultCipherRecord(record.box, record.recordKey, record.envelope));
      }
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw StateError('Generation already exists; preserve for recovery');
      }
      final manifest = await _codec.sealManifest(
          key: secret, generation: generation, records: snapshot);
      final index = Uint8List.fromList(utf8.encode(jsonEncode([
        for (final record in snapshot) [record.box, record.recordKey],
      ])));
      final Uint8List inventory;
      try {
        inventory = await _recordCodec.seal(
            key: secret,
            box: 'inventory',
            recordKey: generation,
            plaintext: index);
      } finally {
        index.fillRange(0, index.length, 0);
      }
      // Root is exclusively owned by this synthetic test. No production
      // process, cross-process lock or hostile filesystem guarantee.
      await directory.create();
      for (var i = 0; i < snapshot.length; i++) {
        await _write(directory, 'record-$i.bin', snapshot[i].envelope);
      }
      await _write(directory, 'inventory.bin', inventory);
      await checkpoint?.call(VaultDiskBoundary.recordsFlushed);
      await _write(directory, 'manifest.bin', manifest);
      await checkpoint?.call(VaultDiskBoundary.manifestFlushed);
      final readback = await _records(directory, secret, generation);
      final storedManifest =
          await _read(_file(directory, 'manifest.bin'), _maxMetadata);
      if (storedManifest.length != manifest.length ||
          !storedManifest
              .asMap()
              .entries
              .every((e) => e.value == manifest[e.key])) {
        throw const FormatException('Fixture manifest changed');
      }
      final commit = await _codec.sealCommit(
          key: secret,
          generation: generation,
          records: readback,
          manifest: storedManifest);
      await checkpoint?.call(VaultDiskBoundary.readbackVerified);
      await _write(directory, 'commit.bin', commit);
      await checkpoint?.call(VaultDiskBoundary.commitFlushed);
      if (await inspect(
              key: secret, generation: generation, expectCommitted: true) !=
          VaultGenerationState.committed) {
        throw const FormatException('Fixture commit verification failed');
      }
    } finally {
      secret?.fillRange(0, secret.length, 0);
      _busy = false;
    }
  }
}
