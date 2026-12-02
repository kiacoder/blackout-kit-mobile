# Authenticated vault v3 experiment

Research or checkpoint record; preserved at its original scope. For the published version and current acceptance limits, see [CURRENT_STATUS.md](../CURRENT_STATUS.md).

Status: development-only proof of concept, not a shipping storage format.

## Format and evidence

The current Hive v2 format uses AES-CBC without cryptographic record
authentication. The isolated tool/vault_record_experiment.dart prototype
uses AES-256-GCM from cryptography 2.9.0 (Apache-2.0). The package is
pinned as a development dependency. Its official archive SHA-256 was
verified against pub.dev, and the existing lockfile resolved offline
with no other package version changes.

Envelope: four bytes BKV3, a fresh 12-byte random nonce, ciphertext,
and a 16-byte authentication tag. The associated data is UTF-8 JSON of
["BlackoutKit/vault/v3", boxName, recordKey]. A record is bound to its
logical box and key. The codec requires a separate 32-byte v3 key;
do not reuse the Hive v2 key. Maximum plaintext size is 8 MiB and
record keys are bounded to 1024 UTF-8 bytes.

Seven focused tests cover binary/empty records, an independent Python
AESGCM interoperability fixture, nonce variation, tampering of nonce,
ciphertext and tag, wrong key, wrong record/box context, malformed and
oversized envelopes, and invalid inputs. Nonce sampling is not a proof
of uniqueness. No independent security audit is claimed.

## Authenticated generation experiment

The development-only generation verifier in
tool/vault_generation_experiment.dart authenticates the sorted inventory of
logical box, record key and SHA-256 of each encrypted record. It rejects
duplicate identities, verifies each record's AEAD, and binds the manifest
to a caller-supplied expected 128-bit generation identifier (32 lowercase
hex characters). The reserved metadata contexts are "manifest" and "commit";
each uses the generation identifier as its record key. The commit envelope
authenticates the digest of the exact encrypted manifest. It is issued only
after verifying the supplied record readback.

Recovery classification is explicit: absent, verified staged, verified
committed, or locked. Incomplete and inconsistent data fail closed. When
the caller independently knows that the generation was committed, a missing
marker or missing generation is locked rather than staged or absent.

Eight additional tests cover staging versus commit, partial state, missing
marker, extra/missing/duplicate records, replay of an older individual record,
replacement of a manifest, altered metadata, wrong generation/key, invalid
readback and an authenticated empty library. Bounds are 10,000 records and
64 MiB of encrypted record data; the existing 8 MiB envelope payload limit
also applies to metadata. These are experimental limits, not product limits.

This verifier does not itself persist or select the authoritative generation.
A trusted external generation/commit expectation, durable publication,
exclusive ownership and rollback policy remain necessary. It is not a
filesystem crash-recovery test and must not be activated in the app.

## Migration requirements before production activation

1. Preserve the existing v2 library and secure-storage key. Use a
   distinct versioned key slot, validate persistence and never generate
   a replacement for an existing unreadable v3 generation.
2. Establish exclusive storage ownership. Preflight all existing
   generations, supported record types, capacity and file permissions.
3. Write a separate staging generation with bounded records, no
   plaintext export files, authenticated manifest and stable record keys.
4. Flush, close, reopen and verify every record and manifest against
   the source before marking the new generation committed.
5. Use a durable, independently tested commit marker and explicit
   recovery state machine. After an interruption, distinguish a
   staged copy from an authoritative generation; never pick the
   newest timestamp or silently discard a conflicting copy.
6. Verify the persisted key again before enabling writes. Define
   deletion/retention of v2 only after recovery and rollback policies
   are tested. An old application must not overwrite a migrated
   library or make a stale generation authoritative.
7. Test failure at every durable boundary, low space, malformed
   legacy values, key loss, interrupted writes, skipped upgrades,
   Android API 24/34 and real devices; also test iOS independently.

## Explicit limitations

The prototype authenticates records and an exact generation inventory. It
detects record deletion and same-record replay relative to a verified
manifest, but cannot detect replay or deletion of an entire generation
without independently trusted state. It does not provide a durable storage
transaction or production key management. Secure erasure on flash and
protection against a compromised running application are not guaranteed.
The underlying Dart implementation and its side-channel characteristics
need review. No claim of a cryptographic audit or resolved MobSF finding.

