// Synthetic fixtures only. Does not open, modify or delete legacy Hive boxes.
import 'dart:convert';
import 'dart:typed_data';

import 'vault_disk_experiment.dart';
import 'vault_generation_experiment.dart';
import 'vault_record_experiment.dart';

/// Converts a bounded, quiescent synthetic legacy snapshot to a new generation.
/// Unsupported types fail closed rather than silently coercing saved values.
class VaultMigrationExperiment {
  static const boxes = {'configs', 'sources', 'test_results'};
  static const _maxDepth = 32;
  static const _maxNodes = 100000;
  final _codec = VaultRecordExperiment();
  final VaultDiskExperiment disk;

  VaultMigrationExperiment(this.disk);

  Object? _normalize(Object? value, int depth, List<int> budget) {
    if (depth > _maxDepth || --budget[0] < 0) {
      throw const FormatException('Fixture value exceeds structural bounds');
    }
    if (value == null || value is bool || value is int || value is String) {
      return value;
    }
    if (value is double && value.isFinite) return value;
    if (value is List && value is! TypedData) {
      return [for (final entry in value) _normalize(entry, depth + 1, budget)];
    }
    if (value is Map) {
      final result = <String, Object?>{};
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) {
          throw const FormatException('Unsupported fixture map key');
        }
        result[key] = _normalize(entry.value, depth + 1, budget);
      }
      return result;
    }
    throw const FormatException('Unsupported fixture value');
  }

  Map<String, Map<String, Uint8List>> _snapshot(
      Map<String, Map<dynamic, dynamic>> source) {
    if (source.length != boxes.length || !boxes.every(source.containsKey)) {
      throw const FormatException('Incomplete fixture box inventory');
    }
    var count = 0;
    var bytes = 0;
    final result = <String, Map<String, Uint8List>>{};
    try {
      for (final box in boxes) {
        final records = <String, Uint8List>{};
        result[box] = records;
        for (final entry in source[box]!.entries) {
          final id = entry.key;
          if (++count > VaultGenerationExperiment.maxRecords ||
              id is! String ||
              id.isEmpty ||
              utf8.encode(id).length > 1024 ||
              entry.value is! Map) {
            throw const FormatException('Unsupported fixture record');
          }
          final normalized = _normalize(entry.value, 0, [_maxNodes]);
          final encoded =
              Uint8List.fromList(utf8.encode(jsonEncode(normalized)));
          if (encoded.length > VaultRecordExperiment.maxRecordBytes ||
              (bytes += encoded.length + 32) >
                  VaultGenerationExperiment.maxGenerationBytes) {
            encoded.fillRange(0, encoded.length, 0);
            throw const FormatException('Fixture data exceeds byte budget');
          }
          records[id] = encoded;
        }
      }
      return result;
    } catch (_) {
      _clear(result);
      rethrow;
    }
  }

  void _clear(Map<String, Map<String, Uint8List>> snapshot) {
    for (final box in snapshot.values) {
      for (final bytes in box.values) {
        bytes.fillRange(0, bytes.length, 0);
      }
    }
  }

  Future<void> migrate({
    required Map<String, Map<dynamic, dynamic>> source,
    required List<int> legacyKey,
    required List<int> newKey,
    required String generation,
    void Function(VaultDiskBoundary)? checkpoint,
  }) async {
    if (legacyKey.length != 32 ||
        newKey.length != 32 ||
        legacyKey.any((b) => b < 0 || b > 255) ||
        newKey.any((b) => b < 0 || b > 255) ||
        List.generate(32, (i) => legacyKey[i] == newKey[i]).every((v) => v)) {
      throw ArgumentError('Fixture migration requires distinct valid keys');
    }
    final key = Uint8List.fromList(newKey);
    Map<String, Map<String, Uint8List>>? snapshot;
    try {
      snapshot = _snapshot(source);
      final records = <VaultCipherRecord>[];
      for (final box in snapshot.entries) {
        for (final record in box.value.entries) {
          records.add(VaultCipherRecord(
              box.key,
              record.key,
              await _codec.seal(
                  key: key,
                  box: box.key,
                  recordKey: record.key,
                  plaintext: record.value)));
        }
      }
      await disk.stageAndCommit(
          key: key,
          generation: generation,
          records: records,
          checkpoint: checkpoint);
      // Verify authenticated bytes read from the committed disk generation
      // against the preflight snapshot; never mutate the original source.
      final readback =
          await disk.readCommittedRecords(key: key, generation: generation);
      final remaining = {
        for (final box in snapshot.entries) box.key: {...box.value}
      };
      for (final record in readback) {
        final expected = remaining[record.box]?.remove(record.recordKey);
        final actual = await _codec.open(
            key: key,
            box: record.box,
            recordKey: record.recordKey,
            envelope: record.envelope);
        try {
          if (expected == null ||
              actual.length != expected.length ||
              !actual
                  .asMap()
                  .entries
                  .every((e) => e.value == expected[e.key])) {
            throw const FormatException('Fixture migration readback mismatch');
          }
        } finally {
          actual.fillRange(0, actual.length, 0);
        }
      }
      if (remaining.values.any((box) => box.isNotEmpty)) {
        throw const FormatException('Incomplete fixture migration readback');
      }
    } finally {
      if (snapshot != null) _clear(snapshot);
      key.fillRange(0, key.length, 0);
    }
  }
}
