// Synthetic authority model, not production key storage or a rollback-proof anchor.
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'vault_disk_experiment.dart';
import 'vault_generation_experiment.dart';

enum VaultAuthorityState { legacy, recoveryRequired, committed }

/// The anchor must be independently trusted and atomically persisted by a
/// future platform implementation. This experiment supplies a fake in tests.
abstract class VaultAuthorityStore {
  Future<String?> read();
  Future<bool> compareAndSet(String? expected, String next);
}

class VaultAuthorityExperiment {
  final VaultDiskExperiment disk;
  final VaultAuthorityStore store;

  VaultAuthorityExperiment(this.disk, this.store);

  static bool _valid(String id) => RegExp(r'^[0-9a-f]{32}$').hasMatch(id);

  static String _fingerprint(List<VaultCipherRecord> records) {
    final ordered = records.toList()
      ..sort((a, b) {
        final box = a.box.compareTo(b.box);
        return box == 0 ? a.recordKey.compareTo(b.recordKey) : box;
      });
    return sha256
        .convert(utf8.encode(jsonEncode([
          'BlackoutKit/authority/v3',
          for (final record in ordered)
            [
              record.box,
              record.recordKey,
              sha256.convert(record.envelope).toString()
            ],
        ])))
        .toString();
  }

  /// No directory enumeration or newest-file selection. The trusted anchor,
  /// not the existence of a commit marker, determines which copy is authoritative.
  Future<VaultAuthorityState> inspect(List<int> key,
      {required bool legacyAvailable}) async {
    try {
      final anchor = await store.read();
      // Missing anchor is ambiguous (including key-store reset). Only an
      // independently initialized explicit legacy anchor permits legacy use.
      if (anchor == 'legacy') {
        return legacyAvailable
            ? VaultAuthorityState.legacy
            : VaultAuthorityState.recoveryRequired;
      }
      if (anchor == null || !anchor.startsWith('committed:')) {
        return VaultAuthorityState.recoveryRequired;
      }
      final parts = anchor.split(':');
      if (parts.length != 3 ||
          !_valid(parts[1]) ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(parts[2])) {
        return VaultAuthorityState.recoveryRequired;
      }
      final records =
          await disk.readCommittedRecords(key: key, generation: parts[1]);
      // A valid but different generation with the same ID is not authoritative.
      // Detect anchor changes during inspection; this is not a storage lock.
      if (_fingerprint(records) != parts[2] || await store.read() != anchor) {
        return VaultAuthorityState.recoveryRequired;
      }
      return VaultAuthorityState.committed;
    } catch (_) {
      return VaultAuthorityState.recoveryRequired;
    }
  }

  /// Reserve an exact candidate before writing any files. An interrupted
  /// promotion never permits automatic fallback to writable legacy data.
  Future<void> reserve(String generation) async {
    if (!_valid(generation)) throw ArgumentError('Invalid generation');
    final pending = 'pending:$generation';
    if (!await store.compareAndSet('legacy', pending) ||
        await store.read() != pending) {
      throw StateError('Authority reservation failed');
    }
  }

  /// The independent source comparison must succeed before publishing.
  /// The callback must verify the exact authenticated candidate against the
  /// original snapshot; merely seeing a valid commit marker is insufficient.
  Future<void> promote({
    required List<int> key,
    required String generation,
    required Future<bool> Function(List<VaultCipherRecord>) verifySource,
  }) async {
    if (!_valid(generation) ||
        key.length != 32 ||
        key.any((b) => b < 0 || b > 255)) {
      throw ArgumentError('Invalid authority promotion');
    }
    final secret = Uint8List.fromList(key);
    final pending = 'pending:$generation';
    try {
      if (await store.read() != pending) {
        throw StateError('Expected pending authority');
      }
      final records =
          await disk.readCommittedRecords(key: secret, generation: generation);
      final fingerprint = _fingerprint(records);
      if (!await verifySource(records) ||
          _fingerprint(records) != fingerprint) {
        throw StateError('Source comparison failed or modified candidate');
      }
      final readback =
          await disk.readCommittedRecords(key: secret, generation: generation);
      if (_fingerprint(readback) != fingerprint) {
        throw StateError('Candidate changed during verification');
      }
      final committed = 'committed:$generation:$fingerprint';
      if (!await store.compareAndSet(pending, committed) ||
          await store.read() != committed) {
        throw StateError('Authority publication unconfirmed');
      }
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
  }
}
