# Engineering hardening — acceptance criteria (2026-11-26)

Published [v1.19.4](https://github.com/kiacoder/blackout-kit-mobile/releases/tag/v1.19.4) (2026-11-27, source 43c6d91; app version 1.19.4+2064). All six tagged workflows and nine main workflows succeeded on 43c6d91. Physical-device upgrade/recovery/network acceptance, independent audit, reproducibility and performance remain open. The earlier baseline and checkpoints below are historical.

Baseline: main 81e613a, published v1.19.3, v1.19.4 candidate with additional PR #27 hardening.
Do not claim production acceptance from static analysis, a host test, or compilation alone.

| Workstream | Required evidence |
| --- | --- |
| MobSF | Fresh universal APK hash-bound report; disposition each finding, with source/dependency mapping and regression evidence. No hidden suppressions. |
| Vault | Signed synthetic upgrade fixtures, crash/interruption and wrong-key recovery, backup restore, physical API/OEM coverage. No reset-on-error or deletion of old data before verified migration. |
| Controller | Extract capability, scan, session lifecycle, recovery and identity services; retain public GetX behavior; full regression suite after each extraction. |
| Rust | Complete fail-closed protocol dialers, TUN IPv4/IPv6, DNS, protected sockets, bounded flow lifetime, cancellation and interoperability; no direct fallback or production capability claim before real device traffic passes. |
| Device | Authorized disposable test devices; Wi-Fi/cellular handover, offline/recovery, app background/process death, revoke, permission denial, kill switch, IPv4/IPv6 and DNS leak checks. |
| Reproducibility | Same commit and exact toolchain, two independently provisioned workers; compare unsigned payloads and exact bytes separately; record native artifact provenance and lockfiles. |
| Performance | Repeat matched idle and active runs with battery, throughput, RAM/PSS, CPU, latency and device/OS/thermal context. Use synthetic traffic and report variance. |
| Documentation | Current status linked to immutable release/CI evidence and explicit limitations. Historical research is not current support. |
| Independent review | Third-party reviewer, scoped threat model, reproducible evidence, remediation/retest report. Internal review is not independent. |

## MobSF baseline — v1.19.3

Report: 50/100, 3 high, 10 warning, 1 info. Do not infer new-release findings from old obfuscated names.

- High loopback cleartext: constrain to loopback, inventory HTTP and SOCKS callers, test removal in a candidate. Localhost exceptions are not remote HTTP permissions.
- High API24: document OS patch-level exposure and assess compatibility before raising minSdk. Do not break existing devices silently.
- High CBC in flutter_secure_storage: candidate v10 storage migration exists separately; requires preserved key/data across interrupted and markerless backup recovery. Do not switch dependency until full acceptance.
- System CA trust: preserve normal certificate and hostname checks. User-selected destinations and independent public diagnostic services cannot safely have static developer-controlled pins.
- ProfileInstallReceiver: validate actual DUMP permission and exported component necessity against merged manifest.
- Temporary files/external storage: verify private ownership, cleanup and permission-free file picker candidate; review data lifetime.
- Random, raw SQL, SHA-1, hardcoded-secret and IP disclosure reports: map exact compiled class to source/library; distinguish non-cryptographic and synthetic values from actual security defects. Redact endpoint diagnostics. Review logging, permissions and secrets without publishing raw scanner strings.
- Retain all scanner and supply-chain gates. Repeat MobSF on the actual signed release.

## Initial branch changes

Extract engine capability policy with reactive inventory preserved; add focused test. Redact Rust endpoint logging and misleading transport-success text. Add byte/ZIP-payload comparator; equal payloads do not establish identical APKs. All further gates remain open until evidenced. No dependency change in this increment.

## Loopback policy candidate

Source review found raw loopback SOCKS readiness and HTTPS-over-SOCKS calls,
not a current app-side HTTP URL targeting localhost. Remove the Android HTTP
cleartext exception, while preserving the engine's raw local socket transport.
Native engine traffic is outside the Android HTTP network policy. The previous
structural test now requires zero cleartext exceptions. A fresh APK/MobSF scan
and Android device checks (Xray, sing-box, site probes and exit-IP lookup) are
required before promoting this change. Keep this candidate on the hardening
branch; no minSdk or storage dependency change in this increment.

## Reproducibility and physical measurements

Android release and Rust cross-check workflows now use the existing quality
compiler pin (1.99.1), not a floating stable Rust release. Cargo manifests,
Cargo.lock, Flutter dependencies and action SHAs are unchanged. This does not
make the complete APK reproducible: NDK, JDK patch, SDK/runner images, signing
and ZIP metadata still require controlled independent-build evidence.
Run tool/apk_compare.py on two equivalent APKs; only exact byte matches pass.

For an authorized lab device, select the serial explicitly and use
`python tool/device_metrics.py --serial TEST_DEVICE --scenario idle` (then
repeat under matched connected and recovery workloads). The tool reads PSS,
package CPU samples and coarse whole-device battery fields without emitting
raw dumps, serials or network addresses. Missing readings remain null. It does
not modify the device, generate traffic, measure energy, or establish a
throughput result. Record device model/OS, temperature, power state, screen
state and test duration separately. For throughput, use a controlled lab
endpoint and a known synthetic payload, compare bytes / elapsed time with
and without VPN, repeat and report variance. Never use production user data.

Physical acceptance sequence: fresh install; save synthetic configs; restart;
upgrade with the same signer; verify configs and preferences; interrupt only
on disposable fixtures; verify recovery without deleting prior data; then
exercise offline/reconnect, Wi-Fi/mobile handover, screen lock, revoke,
process death, DNS and IPv6 policy. Observe kill-switch behavior from an
independent controlled endpoint. No device was attached at this checkpoint.

External audit evidence package: source commit, release APK hashes, pinned
signer certificate, SBOM and native component inventory, threat model,
full scanner reports, known exceptions, migration evidence, independent
build results, physical/network failure matrix and benchmark methodology.
A named external reviewer must validate and retest the findings; this document
is preparation, not an audit certificate.

## PR #27 follow-up ? 2026-11-26

Local pinned Flutter 3.24.0/Dart 3.5 toolchain: exact lockfile resolved,
strict analyzer zero diagnostics, 618 Dart tests passed. Kotlin quality
and tracked-binary/action-pin checks passed locally. The dependency
change replaces the incompatible wakelock_plus 1.1.4 constraint with
1.3.2, preserving package_info_plus 8.3.1 and declaring ffi/path_provider
directly. All other resolved package versions remain unchanged.

Java setup v5 replaces v4 at a fixed commit. Android exit-IP parsing now
uses numeric-only validation. Remaining version notices are not proof of
vulnerabilities: Flutter SDK constraints, mobile_scanner RenderScript,
older workflow actions, Gradle plugin warnings and secure-storage CBC
need separate compatible upgrades and regression evidence. A broad upgrade
or warning suppression is not an acceptance substitute.

The preceding CodeQL Kotlin scan failed during dependency resolution;
the rerun completed successfully. All hosted checks must be repeated on the final
head. No physical device was attached. No merge or release approval is
implied by this checkpoint.

### Follow-up: native cleanup

The prior PR head 6c6b5a3 reached 40 successful hosted checks with no
reported failures, but 12 remained in progress at inspection. This follow-up
adds path-boundary hardening and removes two native compiler warnings.
Ten local focused JVM tests passed with -Werror. The revised head requires
fresh hosted checks; physical device, scanner upgrade and authenticated
vault migration gates remain open. See MOBSF_REMEDIATION.md for details.

### Follow-up: subprocess shutdown and procfs race

On a8f0ba7 the native launcher lifecycle job (run 45876422267) failed
because a process disappeared between opening and reading /proc/PID/stat.
The test now accepts only ENOENT or ESRCH as disappearance, or an observed
zombie. Permission errors and a live process past the deadline still fail.
The deterministic regression and all seven supervisor tests passed under
Ubuntu WSL, including ten consecutive repetitions.

SubprocessLifecycle now clears/restores the caller interrupt around the
bounded cleanup and attempts an exit check even after interrupted waiting
and escalation. Two new JVM regressions cover the final exit check and
interrupt preservation on cleanup failure. All 23 focused JVM tests passed
with -Werror; strict Kotlin static quality also passed.

No production supervisor activation, orphan deletion, cipher migration,
or device acceptance is claimed. Production ProcessBuilder readers do
not yet have the experimental lifetime-pipe guarantee; sweeping session
files after app restart could delete a file still needed by a live reader.

### Follow-up: vault preflight

All 24 focused vault tests, all 621 Dart regression tests and strict Dart analysis passed locally.
New tests prove that an incompatible later legacy box preserves both
original files, incompatible existing encrypted records block legacy
deletion, and key loss during initialization refuses writes and allows
recovery with the original key. No encryption format or dependency change.
See MOBSF_REMEDIATION.md for scope and remaining risks.

### Follow-up: authenticated record prototype

Isolated development-only AES-256-GCM envelope added; seven focused
tests, all 628 Dart tests, strict Dart analysis and supply-chain inventory passed. Exact lockfile resolution passed
with cryptography 2.9.0 added only as a development dependency. No
existing package version, production storage format or key slot changed.
See VAULT_V3_EXPERIMENT.md for the format, recovery gates and limitations.
This is not production migration approval.

### Follow-up: generation authentication and recovery classification

Eight additional development-only tests verify the authenticated manifest,
exact-manifest commit marker and fail-closed recovery classification.
The record and generation suites passed all 15 tests; the complete Dart suite
passed all 636 tests, strict Dart analysis and supply-chain inventory passed. No production code or dependency versions changed. Whole-generation
rollback, durable filesystem transactions, platform key management and
on-device migration remain unverified. See VAULT_V3_EXPERIMENT.md.

### Release documentation reconciliation

The release guide now matches the tag-to-draft workflow, existing pinned
signer, exact artifact verification and manual publication policy. Current
status, test and Android guides distinguish the November 16 historical
evidence from the current candidate. iOS build artifacts are explicitly
unsigned; DNS routing does not establish leak-proof operation. The
shipping vault remains CBC, and dependency popularity is not a security
verdict. Relative Markdown link targets were checked across all 48 tracked
Markdown files; no missing file targets found (external URLs and anchors
not validated). CodeQL alerts 42 and 43 remain open and visible; see
RELEASE_SECURITY.md for rationale. No physical device acceptance or final
release approval is claimed.

### Final CI deprecation and security review (2026-11-27)

At 860fad3, hosted checks reported 40 successes, five skips and zero failures.
The Android log reported Node 20 action runtime deprecations, mobile_scanner
4.0.1 RenderScript deprecations, an Espresso manifest warning and Gradle
9 compatibility notices. Upgrade checkout to v5.0.0, upload-artifact to v6.0.0
and download-artifact to v7.0.0 at verified upstream commit SHAs; all three
manifests declare node24. These are runtime-transition versions, not claims
of newest releases. The artifact actions include upstream punycode fixes.
No signing, scanner, permission, artifact path or publishing gate changed.
Fresh hosted checks must establish upload/download and build compatibility.
Scanner camera, Gradle and SDK upgrades remain separate compatibility work;
no warning suppression or claim of zero build warnings.

Rechecked open CodeQL #42/#43 against the final Kotlin source: HTTPS,
no redirect following, and system-only Android trust with cleartext denied.
Keep both alerts open; fixed pins are not appropriate for arbitrary or
independently managed endpoints without an operational rotation plan.
The residual CA compromise risk, legacy CBC, supported old Android versions,
and interrupted engine-file lifecycle remain documented risks. ADB reported
no attached devices; physical migration, VPN and updater acceptance remain
unverified. The release must remain unpublished until the exact production
APK and device gates are satisfied. See RELEASE_SECURITY.md and
MOBSF_REMEDIATION.md.

### Camera and Gradle compatibility triage (2026-11-27)

The published mobile_scanner 6.0.11 archive was checked against the pub.dev
SHA-256. It still imports android.renderscript and uses ScriptIntrinsicYuvToRGB;
upgrading from 4.0.1 to that release would not remove the warning. It also
raises the iOS deployment floor to 15.5. The checked 7.5.0 archive has no
Android RenderScript imports or ScriptIntrinsicYuvToRGB references, but
requires Flutter >=3.29 and Dart ^3.7 (currently 3.24.0 / 3.5.0). Keep the
existing scanner lock pending an isolated SDK and scanner upgrade, Android
and iOS builds, and real camera permissions, QR import, torch and lifecycle
acceptance. Do not remove device support or substitute a fake camera fix.

Set org.gradle.warning.mode=all in the shared Android Gradle properties to
capture individual deprecation origins in Gradle and Flutter-driven builds.
This is a diagnostic change, not a Gradle 9 migration or a suppression.
The previous PR CodeQL summary was neutral while the Swift configuration was
still running; require completed Swift results and a refreshed summary.

## Private candidate resource sampler (2026-12-02)

Extended `tool/device_metrics.py` with explicit private package selection and disposable x86-64 emulator validation. PSS parser sums per-process summary entries without counting duplicate detail totals; CPU parser distinguishes exact package/process suffixes, includes newly observed `+` entries and excludes exited `-` entries. Six sampler tests and 24 existing packaging checks passed (30/30). Scope excludes standalone native children, so this is not total engine CPU/RAM. CPU is dumpsys-window-based, not interval-integrated; missing readings remain null.

Actual host smoke test: disposable Pixel_8 emulator API 37, exact retained Mihomo fixture APK SHA256 527593329f31bc4eb97bd45056fe2bf8478fc7386f61a6e6685fbdb78d0cfaf6 (older than current branch). Five PSS samples over approximately 36 seconds, min 123930 KiB, median 165846 KiB, max 172054 KiB. Android permission overlay was foreground; report `.cache/phase2-metrics-permission-overlay.json` is startup diagnostic evidence only despite its caller-supplied idle label. CPU was missing in that initial capture; live `+0%` output exposed the parser gap subsequently corrected and unit tested. A second attempt could not establish the foreground application, so no valid idle performance benchmark was produced. Docker daemon unavailable; no connected-load fixture executed. Emulator stopped; no physical device touched. No actual battery, throughput, whole-engine memory or comparative performance claim. No new APK/dependencies or production changes.

## Experimental Rust core session ownership (2026-12-02)

Replaced repeated owning wrappers around the borrowed TUN fd with a single CLOEXEC duplicate held by OwnedFd and registered in Tokio AsyncFd. Admission requires an already nonblocking fd and never changes the original's flags; non-Unix start refuses rather than simulating success. The session owns both TUN read/write futures, exits on EOF or I/O error, and does not split a short packet write. TCP pumps are tracked in a bounded JoinSet, aborted when their flow is retired, reaped on ticks and canceled/joined on normal session shutdown. FFI retains its main-task handle, waits up to two seconds on stop, and refuses replacement while the worker is unfinished even if the running flag is false. Android wrapper propagates a nonzero stop result so the existing teardown gate does not release descriptors on an unconfirmed stop. JSON parse diagnostics are fixed text. C header contract updated.

Verification: 22/22 Windows host Rust tests (`cargo test --locked --offline` after fetching a missing locked dependency online), including wait/timeout/retained worker admission and joined stalled pump. Android ARM64 `cargo check --locked --offline --target aarch64-linux-android --tests` with NDK 28.2.13676358 passed without Rust compiler warnings; two Unix-only descriptor tests compiled but were not executed. Host Clippy completed with four existing warnings in packet/protocol code (chunk iteration and three long constructors). Kotlin quality and 139/139 JVM tests passed after Android stop-result propagation. Flutter 716/716 is the previous baseline, not a fresh run. Lockfile unchanged; no new dependencies, native binary replacement, APK rebuild or release. Experimental Rust routing remains disabled in production; socket protection, authenticated protocol support, full IPv6/UDP/DNS, actual Android descriptor and shutdown acceptance, external blocking DNS cancellation, panic-path review and prolonged load testing remain open. No claim of whole-core production readiness.

## Experimental Rust flow budgets and host endurance (2026-12-02)

Bounded TCP per-direction channels to 16 messages and pending queues to four chunks (normal pump chunks at most 16 KiB), retaining data in the bounded channel when the application receive window is full. Avoided cloning app-to-upstream chunks during backpressure. Delay app-side FIN until pending upstream data is handed to smoltcp; delay upstream half-close until pending app data is queued. Disconnected upstream channel without EOF aborts the flow. Cap TCP ingress at 256 packets and reject oversized/unparseable inputs. UDP receive work capped at 16 datagrams per flow per tick; oversized return datagrams dropped and idle timestamps update on actual successful send/receive, not idle polling. This is bounded selected queue storage, not a measured total process-memory limit; existing direct UDP source semantics and experimental outbound restrictions are unchanged.

Five new host tests: saturated TCP queue across 100 polls, ingress/flow caps, UDP receive budget and idle expiration, 256 KiB exact loopback round trip with delayed receive and half-close, and 128 synthetic session shutdown cycles with eight stalled tracked tasks each (1024 task drop acknowledgments). Full Rust Windows suite 27/27 passed. Android ARM64 test compilation passed (not execution), Clippy completed with the same four warnings. No changes to Cargo.lock, dependencies, Kotlin/Dart, production engine selection or installed binaries. No new APK, phone tests, real-world VPN throughput/battery benchmarks, OS descriptor endurance or production load claims. Phase 5 has begun with host synthetic lifecycle endurance; Android and multi-engine endurance still pending.

## Dedicated performance checkpoint — library and packaging (2026-12-02)

Replaced the result-map persistence watcher (whole-map scan per result) with explicit changed-row batches, a fixed 750 ms coalescing interval, serialized encrypted Hive putAll, retained failed batches and retry backoff capped at 24 seconds. Newer writes are retained during failure; result writes are serialized with config deletion and skip nonexistent profiles. All application measurement writers use recordTestResults; direct writes to the reactive map are for hydration/test fixtures only. Closing initiates best-effort async drain, not power-loss durability. Source filtering now uses in-memory ownership (including shared sources and legacy single owner), with filter cache invalidation for attribution/timestamps and disposed workers. Four new regression tests verify 1000-profile source filtering with zero storage reads, 1000 updates in one batch with reopen, concurrent failure/retry, deleted-profile non-resurrection. Focused 69/69; full Flutter 720/720 twice, no settings/result save errors, five changed Dart files analyzed clean.

Opt-in matched host benchmark `flutter test --no-pub tool/library_performance_benchmark_test.dart --reporter expanded`: 2000 synthetic profiles, 7 alternating repetitions after warmup. Twenty uncached source changes legacy median 110289 us (94848–138751) vs current 9193 us (8788–12405), ~12.0x. 1000 individual queued writes (Future.wait, closer to previous controller behavior) median 102990 us (93007–132937) vs one batch 19155 us (17875–36455), ~5.38x; initial sequential-write comparison 163556 vs 19061 us (~8.58x) is not the previous asynchronous flush behavior. Exact readback and filter results verified. No Android timing inference. Logs `.cache/perf-library-benchmark-concurrent.log` and `.cache/perf-library-full-final.log`.

Incremental split build exposed unused ZIP space: ARM64 160311504 bytes, compressed member inventory nearly unchanged, ZIP/signature overhead 20542602 vs 45408 in prior clean split. ARMv7 154688315. Direct package task was rejected by existing private-build task admission; guard unchanged. Preserved generated apk/debug and incremental/packageDebug directories under `.cache/perf-incremental-rejected`, rebuilt using normal private `:app:assembleDebug` split flags and serialized workers; 139814312 ARM64 and 134191123 ARMv7, +10288 bytes versus prior optimized baselines. Both passed exact engine/overlay provenance, v2 debug signature and explicit +1 MiB total-size budget. `.cache/dual-direct-arm64-v8a-96244322.apk` SHA256 96244322c648c518fe7df0627ae43d5f32df44ad8c26fc1e239b1120851b9c70; `.cache/dual-direct-armeabi-v7a-c4d6dabe.apk` SHA256 c4d6dabe0ae1e2ce5c804823afd2c3f1d1b9a1d7188ee626c500fc98faeb5ba1. These precede final retry-backoff tweak. Size gate reports in `.cache/perf-clean-size-*.json`. Separate overhead-gate edit was interrupted by tooling and reverted; existing total-size gate remains. No release or physical acceptance.

UID measurement mode in `tool/device_metrics.py` requires private disposable x64 emulator and expected installed APK SHA256, verifies hash before/after, discovers user-0 UID, samples each visible UID process (including native children) and checks stable process inventory. Missing CPU/memory is null, partial totals rejected; no PID/name export. Six new mock/parser tests, 36 packaging/metrics tests passed. CPU remains dumpsys reporting window, not interval-integrated; process churn, isolated UIDs and external workers not included. Scenario remains caller-labelled; no energy claim. Device acceptance needs matched repeated idle, connected-load, recovery and hardware battery/thermal measurements; no 100% performance completion claimed.

## Performance benchmark harness and final clean split gate (2026-12-02)

Added the opt-in private x64 Mihomo matched echo benchmark (three exact 1 MiB transfers, 64 alternating 16 KiB writes/reads per transfer; fixed synthetic SOCKS destination only), bounded stage diagnostics, independent payload gate, and connected-idle UID PSS/CPU sampling tied to the exact installed engine APK. No external traffic forwarding is provided by the fixture. The three direct transfers on the retry completed in 1.050716636, 1.448402136, and 0.909881550 seconds (median 1.050716636 seconds); connection times including direct SOCKS handshake were 0.851190984, 0.996141722, and 1.011858851 seconds. These are echo workload timings, not sustained bandwidth or equivalent tunnel handshake latency. Initial direct-network assertion failed on attempt one; bounded readiness wait and stage diagnostics added. Retry installed and verified all four APKs, passed direct bulk and initial own-UID IPv4/IPv6 TCP, UDP, DNS and AAAA fixture markers, but independent instrumentation reported `shortMsg=Process crashed` before the matched tunnel run. No MIHOMO_ANDROID_ACCEPTANCE_PASS, tunnel timing or connected resource report. Root cause not established; no production crash attribution. Logs `.cache/perf-mihomo-acceptance-retry.log`; fixture and disposable emulator stopped. Docker Desktop started for local fixture and remains running. Host fixture, packaging and metrics tests 46/46 passed, fresh x64 APK builds and diagnostic probe compilation passed. OpenVPN and other engines do not have matched performance results in this checkpoint.

New `tool/build_dual_split_windows.ps1` preserves generated packaging state, uses normal private split assembly with serialized workers, validates engine hashes and signatures, and retains both APKs only after both pass the explicit size budget. Actual final clean run passed in 37s Gradle time, `PRIVATE_SPLIT_SIZE_GATE_PASS`; final files `.cache/performance-final-splits/dual-direct-arm64-v8a-8574d0d5.apk` 139814680 bytes SHA256 8574d0d59711bc5fc3662b8314cbc500c005883c457d597adcc1c9ae422d5dbd and `dual-direct-armeabi-v7a-50645c9c.apk` 134191491 bytes SHA256 50645c9c05ca5106ce78573561bc898fb526ffb6c5f0725da9eb37af5d06d8bb. Both v2 signatures and exact pinned engine provenance passed, growth 10656 bytes each versus prior optimized baselines, within chosen +1 MiB budget. Final APKs include retry-backoff tweak, not a public release. No physical installation or test. Full performance acceptance remains open pending repeated matched multi-engine device tests, sustained throughput and latency, startup/frame times, CPU/RAM, battery and thermal measurement. No new dependency or production engine replacement.

## Performance checkpoint — startup and cached UI statistics (2026-12-02)

Config hydration is now single-flight and explicitly awaited before auto-connect; the once-per-controller empty-library refresh runs after the first Home frame and after stored source preferences load. Populated libraries do not auto-refresh, and repeated Home mounts cannot repeat an empty-library fetch; manual refresh remains available. Notification permission is scheduled after the initial frame immediately before runApp wiring; VPN consent and launch auto-connect await the same future, including notification denial, rather than requesting two overlapping permissions. Vault recovery and persisted settings ordering unchanged. Visible configuration snapshots and statistics are memoized independently of result-only visibility changes, retain reactive reads on cache hits, and invalidate for source/ownership/config/result/date mutations. Statistics miss uses one pass over visible profiles. Visible snapshots and stats are unmodifiable; filtered sorting copies the list. Delete by stable hash so a detail sheet's older object cannot leave a deleted profile in the current snapshot.

Four new startup tests verify first-frame permission order and denial, gated retired-source hydration and single refresh, populated startup suppression, and immediate cache invalidation including delete of a rehydrated object. Existing focused tests 82/82, full Flutter 724/724, no settings/result save errors. Seven changed Dart files analyzed clean. Matched host benchmark on 2000 synthetic profiles with 1000 saved results, seven alternating repetitions after warmup: 200 repeated unchanged stats reads median 1375537 us legacy (1299625–1452888) vs 44 us cached (23–94). This is cache-hit work, not whole-frame or device startup latency. Same run source filter median 103502 vs 9453 us; queued writes 107334 vs 20949 us. Exact output equality verified. Logs `.cache/perf-startup-benchmark.log`, `.cache/perf-startup-full.log`. Device first-frame, frame timing, resource/battery and multi-engine benchmarks still open.

Mihomo prior instrumentation crash root cause remains unknown; added best-effort package-scoped exit-history reason metadata on failed probe (numeric reason and bounded label only, up to three historical entries, not necessarily causal). PowerShell syntax checked; not exercised against Android in this checkpoint. No new APK, release, dependencies, or physical-device acceptance; previous APKs predate these changes. Full performance phase remains open.

## Post-phone acceptance and CI recovery (2026-12-02)

Maintainer reports the private Redmi 13 ARM64 APK from 77c9c46 works. Exact retained artifact 139817940 bytes SHA256 eceede9bcf321fec2b59959c32ef1058e4f4363fa1a939106bed5fb57b04eff5. No detailed device matrix or timing data was supplied. Both failed hosted native source checks were fixed in c3ad504 by including MihomoJsonEncoding in the compile-only list. Both host jobs, factory job and unsigned iOS build passed at c3ad504; push and pull-request factory runs are separate. Repository API returned 0 open Dependabot and 2 medium CodeQL alerts #42/#43 (certificate pinning). System CA and hostname validation, strict HTTPS endpoints and no redirect fallback preserved; no alert dismissal or fake pins. Status, support and feature documents distinguish shipping v1.19.4 from the private candidate.

Mihomo performance harness: dedicated 240-second service test lifetime, independent probe job deadline, exact pass marker and successful instrumentation code required, three correctly labelled 1 MiB sample records required, final service cleanup requires completed job and success code; private probe package stopped in cleanup. Twelve synthetic PowerShell result tests and 46 Python fixture/packaging checks passed. Fresh x64 instrumentation compiled (engine-test 711bbaa07070a63423ba03ef252fa065e9002d10a54c8c3f0721b5df1466c89a, engine 823e91048aee0e35ec10e4ff50e3b4c7a9637a4866a27b3b985b92c8feabdf73). Subsequent owned emulator booted, but the prior tool session no longer exists, acceptance log is empty and no metrics report was generated. ADB lists no devices; no owned Mihomo fixture container remains. No benchmark pass or crash root cause claimed. Full Python discovery on Windows: 181 tests, 175 passed, 1 POSIX-mode assertion failed, 5 skipped; the specific mode assertion passed in isolated Linux. Full isolated Linux discovery encountered two missing-PyYAML errors; hosted factory checks passed. No permission assertion weakened.

Diagnostic resource admission: both existing SOCKS exit-IP and location fetch paths use a shared two-slot non-queued semaphore, with current session validated before work and at delivery (channel and port also checked at delivery). DNS-only, absent session and native tunnel refuse; no direct fallback. HTTP cache disabled, connection closed, original endpoint allowlist, response size cap, TLS system trust and hostname verification retained. Two new JVM tests for admission and session validity. Kotlin quality clean, fresh 141/141 JVM tests and x64 debug assembly passed. This bounds concurrent diagnostic network work, not total per-request elapsed time or network-wide traffic, and is not an independent security audit. Production release unchanged; new code has not been tested on Redmi 13.

## 2026-12-02 — expanded CI and warning-free experimental Rust core

At 0249270, the expanded stacked-PR Rust dependency-policy job 143353849159 (run 46850553265) passed with no advisory ignore changes, confirming source dependency-chain remediation. The independent clean sing-box/tun2socks candidate byte comparison job 143355670137 passed at that same head. This is native candidate reproducibility, not a complete APK or an independent security audit. Other hosted jobs still running at review. Removed all four prior Clippy warnings through typed checksum chunks, named VLESS construction, grouped Hysteria bandwidth and named AWG configuration fields. These change experimental Rust constructor signatures, not shipping Kotlin/Go engines or accepted runtime protocols. Three new tests cover checksum vectors and preservation of Hysteria/WG/AWG configuration values. Windows host Rust 31/31, strict Clippy -D warnings on Windows and Android ARM64 cross-target passed; added strict host Clippy gate in quality workflow. No new dependencies, suppressions or prebuilt binary replacement. No Android execution of these new changes. Local full default Android test/lint attempt was blocked by missing offline Mockito 5.1.1 cache; hosted full app checks remain required.

## Performance sampler identity and PSS admission (2026-12-02)

UID-mode resource sampling now inspects the full user-0 package/UID listing, rejects shared or ambiguous package ownership, and checks the same UID and APK hash again before publishing the report. Per-PID memory dumps with multiple or conflicting totals are treated as unknown, preventing accidental multi-process double counting; CPU validity remains independent. Four new regression tests cover ambiguous memory, shared UID, partial sample rejection and UID change before publication. Focused metrics and APK inventory/size suite: 41/41 passed. No device attached at this checkpoint; the sampler change is host-tested only. No dependency, production app, APK or release changes. Matched tunnel performance and actual device CPU/PSS/battery/thermal measurements remain open.

## Mihomo benchmark publication and cleanup gates (2026-12-02)

Performance reports remain in memory until matched probes, service completion, upstream marker counts and host cleanup pass. Publication uses a flushed temporary file in the same directory and a non-overwriting move. Install jobs require confirmed ADB transport and a unique Success marker with a 120-second per-APK deadline. Sentinel/handover probes now require the same bounded exact-result gate as the primary probe. Cleanup failures are isolated so later cleanup still runs and a successful test body cannot publish an accepted result after incomplete cleanup. Host-only PowerShell validation expanded from 12 to 22 cases, all passed; runner syntax and git diff checks passed.

Runtime attempt: owned read-only Pixel_8 emulator, API 37.1 image, retained engine APK 823e91048aee0e35ec10e4ff50e3b4c7a9637a4866a27b3b985b92c8feabdf73. First boot attempt failed because PowerShell treated pre-registration ADB stderr as fatal; retry reached boot completion. First APK install eventually succeeded, second was interrupted when the owned emulator was stopped after approximately three minutes of total runtime. Offline cleanup masked the earlier failure in the pre-fix runner. No fixture started, no metrics file, no tunnel or physical-device performance result. ADB lists no devices and no running fixture container remains. New install and cleanup gates have synthetic result tests but have not yet been rerun on an emulator. No app, dependency, APK or release changes.

## Fastest-profile selection and non-streaming install retry (2026-12-02)

The single-result benchmark banner selects the minimum working latency in one pass rather than allocating and sorting all working profiles. Disabled-source isolation, failed-result exclusion, missing-latency fallback and live result updates are preserved; equal latency retains the first visible profile. Larger top-N requests retain the existing sort. New regression test passed; focused Flutter 20/20, full Flutter 725/725, changed Dart analyzer clean. Matched synthetic host benchmark (2,000 working profiles, 100 selections, seven alternating repetitions, unique shuffled latencies): legacy median 93117 us (91833-104416), single pass 2606 us (2472-2802), same selected profile. Logs .cache/perf-fastest-benchmark.log and .cache/perf-fastest-full.log. No Android frame/throughput inference.

A second owned read-only Pixel_8 emulator booted and pushed the retained engine APK (101919260 bytes at 10.3 MB/s); benign ADB transfer progress on stderr became a terminating Receive-Job error. Installation completion and tunnel measurements were not established. Emulator stopped; no fixture container or attached device remains. The runner now has explicit opt-in NonStreamingInstall, captures both native streams as strings and still requires the exit code plus unique Success marker and existing deadline. Host synthetic PowerShell result suite 24/24 passed, syntax and diff checks passed. The new install path is not yet emulator-validated. No dependencies, native engine changes, APK build or release. Runtime performance acceptance remains open.

## Benchmark run accounting and installed-probe retry (2026-12-02)

Bounded benchmark sample uses hash-indexed progress and unique completion events. Completion requires an exact terminal result inventory for the current run instead of scanning the saved library. Duplicate/foreign/missing results are rejected, failure does not display a completion message, exception text is omitted, and same-screen individual tests are disabled during the run. English/Persian/Chinese error translations added. Two model tests and a failure-path widget regression added; full Flutter 728/728, changed Dart analysis clean. Matched synthetic host benchmark (2,000 cached results, 150 returned, 100 operations, seven repetitions): legacy median 114322 us (110180-161452), current median 754 us (701-1212), both report 75 responses. Logs .cache/perf-run-benchmark.log and .cache/perf-run-full.log. No Android throughput claim.

Corrected non-streaming install path verified on owned read-only Pixel_8 emulator: all four retained APKs installed, engine transfer 101919260 bytes in 8.151 s (11.9 MB/s). Independent initial performance probe then failed result validation; its detailed output was lost in the capturing PowerShell function, so cause remains unknown. No metrics report or tunnel acceptance. Emulator and fixture cleaned up; ADB reports no devices. Probe failures now retain bounded stage, result code, failure category and package exit-history metadata in terminating error rather than captured output. Four new synthetic diagnostic tests; PowerShell 28/28 and syntax checks passed. New diagnostic path not yet exercised in a runtime failure. No dependency, native binary, APK build or release changes.

## Independent benchmark ranking cache (2026-12-02)

Benchmark list ordering now reuses an immutable ranked list for unchanged reactive reads, invalidated by the existing filter epoch for source visibility, results and library mutations. Library filter/sort/pagination do not determine benchmark order; original comparator is preserved. Regression tests cover identity reuse, immutability, result changes, disabled source, deletion and pagination isolation. Focused Flutter 31/31, full 729/729, changed Dart analysis and diff checks passed. Matched synthetic host benchmark (2,000 profiles, 100 unchanged reads, seven alternating repetitions): old median 254230 us (217043-592471), cached median 70 us (61-151), equivalent ordered profiles. Log .cache/perf-rank-benchmark.log. This is a cache-hit measurement, not changed-input sorting or device speed. No dependency or native engine changes.

## Instrumentation raw result protocol correction (2026-12-02)

Third owned Pixel_8 retry installed all four retained APKs, then failed at direct baseline result validation with missing final status code and private package exit reason 10 (USER REQUESTED). No valid baseline or tunnel report. Android AOSP Instrument.java TextStatusReporter omits the final numeric code in pretty mode when a stream result is returned; raw mode includes it. Source: https://android.googlesource.com/platform/frameworks/base/+/refs/heads/main/cmds/am/src/com/android/commands/am/Instrument.java (onInstrumentationFinishedLocked). Both private Mihomo probe and service invocations now request -w -r; exact success gate unchanged. Two new host regression checks cover missing status and both raw invocations. 30/30 PowerShell result tests passed. No emulator or owned fixture remains; no native binary, APK or release changes. Raw mode runtime verification remains required.

## Bulk source refresh snapshot consolidation (2026-12-02)

Multi-source refresh of an existing library defers per-source full snapshot reparsing and publishes one final snapshot after all jobs settle. Mark potential writes before persistence so the final snapshot is not skipped after a partial failure. Single-source refresh remains immediate, and cold-start empty libraries publish the first available source before slow peers finish. Existing library stays available during network refresh, but newly imported profiles after the first snapshot may not appear until the batch settles. Three new host regressions verify exact snapshot count, shared attribution and partial network failure, independent single-source refresh, and early empty-library publication. Full Flutter 732/732, changed Dart analysis and diff checks passed; no new dependencies. This is measured storage-read count, not device latency or network throughput.

## Raw instrumentation runtime checkpoint (2026-12-02)

Read-only Pixel_8 emulator retry with raw Android instrumentation: all four retained private APKs installed, three direct 1 MiB echo samples accepted with MIHOMO_PERF_PASS and explicit INSTRUMENTATION_CODE: -1. Direct connect_ns: 403583116, 73791394, 126699219; echo_ns: 1213650155, 916471906, 1483609690. The independent local fixture confirmed three BULK_FIXTURE_PASS markers. Service then returned MIHOMO_ANDROID_SERVICE_FAIL phase=own-uid-payloads type=SocketException and explicit code 0; no tunneled payload marker and no valid paired metrics report. Underlying socket cause is not yet established. No production security check was weakened. Owned emulator terminated, fixture stopped; raw runtime log .cache/perf-raw-runtime.log. This is verified synthetic direct baseline only, not tunnel acceptance or a physical-device measurement.

## Direct Mihomo payload diagnostics and runtime acceptance (2026-12-02)

Private instrumentation now identifies IPv4/IPv6 TCP connection/echo, UDP echo and DNS A/AAAA failure stages, fixed exception class and numeric ErrnoException cause where present (bounded cause traversal, no raw exception message). Engine and independent runner source compile. Offline x86-64 Mihomo debug and instrumentation build successful; JVM 141/141, zero skipped. Private diagnostic engine SHA-256 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b; test APK d628ca8ee697ae8b578b9af1967f21afaf1c27390856c45dc7a6645c691e1afa. Compared to retained engine APK 823e91048aee0e35ec10e4ff50e3b4c7a9637a4866a27b3b985b92c8feabdf73, all packaged native library hashes and inventory identical; new APK is larger (122616743 bytes vs 101919260), not a size optimization. Used retained independent probe pair unchanged.

Disposable read-only Pixel_8 emulator with all four packages installed and DirectTun (without Performance): MIHOMO_ANDROID_PROBE_PASS and MIHOMO_ANDROID_SERVICE_PASS, each explicit INSTRUMENTATION_CODE: -1. Own-UID readiness required IPv4/IPv6 TCP/UDP/DNS A/AAAA, increased Android protect success count and outside sentinel blocked; independent probe required routes, DNS, absent legacy SOCKS listener and all payloads. Fixture observed all eight markers twice. Final MIHOMO_ANDROID_ACCEPTANCE_PASS, exit 0, owned emulator/fixture cleanup confirmed. Log .cache/perf-payload-runtime.log; build .cache/perf-payload-stage-build.log. No matched bulk or resource measurement in this run. Previous own-UID SocketException was not reproduced, and cause remains unknown; diagnostic failure output is compiled but not exercised by this successful run. No production routing changes, native changes, dependency changes or release. PR #29 prior head 765ae89 check snapshot: 22 passed, iOS pending, one OSV scheduled scan skipped; not evidence for the new commit.

## Matched performance report validation and low-memory evidence (2026-12-02)

Read-only Pixel_8 retry using exact prior diagnostic engine APK 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b: all four APK installs confirmed, direct probe terminated with instrumentation code 0, process-crashed, package exit history reason=3 LOW_MEMORY. Emulator configured for 3 GB but automatically raised guest memory to 4 GB. Failure occurred before tunnel startup, not proof of a tunnel forwarding defect; no valid direct/matched or resource report. Owned emulator/fixture cleanup confirmed. Evidence .cache/perf-matched-runtime.log and sanitized terminating error. Host had about 14 GiB free before a subsequent 6 GB temporary guest retry; saved AVD settings unchanged.

Added offline tool/mihomo_performance_report.py to derive comparison metrics from the same owned run's accepted runner log and UID-resource JSON. Requires exact four instrumentation success blocks, six bulk samples, upstream protocol markers, service/runner acceptance, exact engine APK hash and three complete stable UID memory samples; rejects partial/malformed/failed runs. Missing CPU remains unknown, payload goodput is not link capacity, and physical-device battery is not measured. Includes SHA-256 of both supplied evidence inputs; caller must verify they came from the same run and outer emulator exit/cleanup separately. Four new test cases (including multiple rejection subcases); 30/30 relevant Python tests, repository-wide Ruff and compileall passed. No dependencies, production engine changes or release.

## Matched Mihomo emulator benchmark accepted (2026-12-02)

Temporary 6144 MB guest allocation on disposable read-only Pixel_8, API 37 x86-64, unchanged saved AVD settings, no concurrent builds. Boot MemTotal 6067488 KiB, MemAvailable 5067768 KiB. Same engine APK 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b. All four installations, four raw instrumentation success blocks, both UID protocol gates, all eight fixture protocol markers twice, six BULK_FIXTURE_PASS markers, three connected PSS samples and cleanup passed; outer process exit 0. No production changes. The previous low-memory termination did not recur; this single repeat does not establish universal reliability.

| Metric | Direct SOCKS | Direct TUN Mihomo |
| --- | ---: | ---: |
| Connect samples (ns) | 251655592, 235237639, 549920477 | 27197595, 2654835, 7334566 |
| Echo samples (ns) | 754258230, 1094007403, 727982792 | 1864672950, 2145488269, 1428762218 |
| Median echo (ms) | 754.258 | 1864.673 |
| Median payload goodput (Mbps) | 11.122 | 4.499 |

Each sample sends and verifies 1 MiB in sequential 16 KiB request/echo chunks. Payload goodput counts one direction, not link capacity; direct connect includes SOCKS negotiation and is not directly comparable with tunneled connect. Tunnel median echo duration 2.47x baseline. Connected PSS (KiB): 110815, 110261, 110287, median 110287 (107.7 MiB), two stable processes each. CPU samples 0.0%, missing, 1.3%; complete-window median withheld. Emulator battery values are simulated, not consumption. Physical battery/CPU/thermal, startup p95 and other engines remain open.

Evidence: .cache/perf-6gb-runtime.log SHA-256 5558fac57a09350159b05a6b0522bfc592c44af5ef9854e4ef43c3a7ecb1982b; .cache/perf-6gb-metrics.json SHA-256 aee2e972a885667ef38c496efb216fce36f0edb0ccdd0a8df1050b6980987913; .cache/perf-6gb-validated.json generated using corrected BOM-aware offline validator. Windows PowerShell UTF-16 BOM decoding initially failed due to corrupted byte literal, corrected using codecs BOM constants; new encoding regression covers UTF-8, UTF-8 BOM, UTF-16 LE/BE and malformed data. Actual saved report validated; 31/31 relevant Python tests and repository-wide Ruff passed. Owned emulator and local fixture removed; no release or new APK.

## Repeat matched Mihomo performance and complete CPU sampling (2026-12-02)

Added opt-in private UID top-window sampling: exact selected PID set, two frames, 2 s interval, complete PID coverage in both frames, second-frame percentages summed, stable inventory before/after. Accepts the observed Toybox API 37 compact PID[%CPU header and regular PID %CPU; absent/malformed data remains unknown, no fallback to zero, percentages can exceed 100 across cores. A CPU-source failure does not invalidate independently valid PSS. Report carries method/window metadata; legacy dumpsys evidence remains valid. 36/36 relevant Python tests, repository-wide Ruff, compileall and diff checks passed.

Repeated the full disposable 6144 MB Pixel_8 API 37 benchmark with exact engine APK 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b. All four installations, four raw instrumentation success blocks, own/independent UID IPv4/IPv6 payloads, six bulk markers, three stable two-process UID samples, and teardown/fixture cleanup passed; outer process exit 0. No production engine code or APK changed. Direct echo_ns 958718674,1301698483,840039195; tunnel echo_ns 1771770867,2194359343,1356671053. Median direct 8.750 Mbps, tunnel 4.735 Mbps; median echo 958.719 ms vs 1771.771 ms. PSS KiB 110793,110282,110398; median 110398 (107.8 MiB). Complete connected idle CPU windows 0.5%,1.0%,1.0%, median 1.0% of one core. This is post-workload idle CPU, not active CPU or physical energy use. Previous baseline used the same binaries; throughput variation is not an optimization claim. Sequential 16 KiB stop-and-wait echo can amplify round-trip delay; a distinct pipelined workload is needed to separate this from sustained throughput. Do not silently change the matched baseline.

Evidence: .cache/perf-cpu-window-runtime.log SHA-256 aa2d6c518fb2a94b363041aac6471cf4819efe7947dfc40f9c7acb1a029f6824; .cache/perf-cpu-window-metrics.json SHA-256 9487e9af0f6838a0358b5ea7f1318e912f09442eb26740403a59c95c07034a70; .cache/perf-cpu-window-validated.json passed report validator. No physical CPU/battery/startup/other-engine acceptance or release claim.

## Distinct windowed Mihomo throughput experiment (2026-12-02)

Private instrumentation adds opt-in eight-chunk 128 KiB window before reading echoes, same 1 MiB per-direction workload, same fixed local SOCKS fixture, three repetitions per mode. Default 16 KiB stop-and-wait workload and historical evidence retained; both modes enforce the deadline after the final window as well. Separate MIHOMO_PIPE_SAMPLE/PASS markers, explicit -Pipelined runner option and --workload pipelined report option; mixed evidence refused. Host loopback fixture validates all 64 exact chunks under the eight-chunk window. This is bounded pipelined echo goodput, not sustained internet link capacity.

Offline private OpenVPN probe and instrumentation build successful. Retained engine APK SHA-256 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b; rebuilt probe APK 6809f84964660d3d6b1c1b1288bd2d43bd61f4e5e89c74efcbed98034b5c5150, probe-test d2ad25ee6c28267b70e67157c1bddb24d87bf69dba6f6384ffaf8b37a0b7f27d. Same-guest sequential/pipelined attempt on read-only 6144 MB Pixel_8 failed at first engine APK installation (120 s timeout, before traffic), with pre-consent cleanup warning. Outer emulator cleaned up; no accepted metrics. Fix: explicit bounded per-APK timeout 60-240 s (default 120 unchanged), failing filename and deadline reported, consent reset only after attempted consent setup (even if setup fails). Invalid option checks fail before ADB access. Retry stopped before launch because host free memory was below 12 GiB; no applications closed or saved AVD changes.

38/38 relevant Python and 38/38 PowerShell tests passed, repository-wide Ruff clean, prior sequential report still validates, script parses and diff clean. Runtime windowed acceptance and install/consent change verification pending. No production engine code, engine binary, dependencies or release changed.

## Warm library search corpus optimization (2026-12-02)

Cached normalized display text for visible configs keyed by identity, lazily built on a nonempty search and invalidated on library, attribution or source changes. Result-only ranking updates do not rebuild the corpus; controller close releases the cache. Original display name/address/protocol/owner text, including cross-field substring matches and legacy owner fallback, retained. Added regression for source rename, shared ownership changes, disablement, profile replacement, query normalization and cross-field matching. Matched synthetic host benchmark on 2000 profiles, 23 distinct queries and seven alternating repeats: legacy 18626/20636/29112 us min/median/max; cached 6091/7127/11834 us, 2.90x median speedup, 65.5% reduction. Exact result/order equivalence checked before timing; warm cache only. Additional in-memory display text; cold-cache and Android memory/rendering costs not measured. Initial immutable test-list failure and const analyzer hints corrected; focused 7/7, full Flutter 733/733 and changed-file analyzer clean. Diff checks passed.

Windowed emulator retry stopped before launch by existing 12 GiB free host RAM guard (12275416 KiB available at admission); no new runtime data or engine speedup claim. No other applications stopped, no production VPN routing changes, dependencies or release.

## Same-guest windowed versus sequential Mihomo acceptance (2026-12-02)

Read-only Pixel_8 API 37 x86-64, temporary 6144 MB RAM, 12 GiB free host admission gate passed. Retained exact engine APK 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b and probe pair from 5a291c3. Opt-in bounded 240 s per-APK installation deadline, all four installs confirmed. Windowed first, sequential second using AlreadyInstalled on the same guest. Both complete runs passed four raw instrumentation success blocks, both UID protocol gates, all eight fixture protocol markers twice, six exact 1 MiB payloads each, three stable connected PSS measurements and runner cleanup. Outer emulator exit 0 and owned cleanup confirmed, ADB and Docker inventory empty.

| Measurement | Sequential (16 KiB) | Pipelined (128 KiB) |
| --- | ---: | ---: |
| Median direct echo (ms) | 2282.358 | 1390.021 |
| Median tunneled echo (ms) | 2565.461 | 1806.063 |
| Direct goodput (Mbps) | 3.675 | 6.035 |
| Tunnel goodput (Mbps) | 3.270 | 4.645 |
| Connected median PSS (KiB) | 113346 | 118116 |
| Connected idle CPU median (%) | 1.3 | 0.0 |

All 12 exact payload samples accepted. Tunnel goodput was 42.0% higher with the larger request window; direct goodput 64.2% higher. Relative tunnel/direct goodput 89.0% sequential, 77.0% pipelined. Both workloads use identical binaries; not a production speedup. Sequential control ran second, so order and emulator host-load effects remain confounders; prior sequential runs varied substantially. CPU windows are post-workload idle (not active utilization), memory values are post-workload PSS; 0.0% is rounded sampled usage, not proof of no CPU use. No link-capacity or physical-device conclusions. Repeat with counterbalanced order and longer distinct workload before attribution.

Evidence .cache/perf-pipe-5604-window-runtime.log SHA-256 44321282f0c1d57f8d23c28a8692c7024a030e14ad0286289fe5cdbf939ac274; .cache/perf-pipe-5604-window-metrics.json SHA-256 cefc048d0721d13217503fa82b62c837857ac896879ffdc6f20ec4762661320b; corresponding -validated.json accepted by workload-specific report validator.

Evidence .cache/perf-pipe-5604-control-runtime.log SHA-256 acb8c73df76722007495f32945fc9a9f8042e841894300ad545a65233b5f8a6b; .cache/perf-pipe-5604-control-metrics.json SHA-256 6671f619232679b29131f83c5fa6c54d7e77e0129a13f49bbffb5ef385664963; corresponding -validated.json accepted by workload-specific report validator.

No production code, engine binary, dependencies or release changed.

## Longer bounded echo and concurrent CPU instrumentation (2026-12-02)

Opt-in -LongRun / --workload long: synthetic SOCKS target port 41007 (only approved fixture addresses), 512 x 16 KiB exact echo chunks, eight-chunk window, three samples each path, 45 s echo budget and bounded 170 s outer probe deadline. Separate LONG_FIXTURE_PASS and MIHOMO_LONG_SAMPLE/PASS inventory; rejects mixed markers, byte counts, inconsistent or overlapping monotonic timestamps. Sequential and 1 MiB windowed modes remain distinct.

Concurrent private UID sampler starts before the long tunneled probe, collects six candidate two-second top windows at five-second spacing, verifies installed engine APK and UID before/after, and retains only conservative device-uptime bounds and resource aggregates. Offline report verifies identity, clock and sample inventory, requires full containment in one accepted tunneled echo interval and at least three valid windows before publishing active median. Missing/unstable CPU is not zero. Samples after workload or spanning connection gaps are not active evidence. Concurrent sampling may itself affect throughput; no sustained capacity or physical power claim. All historical short reports still accepted by workload-specific validation.

Runtime attempt emulator-5606: temporary 6144 MB read-only Pixel_8, host admission passed, four APK installations succeeded with bounded deadline. Engine APK unchanged 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b; engine-test d628ca8ee697ae8b578b9af1967f21afaf1c27390856c45dc7a6645c691e1afa; long probe APK ce2fe43499b1e1809c30e7a4700abbbab7affe33a4a6f9bbbc5931f55106f610 and probe-test 7fcf015bdd7dd8795284ef1d0be431bc8ff54eaed7bcac1d780a81a4a867dc3a. Direct echo_ns 7967906400,6071133100,10427484800; three exact 8 MiB echoes and three fixture markers, instrumentation code -1. Median 7967.906 ms, 8.422 Mbps; direct-only evidence. Service failed phase=own-uid-payloads type=PayloadFailure stage=ipv4-tcp-echo category=SocketException errno=-1, code 0; no fixture tunnel TCP marker, no independent tunnel samples, no concurrent CPU collector execution. Root cause not established, do not treat as passed. Runtime log .cache/perf-long-5606-runtime.log SHA-256 bff8997bfe6867669801c0823a616273bc6ff7800538e2433db16ca199c96575. Metrics file absent, outer process exit 1, owned cleanup completed, ADB and Docker inventory empty.

Follow-up diagnostics split TCP write/read/integrity stages and preserve only a single allowlisted independent payload failure in sanitized host summary. No retry or readiness gate weakened. Rebuilt engine instrumentation (offline) and retained same engine and probe pair in .cache/perf-long-diagnostic-x64, new engine-test SHA-256 88bfb758bd0b59c62a67dd4aee1533ebe8a369bc00395bed178c1d6fb680790f. JVM cache inventory 141/141 passed, no skips/errors; 43/43 relevant Python tests, 49/49 PowerShell checks, repository-wide Ruff, compileall and diff check passed. Diagnostic runtime and active CPU still unverified. Host free RAM later 11902372 KiB, below 12 GiB admission; no further guest launched. No production code, engine binary, dependencies or release changed.

## Long workload repeat and active CPU acceptance (2026-12-02)

Read-only 6144 MB Pixel_8 API37 x86-64 emulator-5608, pinned engine 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b and diagnostic instrumentation from preceding checkpoint. All four installations, four raw instrumentation success blocks, six long fixture transfers, both UID protocol gates, complete connected PSS inventory and cleanup passed; outer exit 0. Direct echo_ns 4232524279,3869752485,3015460010; tunnel 5009565615,5304809251,7262695077. Median goodput 17.342/12.651 Mbps, median PSS 121099 KiB, idle CPU 0.5%. Concurrent resource sampler yielded one fully enclosed 13.0% CPU window; median withheld. Log SHA-256 4a3213582dea3766b3d1ef667ca91bc7acdd9456e8294dee31a673399c361e6f, resources ff199d2d547ba7d268c7b8fdd4941fa93cb9c628b5a5b1db0dffaa1c72bb212a; .cache/perf-long-5608-validated.json.

Added dense private active-only sampling: 12 consecutive targeted top windows, explicit zero interval, no PSS or battery calls, strict UID/clock/installed APK identity and exact sample inventory. Historical six-candidate reports remain valid. Second complete long run emulator-5610, same engine binary, updated instrumentation. Direct echo_ns 3369298543,3935885469,3597602640; tunnel 9156981056,6521916099,5703684384. Median goodput 18.654/10.290 Mbps; PSS 120968,121724,122527 KiB, median 121724; idle CPU 0.5%. Four enclosed CPU windows 20.5%,7.0%,14.5%,17.5%, median 16.0% of one core, accepted by offline validator. Both previous readiness failure stages did not recur; no root cause or performance speedup claimed. Log SHA-256 fbae89284e1cf640cd1eecf2776c8054deee06a9407fa02401b1b175179f2bc1, resources ad35ff7a9357b1c888dde3ff1d466ce7149b0c1307f0c2d631e7205846c3d272; .cache/perf-long-5610-validated.json.

Both engines then passed new lifecycle smoke on same emulator using exact installed APK and instrumentation hashes. Mihomo engine-test ef7f60f450cb49880afd036a1eb3239c99fad331d21a48370c7ce22301796d35, OpenVPN APK ce2fe43499b1e1809c30e7a4700abbbab7affe33a4a6f9bbbc5931f55106f610 and probe-test c3bd12104b702ccf94afdcf940529d36584419ba3fd9f2be3fa9434f0e21aff2. Private mode lifecycle requires clean state before each cycle, verified own-UID traffic, clean teardown and own-process /proc FD/task counts. Mihomo checks both IP families and denial sentinel plus exact upstream marker inventory; OpenVPN certificate TCP IPv4 checks TCP/UDP/DNS. Warm first-cycle excluded; no p95 under 30 measured cycles. Warm medians (service/verified traffic/stop) Mihomo 1290.595/5671.613/319.460 ms, OpenVPN 528.277/795.997/121.604 ms. These are not comparable traffic-readiness workloads. Mihomo FD after 105,105,105; threads 19,18,18. OpenVPN FD after 106,105,105; threads 18,18,18. Initial setup counts 99 FD and 15 threads each; short stable observation is not proof of no leaks. Reports .cache/perf-lifecycle-5610-mihomo-warm.json SHA-256 41297bcd54fea731827de173259c87c230b69393b43d14e104c275356cd089c4; .cache/perf-lifecycle-5610-openvpn-warm.json SHA-256 01fcc43f4d811a8d19c5c2b695014a63991ae149e1cb7a0cf5fbfd9fc9040cdc. Runner exited 0, owned emulator and Docker cleaned up, ADB and Docker inventory empty.

Lifecycle runner accepts only disposable x86-64 emulator, exact package/test hashes, bounded 1-100 cycles, distinct cold process-force-stop or warm same-process semantics. Exact raw status and sample inventory, bounded fixture lifetime, atomic exclusive publication after successful cleanup. Cold process mode, 30+ timing samples, full 100-cycle endurance not yet runtime verified. Profile-mode Flutter frame harness uses synthetic 2000-profile temporary encrypted Hive store, no platform connection/HTTP operations, 20 search changes and 12 scroll drags, bounded timing callback and minimum sample inventory. Unit aggregation tests passed; actual profile device measurements pending.

Validation: full Flutter 735/735, frame files analyzer clean; 51/51 focused Python, 49/49 PowerShell, repository-wide Ruff, compileall and diff checks; both private instrumentation builds succeeded, previous 141 JVM inventory unchanged (Gradle up-to-date). No production engine code, dependencies, release, or physical device changed. Phase 11 remains open for cold/warm p95, full endurance, root-cause investigation, actual frame measurements, cross-engine throughput and physical battery/thermal and resource evidence.

## Extended warm lifecycle and metadata-only cache optimization (2026-12-02)

Emulator-5612, temporary read-only 6144 MB Pixel_8 API37 x86-64, host admission passed, four APK installations verified using previously pinned lifecycle APKs. OpenVPN warm 31/31 own-UID certificate TCP IPv4 traffic/clean teardown cycles passed, identity and fixture cleanup confirmed, first cycle excluded. Median/p95/max service readiness 1257.1508/3377.0807/4283.9691 ms, traffic readiness 1500.8339/5304.6139/5374.1147 ms, teardown 140.72885/1410.8397/1492.4272 ms. FD after warm cycles 104-105, threads 17-20; final 104 FD/19 threads. Report .cache/perf-5612-openvpn-warm.json SHA-256 63b29414585304d2535b9ad1a01ebbae7dba649037dd7251151c1eac2a1dfc7. Same guest Mihomo series failed phase=own-uid-payloads type=PayloadFailure stage=ipv4-tcp-read category=SocketException errno=-1; prior diagnostic did not retain cycle number or fixture counters. Report absent; do not infer completed cycle count or root cause. Outer wrapper completed exit 0 because it explicitly reports each series independently; Mihomo failed. Owned emulator and fixture cleaned up; ADB and Docker inventory empty.

Updated private instrumentation adds failed lifecycle cycle index; runner emits only bounded-format diagnostic metadata and counts of allowlisted fixture markers (null if unavailable), not raw logs. Tests reject ambiguous, invalid-cycle and malformed diagnostic rows. Rebuilt engine-test SHA-256 57d487bd063a89cf3a34ad6d724b4b43e2aa2a099626339ea71c7687cb8a4202, probe-test 86c6b1e2932fc8795947e54159e2a412e03518f1baf9250a37321717191039a8, retained exact engine and probe APKs in .cache/perf-lifecycle-cycle-x64. New diagnostic runtime pending. No production native engine change.

Production Flutter optimization compares ordered source (id,name,isEnabled) projection without hash collisions; source metadata changes preserve dependent caches and pagination, while source identity/name/enablement, profile and owner changes continue to invalidate. Host synthetic 2000 profiles, 30 status-only updates, seven alternating repeats: forced-rebuild min/median/max 45199/48099/70040 us vs preserved 35/55/76 us. Baseline simulates old invalidation with extra equivalent list copy, not exact old binary. Output rows and ordering equivalent, cache identity checked. Focused 8/8 and full Flutter 736/736, changed-file analyzer clean; 52/52 focused Python, repository-wide Ruff, Android private diagnostic builds passed, prior 141 JVM inventory up-to-date. No new dependencies or releases. Phase 11 remains open.

## Scan batch indexing and durable failure evidence (2026-12-03)

Production ScanBatchIndex preserves first hash match and second-pass comparator (probe status, protocol preference, current latency, cached latency) while removing linear batch lookups from sort/attempt/recovery paths. Exact ordering parity on 500 synthetic profiles and all statuses/preferences, duplicate and absent identity tests, 38 focused controller/model tests and 738/738 full Flutter suite passed; analyzer clean. Matched synthetic host benchmark 500 profiles, 30 operations, seven alternating runs including index construction: legacy min/median/max 519618/572661/630026 us; indexed 5205/6422/9625 us. This is not a network or UI frame speedup.

Prior emulator-5614 session unavailable on reconnect; no accepted warm Mihomo or cold OpenVPN report found. Emulator stdout indicates shutdown; ADB/Docker inventory empty, exact prior run outcome unavailable. Added separate non-overwriting .failed.json lifecycle diagnostic evidence for handled setup/instrumentation/fixture/identity/cleanup failures after device preflight, with explicit failed status, requested and verified completed cycle counts, cleanup outcome, pinned hashes and sanitized failure counters. Existing failure path blocks reuse. Mocked end-to-end failed instrumentation test verifies cleanup and absence of accepted report. Abrupt interruption before publication remains unrecorded. Python 54/54, PowerShell 49/49, Ruff and diff checks passed. No new dependencies, native engine changes, physical tests or release. Phase 11 remains open.

## Isolated profile-mode UI lab and functional workload gate (2026-12-03)

Opt-in enableUiPerformanceLab permits only x86-64 assembleProfile with synthetic library entrypoint and no native candidate flags; isolated .uiperflab package/debug signing configured, ARM release rules unchanged. Four negative Gradle dry runs refused release, ARM, production entrypoint and experimental Mihomo flag; positive profile and ordinary ARM release dry runs passed. Initial offline build compiled Flutter profile Dart/AOT task, then checkProfileAarMetadata failed due to unavailable cached Flutter profile and AndroidX artifacts. Online resolution of existing dependencies failed (HTTP 403 on storage.googleapis.com/download.flutter.io Flutter embedding POM; timeout on existing storage.flutter-io.cn mirror). No substitute artifact/repository/dependency-version changes; no APK manifest or actual device frame timing evidence.

Extracted shared synthetic library fixture and workload. Host widget test 2000 profiles, 20 queries with exact result counts and rendered identities, 12 verified upward scroll movements, no refresh; profile harness uses same workload and requires kProfileMode. Host test is not a frame-time benchmark. Added offline frame report validator requiring profile-mode marker, exact workload, consistent distribution counts and finite ordered median/p95/max with budget count consistency; hash-binds supplied APK and report and exclusively publishes validated content. Runtime provenance still requires separate manifest, driver success and cleanup checks. Focused Python 57/57, PowerShell 49/49, full Flutter 739/739, changed-file Dart analyzer and Ruff clean; diff check passed. Existing engine acceptance and unresolved TCP read failure unchanged. Phase 11 remains open.

## OpenVPN cold p95, Mihomo failure evidence and duplicate import (2026-12-03)

Read-only 6144 MB Pixel_8 API37 x86-64 emulator-5616, all four pinned lifecycle-cycle APKs installed. Mihomo 31 warm cycles failed at first cycle: phase=own-uid-payloads type=PayloadFailure stage=ipv4-tcp-read category=SocketException errno=-1 cycle=1. All recorded fixture success/error counters zero, cleanup true, no accepted Mihomo report. Persistent failure evidence .cache/perf-5616-mihomo-warm.json.failed.json SHA-256 b7abcef79dcbd47f64007079aa935fed69c6728fc6827a28273ca8f1c6c893cf. No proof of whether upstream connection was accepted before failure; root cause unresolved. Same guest OpenVPN 30/30 process-cold verified traffic and teardown, process inventory empty between cycles, report accepted. Service median/p95/max 632.1566985/1311.305302/1353.618584 ms; traffic 902.811165/1478.52095/1489.98878 ms; stop 113.7715965/314.176325/392.228664 ms. Report .cache/perf-5616-openvpn-cold.json SHA-256 eca0d6c5f5734039bc00f1170c02a5a6d792fc13bd96dc1041801800f8de18d0. Wrapper correctly exited 1 for independent Mihomo failure; owned guest/fixtures cleaned, ADB and Docker inventory empty. Persistent wrapper log SHA-256 db3cce8a2c5fe42af4f01f67299c34b43d80715bc773d49a74f90a36aa461deb. OpenVPN controlled warm/cold p95 complete; no device boot or full app launch measurement.

Added bounded own-UID failure fields (protect success counts, running/held/active and network handle change boolean) before teardown, no handles/addresses/raw exception text; optional fixture stage counters enabled only for lifecycle mode. No retries, timeout changes or relaxed payload checks. New diagnostic APK built in .cache/perf-lifecycle-protect-x64, engine-test SHA-256 b391d397d0630fe1b9936bbfa0711558411b3c1ebde9e959351aecf6115e34e8; engine/probe/probe-test unchanged. Offline build initially failed due to cached AndroidX test AAR repository metadata; six cached runner/rules 1.2.0 and espresso-core 3.2.0 AAR/POM files matched SHA-1 cache paths and recorded SHA-256; local-only .cache/perf-test-cache.init.gradle uses restricted local Maven repository and version listing for these previously resolved versions. Build success, no tracked repository/dependency changes, JVM task up-to-date. Independent artifact provenance not established by cache hashes; runtime new diagnostics pending.

Production ConfigService batch dedup index copy now lazy, skips unchanged index persistence on source-only attribution. Test observes zero dedup write events for no-op and ownership-only, exactly one for mixed new profile batch, correct identities and owner sets. Encrypted synthetic benchmark same 2000-profile store, distinct matching 100-profile subsets, seven alternating repeats: legacy attribution min/median/max 4434/5903/28045 us vs current 1602/2079/61017 us; 30 no-op imports 4529/4816/13675 vs 4342/5124/8604 us. Legacy duplicate branch benchmark directly writes Hive, bypasses service mutation queue; no-op improvement not demonstrated, tail benefit not demonstrated, no network/device claim. Focused 21/21, full Flutter 740/740, changed-file analyzer clean; 59/59 focused Python, 49/49 PowerShell, Ruff and diff check passed. Phase 11 remains open: Mihomo root cause/warm/cold, full endurance, actual profile frames (dependency access), all-engine matched throughput, physical battery/thermal.

## Mihomo warm p95, OpenVPN 100-cycle endurance and combined filters (2026-12-03)

Read-only no-snapshot 6144 MB Pixel_8 API37 x86-64 emulator-5618. All four pinned retained APKs installed, engine 8d5efb44178ab018be608269d06a7e3f6f12b682326dd663098f528f9a5cbd8b, engine-test b391d397d0630fe1b9936bbfa0711558411b3c1ebde9e959351aecf6115e34e8, OpenVPN probe ce2fe43499b1e1809c30e7a4700abbbab7affe33a4a6f9bbbc5931f55106f610, probe-test 86c6b1e2932fc8795947e54159e2a412e03518f1baf9250a37321717191039a8. Mihomo warm 31/31 accepted, exact fixture inventory and cleanup passed; prior TCP failure did not recur and the added failure-only fields were not exercised. 30 warm observations: service median/p95/max 1389.873667/2534.923642/3065.63206 ms; traffic 6804.404947/12198.401242/15052.511891 ms; stop 195.4323085/468.806503/629.918489 ms. FD after warm cycles 104-105, threads 19-22. Report .cache/perf-5618-mihomo-warm.json SHA-256 bbd8eac6b446c3d0471621761c95324cab92203e530a5b529022853f3846dbb8. No root cause or independent UID lifecycle claim.

Same guest OpenVPN 100/100 continuous warm lifecycle accepted, first cycle excluded (99 measurements). Service median/p95/max 524.367068/1561.84669/4062.559544 ms; traffic 711.554926/1986.217629/6465.502389 ms; stop 56.624983/326.017052/1184.092637 ms. FD 104-105, threads 19-23 after warm cycles. First/last 10 warm median FD 105/104; threads 19/23. No monotonic FD growth apparent; thread trend unresolved, no leak-free or long connected memory claim. Report .cache/perf-5618-openvpn-warm.json SHA-256 c4c7eb89d277551c37ce10608561f74597a70dfc38703a59934aee12036e9b2a. Wrapper exit 0, runtime 543.79 s, owned emulator/fixture cleanup confirmed, ADB/Docker inventory empty. Wrapper log .cache/perf-5618-run.log SHA-256 4269df00cbe997ff87eeFE19eafd028447fe5fde20cbedfcef5f5df51aa9b166. No native engine changes, physical tests or release.

Production combined-filter optimization preserves exact predicate order, ownership rules, sort comparator null handling and tie ordering, removes intermediate lists and repeated reactive sort-mode reads. 192-case ordering parity matrix with 250 profiles passed; focused 10/10, full Flutter 741/741, changed-file analyzer clean. Matched synthetic warm corpus 2000 profiles, 36 cases, seven alternating repeats: previous multipass reference min/median/max 18787/20342/21463 us; current 15545/16913/17776 us. Reference invokes prior filtering body with supplied warm corpus, not old binary; current includes cache-key checks. 16.86% median reduction for this host workload only. Phase 11 remains open.

## OpenVPN audit and Mihomo cold failure, matched OpenVPN bulk workload (2026-12-03)

Read-only 6144 MB Pixel_8 API37 x86-64 emulator-5620; all four pinned installed APKs. OpenVPN audit repeat with probe-test 456f7e6766e5e7fee275eaf1a19691c2f2e07288432f5dcc540c9460d4292511 failed phase=tcp type=ConnectException cycle=4, cleanup true, no accepted report or snapshots retained by original instrumentation. Failure .cache/perf-5620-openvpn-warm.json.failed.json SHA-256 492a667dd9854054ed1766ebf2d6ad0c737b889ea37d26e60e7ecf7bdd7e782e. Mihomo cold 17/30 completed individual cycles; failed next process-cold invocation cycle=1 (overall 18) stage=ipv4-tcp-read category=SocketException errno=-1, protected_before=0 protected_after=0 running=true held=false vpn_active=true network_changed=false. All eight protocol fixture success counts 17, cumulative across prior passes, so no additional verified payload on failed cycle. Failure .cache/perf-5620-mihomo-cold.json.failed.json SHA-256 8a3034309e6e10990569ebe1cc881e1060bd72071d70b4b415cb223a05f518e4. Wrapper exit 1, 480.03s, owned guest/containers cleaned, ADB/Docker inventory empty. Log SHA-256 456f651ec855c76a5a625a2abcb4e0f2fdb5d811a9c4b547db385631b50312f3. Prior warm and endurance successes are historical, repeatability unresolved. Source inspection confirms native flag parsed in init before main assigns socket hook; no hook-order defect established. Need broker request/denial/liveness diagnostics; no production native code change.

Added opt-in OpenVPN warm thread audit (3-100 cycles), bounded stable own-process /proc task inventory, fixed coarse categories only, no raw names/IDs; baseline/first/final/settled_5s/settled_30s with stop-state checks. Complete ordered inventory required on pass; failure diagnostics can preserve validated partial prefix. Added automatic first/last ten-cycle median trend only for continuous warm runs with >=20 measured cycles. Earlier OpenVPN 100-cycle FD stabilized at 104; threads 19->23 first/last ten medians; Mihomo 31-cycle threads 19->22; both have growth, not proof of an OpenVPN-specific leak.

New private OpenVPN bulk probe uses exact 512x16 KiB chunks, eight-chunk window, 45s echo deadline, unchanged active-network transport/handle, 3 samples each direct/tunnel, fixed private TCP listeners. Owned disposable runner verifies both installed hashes/UID, loopback-only ports 11940 and 11941, disabled forwarding, exact upstream six success markers and raw code -1, clean teardown and exclusive report publication. Failed run gets separate failure JSON. Host socketpair echo and mock cleanup tests pass. Built probe-test 83c2f933b9ea2ffe05bd26bd4b16c9d6e6a51f9de1275a7ed5eff790dee1ea41 (58454 bytes) with unchanged probe APK ce2fe43499b1e1809c30e7a4700abbbab7affe33a4a6f9bbbc5931f55106f610 via existing local-only cache recovery.

Emulator-5622 accepted OpenVPN bulk report .cache/perf-5622-openvpn-bulk.json SHA-256 b90d630070e0f04b7d38b6a2df8e57e316731645f90a2c6e2dcbe77ac0b68d1e. Direct echo_ns 4589234591,6505538629,4972927026; tunnel 12496342425,9281794565,11134314732. Median payload goodput 13.4948419/6.0272110 Mbps, ratio 44.7%, median connect 213.679741/6.457165 ms (different paths; no latency advantage claim). All 48 MiB sent and echoed across six samples, ordinary own-UID TCP/UDP/DNS and clean teardown passed, exact fixture inventory persisted with timing evidence. Direct baseline uses raw TCP host-loopback mapping, unlike Mihomo SOCKS direct baseline; fixed order, no comparative engine speed claim. Focused Python 68/68, PowerShell 49/49, Ruff and diff checks passed, private APK built. No production dependencies or native engines changed.

Same emulator-5622, 31/31 OpenVPN warm audit passed with 30 measured observations and exact five thread snapshots. Total baseline/first/final/settled_5s/settled_30s 16/19/20/20/20; other 8/11/12/12/12, runtime 7 throughout, main 1 throughout, no recognized VPN-worker/session-executor/Binder prefixes. This only rules out observed matches to those coarse prefixes; Android thread naming/truncation may cause misclassification and Binder coverage is incomplete. No identity/stacks retained; persistent other growth unresolved. First/last ten warm medians FD 101/101, threads 18/20. Service median/p95 768.660558/1410.232946 ms, verified traffic 933.5718055/2311.452797 ms, teardown 53.5469515/240.598052 ms. Report .cache/perf-5622-openvpn-audit.json SHA-256 24f2e0aeee9ac72c28933aad0638a8bc7c465f40b464713ffd343d8e41bfd082. Bulk and audit wrapper exit 0, runtime 256.98s; log SHA-256 5cc1ba7d6853c9e19a56b020b4348b551d0c91836e008718b04730de3fef2de0. ADB and Docker inventory empty after owned cleanup. Phase 11 remains open; no production code or dependency changes.

## Mihomo broker failure localization and OpenVPN resource profiling (2026-12-03)

Added bounded-format counters for private broker diagnostics without exposing addresses, peer IDs or descriptors, while retaining existing authorization, descriptor validation and fail-closed behavior. Counters are independent atomic observations, not a transactional ledger. Android local descriptor negative test verified connections=6, malformed=3, denied=1, io_failed=1, success=1, all other error/rejection counters zero and live worker; test passed with raw instrumentation result -1. The broker test uses a synthetic callback, not a real protection bypass. Private app rebuild uses identical native library inventory and hashes compared with previous engine: libmihomo 8c70fec01e6892a356858f7ee148cadb3f0f53d3b44702563330965e9814699e, libtun2socks ec4f21d1ee14ccbab669156c5ae2be1b84bb23b98b69977f10886a8393e04438, libfdlauncher 5189d3829f80c7f91e6a7e625a97e3351f7e7ae01d7155ae596e3ed56241a327. App Flutter/Android code may differ from prior pinned baseline; not a controlled native optimization.

Emulator-5624, read-only 6144 MB Pixel_8 API37 x86-64, all four installed artifacts in .cache/perf-resource-broker-x64: engine aeb83a8d8eaee7ed0885a5904fa41026897438dfd4126b5c41e5ce1e5f50ccce, engine-test c7530da871ddb742b3727ac4cdea6380f52ac8cad93a68d8cde26a46a80076c0, OpenVPN probe ce2fe43499b1e1809c30e7a4700abbbab7affe33a4a6f9bbbc5931f55106f610, probe-test 976079b4cccbd904f52bd35844caa29b377b2fe561a2756462a86ed4c0e77f07. Cold lifecycle 2/30 individually verified, overall cycle 3 failed own-UID IPv4 TCP read SocketException errno=-1; broker connections=0 peer_rejected=0 malformed=0 denied=0 io_failed=0 security_failed=0 accept_failed=0 success=0 running=true alive=true; VPN active unchanged, running=true held=false. Cumulative eight protocol success counters all 2. Failure report .cache/perf-5624-mihomo-cold.json.failed.json SHA-256 8f0eb71f18e16a36bea1e951424ae9c337f47974924c9530d025629d61fbc6f4. No successful request reached broker during failed cycle; does not establish whether hook attempted Unix connection, nor TUN packet routing or native dialing root cause. No accepted cold p95.

OpenVPN resource-enabled bulk report .cache/perf-5624-openvpn-resources.json SHA-256 ee4c4e19314816dba1cc251583afd3cd458f4f1fd7f5a5fc9d34d63a4cbaa421. Three direct and three tunneled 8 MiB per-direction echoes accepted; median goodput 15.5964052494/10.5642252948 Mbps, median connect 462.985092/8.516572 ms, echo 4302.841772/6352.464296 ms. Connected idle span 251802256757..276804306932 ns, 19 total concurrent samples. Six enclosed idle CPU values 0.5,0.5,0.9,0.5,0.0,0.0 percent of one core (median 0.5); six idle PSS values 58394,58346,58328,58313,58311,58282 KiB (median 58320.5). One active qualifying CPU window 13.0%, insufficient for median (minimum 3). CPU intervals conservatively bracketed; PSS requires whole sample inside idle span and stable UID inventory. Sampler overhead and host variation prevent causal throughput claims; active densification pending. No power/battery or physical hardware claim.

Both private Android builds passed using prior verified local test dependency cache, JVM 141/141 zero failed/skipped; focused Python 70/70, PowerShell 49/49, Ruff and diff checks passed. No Flutter production changes in this iteration. First host preflight insufficient free memory; second preflight detected manually transcribed incorrect probe-test hash, corrected against build output before launch. Final wrapper exit 1 because Mihomo cold series failed independently of broker/OpenVPN passes; runtime 355.08s. Log SHA-256 b45f30e5469b6c55f2f6ed4c326e8abe30da69a05b975dec56b7881befb1cf82; owned emulator/fixture cleanup confirmed, ADB and Docker inventory empty. Phase 11 remains open.

## Dense OpenVPN active CPU and native trace candidate (2026-12-03)

Read-only no-snapshot 6144 MB Pixel_8 API37 x86-64 emulator-5626. Existing pinned OpenVPN app ce2fe43499b1e1809c30e7a4700abbbab7affe33a4a6f9bbbc5931f55106f610 and test 976079b4cccbd904f52bd35844caa29b377b2fe561a2756462a86ed4c0e77f07 installed. Active-only targeted sampling skipped memory/battery queries and inter-sample delay; reports explicitly distinguish sampling profile and reject memory records in active-only mode. Six 8 MiB per-direction echoes accepted with exact fixture inventory, unchanged route evidence and clean teardown. Median direct/tunnel goodput 11.9160498391/5.8513028078 Mbps, echo 5631.804575/11469.046502 ms. 32 resource records; 8 qualifying active CPU values 6.0,5.4,4.5,10.0,8.0,11.9,7.9,5.5 percent of one core, median 6.95%; 8 idle values 0.0,0.5,0.0,0.4,0.0,0.0,0.5,0.0 median 0.0%. No PSS sampled in this profile. Previous run measured idle PSS separately. Report .cache/perf-5626-openvpn-active.json SHA-256 340f4ada84ddd36a50132a12d752d9fd59ef6012348829680b23f69a718a1494; wrapper log SHA-256 9c262ef6907e0614cbcbdcff2d890c41cdae5932a9b8a1e2822e02120a42b791. Owned emulator/fixture cleanup confirmed, ADB and Docker inventory empty. Active CPU gate accepted for this controlled workload only; no physical battery or comparative engine speed claim.

Native investigation: existing direct TUN marker establishes stack startup, not delivery of traffic to the dialer. Pinned upstream source 0455d0d28c4526937380505153e65a843d8612e8 clean, Go 1.26.11, NDK 28.2.13676358, cached module verification passed, offline build. Default overlay regenerated byte-identically to retained prior overlay. New optional --hook-trace modifies only main.go, adds mutex-protected fixed-byte trace capped at 256 events with exclusive private sidecar creation; no raw traffic, addresses, errors or descriptors. Original protection control/ack decisions unchanged. Android parses at most 257 bytes, rejects malformed or over-cap files, retains only counters, cleans owned trace sidecar after confirmed child stop and stale exact session names on next start. Host failure parser requires valid own-UID failure, exact field inventory, cap consistency and count sum. Observations are bounded and may be truncated or incomplete; not proof of causal packet path. Test-mode success requires a valid positive acknowledgement count.

Diagnostic staging .cache/mihomo-hook-trace-emulator-jni, separate enableMihomoHookTrace flag restricted to direct x86-64 emulator debug tasks; no default/ARM native artifact replacement. HOOK_TRACE_PROVENANCE.json records locally reviewed source/overlay/native hashes (not signed provenance). Trace main.go SHA-256 8707f2e8708d1e26acf102723d80afc6d3d574b69e594be10b5043badb36c32a, libmihomo.so 16ea0402e591f262a9c11ef9d0ef147275ed76c1f6a7e126ed40c57cd347239f, libtun2socks.so unchanged ec4f21d1ee14ccbab669156c5ae2be1b84bb23b98b69977f10886a8393e04438. ELF API24 x86-64 gate passed; APK staged library hashes match manifest. Retained .cache/perf-hook-trace-x64/engine.apk SHA-256 e24a0687cc6719c7b4317c19885a2ad8c4bf4c70dfbae2e5c485e649eaa9d27f and engine-test-checked.apk e1d02fbdd5692b0ee23e43b6ec7513f9bcd6b460b88ba40787d9770e5e2d9018. Android debug build using existing verified local test dependency cache succeeded, JVM 142/142 no failures/errors/skips. Three negative Gradle dry runs refused non-direct, release and ARM trace flags; normal ARM release dry run passed. Python focused 78/78 including direct provenance tests, PowerShell 49/49, Ruff/diff clean. New trace runtime unverified; host free memory 11646592 KiB below 12 GiB threshold following builds, no additional guest launched. Prior broker zero-connection failure remains unresolved, no Mihomo cold acceptance or full endurance. Phase 11 remains open.

## Isolated Mihomo readiness correction A/B (2026-12-03)

Emulator-5628, read-only no-snapshot 6144 MB Pixel_8 API37 x86-64, prior pinned hook-trace engine e24a0687cc6719c7b4317c19885a2ad8c4bf4c70dfbae2e5c485e649eaa9d27f and checked test e1d02fbdd5692b0ee23e43b6ec7513f9bcd6b460b88ba40787d9770e5e2d9018 installed with prior OpenVPN probe package. Cold series failed first cycle stage=ipv4-tcp-read category=EOFException; VPN active unchanged, broker alive/running with zero connections/errors/success, hook trace events=1 (initialization only), all other hook counters zero, uncapped. No upstream fixture traffic; verified completed cycles zero. Failure .cache/perf-5628-mihomo-trace-cold.json.failed.json SHA-256 2f00e793b62088475d9b25c9c7f34b3011e676ca8a04b36d30902ffd265dcd36; log c981fcdd315d81ce555d5f99d15ec06b55ad84012febc6f2b47a398dc1f839a0. Cleanup passed.

Pinned upstream executor.ApplyConfig suspends tunnel, creates TUN listener, enters inner loading, initializes providers/profile, runs GC, then calls tunnel.OnRunning. Original overlay creates readiness marker inside ReCreateTun immediately after assigning listener. tunnel.isHandle accepts ordinary TCP only in Running state; handleTCPConn closes connection otherwise. Concrete premature-ready boundary found, consistent with no native hook or broker activity. Separate candidate moves marker publication after initial hub.Parse (synchronous ApplyConfig), verifies Running and live inherited TUN listener with LastTunConf under tunMux, keeps exclusive mode-0600 marker; no retries, delays, bypass or relaxed protection. --ready-after-config requires --hook-trace and separate Gradle enableMihomoReadyAfterConfig flag requires existing isolated trace flag. Normal default overlay/ARM artifacts unchanged. Offline Go modules verified; ELF API24 x86-64 gate passed; native candidate SHA-256 4efbd53579717b2721fe3bba82a1622a8a9e0eb722132c3c1a834c01bd6fcc0b; previous trace binary 16ea0402e591f262a9c11ef9d0ef147275ed76c1f6a7e126ed40c57cd347239f. Local-only diagnostic manifest, not signed provenance. Corrected APK ff0ec2a693d25ff487a1347ffceef386d0d8c175b29f7977e0aa0acb5131470e, same checked test hash as baseline. Exact decompressed ZIP entry SHA-256 comparison verifies only lib/x86_64/libmihomo.so differs, 242 entries unchanged, identical full test APK hash. Signing container/ZIP metadata not compared. Comparison report .cache/perf-ready-apk-comparison.json SHA-256 db3d05dfb8ffb0c8d524a552d4c575e9831dc9b9ce94d584a2051438556257ae.

Corrected emulator-5630 same guest configuration, pinned APKs installed, first cold cycle all eight upstream payload markers passed exactly once, 23 fixture TCP accepted, 23 auth accepted, 2 echo target/payload accepted, 15 target refusals (consistent with denial traffic, not separate proof). Failure phase=stop type=AssertionError cycle=1; zero completed cycles, no accepted report. Failure .cache/perf-5630-mihomo-ready-cold.json.failed.json SHA-256 a9784b9ec8a46a2277d1431a806f766386997a86ca644952805deedc7cad1abc; log 4473f0cfa81478501358c0509f69beba1f5cfa91e7518278f70ae4004d42de46. Cleanup wrapper true; emulator/fixture inventory empty. Initial payload success supports candidate but different guest and teardown failure prevent repeatability or definitive root-cause claim. New instrumentation separates stop-callback-timeout, stop-callback-failed, stop-running, stop-held, stop-cleanup-pending, stop-private-files and stop-resource-inventory, same assertions and timeout. Retained engine-test-stop.apk SHA-256 546ea945fffb59362119d000bfaa6f3264e238b718e779d694222156fbc9eede. Android build passed; JVM task up-to-date (142 prior inventory), 83 focused Python tests and 49 PowerShell checks passed, Ruff/diff clean; refusal without trace and normal ARM release dry run passed. No runtime of updated stop instrumentation because free host memory 11614680 KiB below 12 GiB admission threshold. No new dependencies or production promotion. Phase 11 remains open.

## Repeated corrected Mihomo cold lifecycle and failure evidence (2026-12-03)

Read-only no-snapshot 6144 MB Pixel_8 API37 x86-64 emulator-5632, pinned corrected engine ff0ec2a693d25ff487a1347ffceef386d0d8c175b29f7977e0aa0acb5131470e, detailed stop instrumentation 546ea945fffb59362119d000bfaa6f3264e238b718e779d694222156fbc9eede and companion probe ce2fe43499b1e1809c30e7a4700abbbab7affe33a4a6f9bbbc5931f55106f610. All three installations passed. 23/30 process-cold cycles individually verified with exact installed package identity at preflight, empty process inventory between cycles, own-UID dual-stack payload, successful native protection, hook acknowledgement, denial sentinel and teardown. Cycle 24 parse_block rejected instrumentation result; no recognized failure marker, so no established failure cause. Cumulative eight protocol success counters exactly 23 each, TCP accepted/auth accepted 449 each, echo target/payload accepted 46 each, target refused 265, UDP association idle 6, other listed failure counters zero. No additional upstream payload on failed cycle. Failed report SHA-256 d0dd736e923c02a79dd12ae02b49919caee211c5060fccade5f0a12e708ebf2a at .cache/perf-5632-mihomo-ready-cold.json.failed.json; wrapper log SHA-256 42e58850a02bf1b3ea0e8cf621648009519c019eba8755386cafbafc8f00be98. Cleanup true; owned emulator and fixture stopped, ADB and Docker inventory empty. The old runner did not retain raw numeric instrumentation code, exit history or completed samples on failure; cannot reconstruct them retrospectively. No accepted p95, repeatability or production promotion.

Updated lifecycle runner classifies missing/multiple/invalid/numeric result codes, fixed crash/abort/error categories and transport-or-deadline failures, stores failed instrumentation SHA-256 and up to three package-specific historical exit reason codes/labels before forced cleanup. Completed validated batches and their hashes retained separately in failed report with no acceptance summary. Historical exit reasons are not proof of causal attribution; failed warm single-batch partial cycles remain unavailable. Regression verifies crash after one successful cold batch preserves its timing row and hash, retains sanitized exit history and refuses accepted report. Focused Python 86/86, Ruff and diff check clean. No native binary, security gate or dependency changes. Phase 11 remains open.

## Local SOCKS startup deadline enforcement (2026-12-03)

LocalSocksReadiness now uses monotonic nanosecond overall and per-attempt deadlines, recalculates remaining connect/read timeout with positive millisecond rounding for every response byte, rejects successes beyond deadline and keeps RFC1929 exact response/credential handling and secret-array clearing. Existing per-attempt cap 750 ms, retry interval 100 ms and no-auth downgrade rejection retained. Both real local server regression tests pass: slow greeting 250+250 ms, authenticated greeting/response 250+250 ms, each with overall 400 ms budget. Tests verify rejection, not a hard wall-clock limit; Java blocking write/OS scheduling not made cancellable by this change. Both callers use loopback. Full Android JVM run 144 tests, 0 failures/errors/skips; initial offline dependency cache metadata failure resolved using existing verified local-only init script, no version or repository changes tracked. Diff check passed. Host free memory initially 11639868 KiB (<12 GiB admission), subsequently 8758504 KiB after build. No emulator launched, ADB and Docker inventory empty. Corrected Mihomo 23/30 evidence remains latest, cold p95 and full endurance not accepted. No new APK or release.