Neither production ConfigService nor SecureVault is wired to this
experiment. Existing v1/v2 files, cipher, key and secure-storage plugin
are unchanged. The experimental format must not be used for real user
credentials until its migration and security gates have been satisfied.

References:
- https://pub.dev/packages/cryptography/versions/2.9.0
- https://pub.dev/documentation/cryptography/latest/cryptography/AesGcm-class.html

## Disk-backed synthetic experiment (2026-12-02)

Added `tool/vault_disk_experiment.dart`: writes only authenticated ciphertext records, encrypted inventory (reserved `inventory` context bound to the generation ID), manifest and commit marker in an exclusively owned temporary fixture directory. Bounded file reads, strict file inventory, no overwriting existing generations, flush and close/reopen readback precede commit creation. Writer snapshots key and records before yielding. Recovery requires an independently supplied generation ID and committed expectation. Partial files and unexpected inventory fail closed without deleting evidence.

Ten additional tests exercise reopen, absence vs expected commitment, four injected interruption boundaries, ciphertext and encrypted inventory tampering, unexpected files, missing marker, wrong key, attempted overwrite and caller buffer mutation. Synthetic secret and record-ID canaries are absent from stored file contents. Full Flutter 682/682 passed with zero settings-save errors; three changed Dart files analyzed clean. The combined experiment suite now contains 25 tests (7 record + 8 generation + 10 disk).

This is deliberately not a production migration: exceptions at checkpoints simulate interruption, not abrupt process death or power loss. Exclusive temporary-directory ownership is a precondition, not a cross-process locking or hostile-filesystem guarantee. Directory fsync, trusted generation selection, actual v2 conversion, recovery policy, replay protection, device tests and independent review remain open. No shipping vault/key/dependency changes, no fresh APK or MobSF scan. Buffer clearing is best effort; ciphertext sizes/counts remain visible.

## Synthetic v2 migration and host process-death evidence (2026-12-02)

Added a bounded migration adapter for quiescent synthetic snapshots of all three Hive boxes, with a separate 32-byte key, strict supported JSON value preflight, encrypted staging and authenticated committed readback compared to the source snapshot. It never writes/deletes the legacy library. The fixture uses actual temporary Hive AES-CBC boxes; seven additional tests cover complete readback including remembered-login and dedup records, all four interruption boundaries, unsupported nested values/missing boxes and key reuse refusal. Unsupported Hive types intentionally block migration; no general production serialization compatibility claimed.

The host process-crash harness launches a standalone Dart child in a new synthetic temporary directory, waits for an explicit storage-boundary marker, terminates only that child, and inspects the data with a separate process. All four cases passed: records flushed -> locked; manifest flushed -> staged (locked when commitment expected); readback verified -> staged (locked when commitment expected); commit flushed -> committed. The synthetic legacy sentinel remains unchanged. This tests abrupt host process death, not Android/iOS process death, in-flight torn writes, filesystem directory fsync, power loss or actual legacy-library selection.

Focused vault suite 32/32 passed, separate host process-death matrix 4/4 passed, full Flutter suite 689/689 with zero settings-save errors; changed Dart files analyzed clean. No production key, storage format, dependencies, APK or scanner verdict changed. Trusted authoritative generation selection, cross-process exclusion, migration of all actual record types, rollback policy and physical device acceptance remain mandatory.

## Synthetic authority-selection model (2026-12-02)

Added `tool/vault_authority_experiment.dart`: an explicitly initialized legacy anchor is required before reservation; missing/unavailable state or pending promotion requires recovery rather than legacy fallback. A compare-and-set reservation precedes staging. Promotion requires authenticated committed readback, successful source comparison, matching readback fingerprint and a confirmed compare-and-set publication. The committed anchor binds the generation ID to a SHA-256 fingerprint of sorted record identities and ciphertext hashes. A valid but different generation with the same ID is rejected both during promotion and subsequent inspection. Nine additional tests cover missing state, conflicting authority, unconfirmed writes, source comparison failure, missing files, tampered content and authenticated replacement. Focused vault suite 41/41; changed Dart analyzer clean. The anchor implementation is synthetic in-memory only, with exclusive fixture ownership required. Platform atomic persistence, trusted initialization, cross-process exclusion, whole-anchor rollback protection, actual key migration and device durability are not established. No production vault activation.
