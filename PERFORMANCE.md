# Performance and reliability status

Published [v1.19.4](https://github.com/kiacoder/blackout-kit-mobile/releases/tag/v1.19.4) (2026-11-27, source 43c6d91; app version 1.19.4+2064). No matched physical-device throughput, battery, PSS or CPU benchmark is established for this release. The dated checkpoints below are historical; see [engineering acceptance](docs/ENGINEERING_ACCEPTANCE.md).

## Development measurements — 2026-12-02

The private v1.20.0 development build has measured host library improvements:
source filtering (20 changes on 2,000 profiles) 110.289 ms to 9.193 ms;
1,000 queued individual writes 102.990 ms to 19.155 ms with batching;
200 repeated unchanged Home statistics reads 1,375.537 ms to 0.044 ms.
The single-fastest-profile lookup (100 selections across 2,000 working profiles,
7 alternating repetitions) improved from 93.117 ms to 2.606 ms median
by replacing a full sort with a single pass. Equal latency retains the first
visible profile. Benchmark completion accounting (150 sampled results out of
2,000 saved results, 100 operations, seven repetitions) improved from
114.322 ms to 0.754 ms median, while validating the exact returned result
inventory. Cached unchanged benchmark ranking reads (2,000 profiles, 100
reads, seven repetitions) improved from 254.230 ms to 0.070 ms median;
ranking is recomputed when visibility or results change. These are matched
synthetic host medians, not Android rendering or device throughput.
Warm library search (2,000 synthetic profiles, 23 distinct queries, seven alternating repetitions) improved from 20.636 ms to 7.127 ms median by caching normalized display-only search text. Search results and sort order matched; ownership, source names and profile changes invalidate the corpus. The cache adds memory use, and cold-cache or physical-device performance is not measured.
A populated multi-source refresh now reads one final library snapshot
instead of one per successful source. An empty library still publishes
its first available source early. Snapshot counts are regression-tested;
no refresh wall-clock speedup is claimed.
The private ARM64 and ARMv7 debug APKs at 77c9c46 passed the clean split size gate
(139,817,940 and 134,194,751 bytes). Maintainer reported general Redmi 13 success;
no numerical phone measurements were recorded. The raw-output emulator retry accepted three direct 1 MiB echo samples
(median connection 126.699 ms, echo 1,213.650 ms); the VPN service then
failed its own-UID payload check. A subsequent diagnostic non-performance
run with byte-identical native libraries passed own-UID and independent-UID
IPv4/IPv6 payloads, socket protection and teardown. The original socket
failure remains unexplained. A matched retry on the same diagnostic APK
failed before tunnel startup: Android reported LOW_MEMORY (exit reason 3)
for the direct probe under a 4 GB guest. A subsequent 6 GB disposable guest run passed all six matched echo samples, both UID protocol checks, connected PSS inventory and cleanup. Median direct echo 754.258 ms (11.122 Mbps payload goodput), tunneled echo 1,864.673 ms (4.499 Mbps); connected median PSS 110287 KiB across two processes. The first run had only two complete CPU samples. A repeat with the same APK and a targeted two-second top window passed all six echo samples and all three stable UID resource samples: median direct 8.750 Mbps, tunnel 4.735 Mbps, connected PSS 110398 KiB, idle CPU 1.0% (0.5%, 1.0%, 1.0%). This accepts the synthetic connected-idle CPU sampling gate, not active CPU, physical battery, or a production performance improvement. These are synthetic x86-64 emulator results, not physical-device throughput or battery consumption. Broader repeatability, active CPU, thermal, battery, startup and all-engine performance gates remain open. See [engineering acceptance](docs/ENGINEERING_ACCEPTANCE.md).

## Historical checkpoint — 2026-11-16

> **2026-11-16 continuation update (historical):** overall ~26%.
> Latest preservation/security/build review: [review](docs/CONTINUATION_REVIEW.md).
> Official-release-hash-verified Mihomo Linux core: **11 integration tests passed**.
> **30 JVM host tests / 33 Python tests passed (29 factory + 4 artifact checks); eleven-file Android API check passed, including VpnPlugin against official Flutter Java declarations.**
> Android ARM64 candidate verified but API34-targeted, NOT packaged/device-tested.
> Mihomo remains disabled by default; no APK/full Flutter build or server deployment.
> See [detailed evidence and limitations](docs/MIHOMO_CORE_PROGRESS.md).


No CPU/battery/memory/startup improvement is claimed without measurement. New offline
factory bounds input bytes, nesting and profile count, deduplicates before output,
and does no network work. App exports cap encoded output at 8 MiB; they still build
strings in memory and should be profiled for large libraries. New export screen
prepares on selection rather than every widget build. Clipboard payload limits vary
by Android version and platform failures are handled without logging the payload.

Process cleanup now escalates after a 500 ms grace interval, with a second bounded
wait. Two children can cost up to ~2 seconds total; this needs lifecycle/ANR testing.
No new daemon, periodic poller or engine dependency was added to the APK.

Device benchmark plan: at least 30 cold/warm starts per engine, median/p95 tunnel
readiness, peak RSS, idle/active CPU, 30-minute battery runs, throughput/latency under
loss, 100 switch/stop cycles and FD/thread/process counts after teardown. Use identical
servers/profiles/network/thermal conditions. Verify DNS and leak behavior before
optimizing speed; do not call a SOCKS handshake successful VPN forwarding.

Milestone 2: the installed-engine checker discards stdout/stderr directly rather than
capturing an unbounded string or leaving a blocked common-pool reader. Host tests verify
silent and noisy process deadlines. YAML conversion caps input at 1 MiB, depth at 32
and expanded nodes at 20,000. These bounds are not Android performance measurements.


### Windowed echo follow-up (2026-12-02)

Added an opt-in 128 KiB pipeline (eight 16 KiB chunks before reading echoes) with the same 1 MiB synthetic payload and unchanged local fixture. Sequential 16 KiB workload remains the default; reports label window and reject mixed evidence. Host fixture tests and private Android probe build passed. Same-guest control attempt timed out installing the engine before any traffic; a retry was blocked by the host-memory admission gate. The subsequent same-guest window-first comparison passed both complete workloads. Pipelined median direct/tunnel goodput was 6.035/4.645 Mbps versus sequential 3.675/3.270 Mbps (1 MiB per direction, three repeats each). The larger application window increased measured tunnel goodput by 42.0% in this run, not an engine speedup. Fixed run order, emulator variability and small sample count prevent causal attribution or a general throughput claim. Installation timeout remains bounded (120 s default, 60-240 s opt-in), and VPN consent is reset only if its setup was attempted.


### Longer bounded workload and active CPU follow-up (2026-12-02)

Added a distinct opt-in 8 MiB per-direction workload, three repetitions per path, 128 KiB window, fixed local synthetic endpoint and 45 s echo deadline per sample. Direct baseline passed 3/3 (median 7,967.906 ms, 8.422 Mbps). Tunnel readiness failed at own-UID IPv4 TCP echo (SocketException, errno unavailable) before independent tunnel traffic or concurrent sampling. No complete long-run metrics published. Active CPU collector is implemented, with conservative device BOOTTIME bounds and full-window containment in accepted tunneled echo intervals; requires at least three eligible windows for a median. Active runtime acceptance remains open. Separate short workloads and their accepted reports remain valid.


### Extended throughput and active CPU accepted (2026-12-02)

Two subsequent full 8 MiB direct/tunnel runs passed on the same retained engine APK. Direct/tunnel median payload goodput was 17.342/12.651 Mbps (resource sampler) and 18.654/10.290 Mbps (denser active CPU sampler). The old sampler produced only one fully overlapping CPU window, so its active median was withheld. The new collector uses 12 consecutive targeted windows without PSS/battery dumps or five-second pauses; four fully enclosed windows passed (20.5, 7.0, 14.5, 17.5%, median 16.0% of one core). Post-workload PSS medians 121099 and 121724 KiB, idle CPU 0.5% in both. The intermittent readiness failure did not recur; root cause remains open. Same engine binary, not a production speedup. Host variation and sampler overhead preclude causal comparison.

Lifecycle instrumentation now measures service readiness, verified own-UID traffic readiness, teardown and own-process FD/thread counts separately. Both three-cycle warm smoke tests passed; the first cycle is excluded from warm medians. Mihomo medians 1290.595 ms service, 5671.613 ms traffic including the dual-stack and denial sentinel, 319.460 ms teardown. OpenVPN certificate IPv4 medians 528.277/795.997/121.604 ms. Different traffic checks make the traffic-readiness durations noncomparable. FD/thread counts after initial framework initialization stabilized during these two later observations; no leak-free or p95 claim.

| Remaining performance gate | Evidence state |
| --- | --- |
| Mihomo 8 MiB matched goodput | Two accepted synthetic emulator runs |
| Mihomo active CPU | Four fully overlapping windows accepted |
| Intermittent own-UID TCP failure | Did not recur in two runs; root cause unresolved |
| OpenVPN/Mihomo startup & teardown | Instrumentation and three-cycle warm smoke passed; 30 measured cold/warm starts pending |
| Endurance (100 cycles) | Runner implemented; full run pending |
| Flutter frame timings | Opt-in profile-mode synthetic library test and aggregation tests implemented; on-device profile run pending |
| Engine-level throughput tuning and all-engine matched comparisons | Pending; no bottleneck attribution yet |
| Physical ARM CPU/PSS, 30-minute battery/thermal, recovery, loss and long-running resource measurements | Pending authorized hardware measurements |

The lifecycle runner is installed-only, restricted to an explicitly selected disposable x86-64 emulator with exact app and instrumentation APK hashes. Use python -m tool.lifecycle_performance --help for the opt-in cold/warm modes and bounded 1-100 cycles. The Flutter frame test requires a disposable device, profile mode and BLACKOUT_PERFORMANCE_LAB=true; it uses temporary synthetic storage, not app.main or real profiles. Run with the existing integration driver using flutter drive --profile --driver=test_driver/integration_test.dart --target=integration_test/library_frame_performance_test.dart --dart-define=BLACKOUT_PERFORMANCE_LAB=true -d <DISPOSABLE_DEVICE>. Do not install the profiling app over a real user installation.

### Warm-start p95 and refresh-cache preservation (2026-12-02)

OpenVPN certificate/IPv4 TCP fixture passed 31 same-process connection/teardown cycles on disposable Pixel_8 API37 x86-64; 30 measured warm cycles after first-cycle exclusion. Service readiness median/p95 1257.151/3377.081 ms, verified traffic 1500.834/5304.614 ms, teardown 140.729/1410.840 ms. Post-teardown FD 104-105 and threads 17-20 over the 30 warm observations; no monotonic FD growth claim beyond this series. Mihomo 31-cycle series failed at own-UID IPv4 TCP read with SocketException, errno unavailable. No accepted Mihomo report or p95; root cause unresolved. Failure cycle index and allowlisted fixture counters are now retained for future diagnostics, unavailable counters are null. No security checks skipped.

Library cache invalidation now projects only ordered source IDs, names and enabled flags. Metadata-only changes (count, error, last fetched) retain visibility, search, ranking and pagination caches while still publishing source status updates. Regression covers rename, disable/enable and deletion. Synthetic host comparison with simulated previous unconditional rebuild, 2000 profiles, 30 updates and seven alternating repeats: median 48.099 ms forced rebuild vs 0.055 ms cache preservation. Forced rebuild includes an equivalent profile-list replacement, so not an exact prior-binary comparison or device/UI speedup. Full Flutter 736/736, relevant Python 52/52, changed-file analyzer clean. Both updated diagnostic APKs built; runtime diagnostics not rerun. Cold/warm p95 for remaining engines, 100-cycle endurance, actual frame timing, engine-level tuning, all-engine comparisons and physical battery/thermal measurements remain open.

### Indexed scan candidate lookup (2026-12-03)

Per-batch identity index replaces repeated linear searches in the second ranking pass, connection attempts and retained recovery queue. First duplicate identity wins, preserving previous lookup semantics and existing comparator, eligibility and tie behavior. Synthetic host benchmark (500 profiles, 30 ranking/lookup operations, seven alternating repetitions; includes index construction): legacy median 572.661 ms, indexed median 6.422 ms (89.17x, 98.88% less time). This measures ranking and lookup, not connection duration. Exact ordering parity tests cover all statuses, cached/missing latency, protocol preferences and unknown identities. Full Flutter 738/738, focused 38/38 and changed-file analyzer clean.

Emulator-5614 session output unavailable after reconnect; neither expected accepted report exists. ADB and Docker inventory empty. No startup or reliability gate credited. Lifecycle runner now writes a separate exclusive failed JSON report for handled execution/cleanup failures, with bounded diagnostic metadata and cleanup outcome, while never publishing accepted metrics for a failed run. Abrupt termination can still prevent a failure report. Focused Python 54/54 and PowerShell 49/49 passed.

### Isolated Flutter profile workload (2026-12-03)

Added opt-in enableUiPerformanceLab Gradle property restricted to assembleProfile, x86-64, the synthetic library entrypoint and no experimental-engine flags. Lab profile package is configured as com.blackoutkit.vpn.uiperflab with debug signing; normal ARM packaging is unchanged. Release, ARM, incorrect target and conflicting Mihomo flag dry-run refusals passed; permitted profile and ordinary ARM release dry runs passed.

Actual profile packaging remains blocked: offline resolution lacked profile Flutter embedding/x86_64 artifacts and AndroidX dependencies; online attempt returned HTTP 403 from the configured Flutter artifact repository and timed out at its existing mirror. Dart profile compilation completed in the original build before dependency resolution failed. No profile APK or device frame timings accepted. No dependency versions or repositories changed.

Shared synthetic workload now has a host widget regression verifying 20 exact search-result counts and rendered tile identity, 12 actual upward scroll movements and no pull-to-refresh. Profile reporting requires profile mode, all expected workload fields, equal frame inventories and consistent timing distributions/budget counts; missing/skipped reports rejected. Host smoke is functional evidence only. Full Flutter 739/739, focused Python 57/57, PowerShell 49/49 and changed-file analyzer clean.

When the existing profile artifacts become available, build from android with gradlew :app:assembleProfile -PenableUiPerformanceLab=true -Ptarget-platform=android-x64 -Ptarget=integration_test/library_frame_performance_test.dart and -Pdart-defines containing the base64 encoding of BLACKOUT_PERFORMANCE_LAB=true. Verify manifest package, APK SHA-256 and x86-64 native inventory before using the existing integration driver on an owned disposable emulator. Use a fresh FLUTTER_TEST_OUTPUTS_DIR for each run. Validate the resulting integration_response_data.json with python -m tool.ui_frame_report --input <report> --apk <apk> --expected-apk-sha256 <hash> --output <new-report>. Successful driver exit and cleanup evidence remain separately required. Do not install over a real user app.

### OpenVPN cold-start p95 and duplicate-import persistence (2026-12-03)

OpenVPN process-cold 30/30 cycles accepted on disposable Pixel_8 API37 x86-64. Median/p95 engine readiness 632.157/1311.305 ms, verified traffic 902.811/1478.521 ms, teardown 113.772/314.176 ms. Warm and cold p95 accepted for controlled certificate IPv4 workload; not app launch or device-boot timings. Different emulator runs prevent causal warm/cold speed claims. Mihomo warm 31-cycle series failed at cycle one, own-UID IPv4 TCP read, SocketException with no errno and zero recorded upstream payload/error markers; no accepted report. New persistent failure report captured this. Updated private instrumentation records successful protect counts before/after failure and VPN state; opt-in fixture markers distinguish accepted sockets, SOCKS auth, target and echo payload. Root cause remains open; new instrumentation compiled but not runtime exercised.

Batch duplicate import now defers dedup index copy until a new identity is found and skips index writes for attribution-only changes. Actual encrypted Hive synthetic comparison, 2000 profiles, 100-profile subset, seven alternating repetitions: median attribution update 5.903 ms legacy vs 2.079 ms current (2.84x); 30 no-op imports median 4.816 vs 5.124 ms, no improvement claimed. Current attribution maximum 61.017 ms, so no tail improvement claim. Baseline reimplements old duplicate branch directly on the same synthetic encrypted store; excludes controller refresh and network. Regression checks exact identity-index watch events, source ownership and mixed new/duplicate imports. Flutter 740/740, focused 21/21, Python 59/59, PowerShell 49/49, analyzer/Ruff clean.

Android diagnostic rebuild initially failed because three existing AndroidX test AARs were not resolving from Gradle offline repository metadata. Local-only cache recovery used the six existing checksum-verified AAR/POM files and a module-restricted temporary repository with metadata listing the previously resolved versions (runner/rules 1.2.0, espresso-core 3.2.0). Build succeeded; no tracked repository or dependency changes. This does not resolve missing Flutter profile artifacts or establish independent artifact provenance.

### Extended warm lifecycle and combined filters (2026-12-03)

On the same disposable API37 x86-64 Pixel_8, Mihomo passed 31/31 own-UID dual-stack payload, protection, denial sentinel and teardown cycles; 30 measured warm observations. Engine readiness median/p95 1389.874/2534.924 ms, verified traffic 6804.405/12198.401 ms, teardown 195.432/468.807 ms. Post-teardown FD 104-105 and threads 19-22. Earlier intermittent TCP failure did not recur; root cause remains unresolved. Traffic readiness includes the denial sentinel and is not directly comparable with OpenVPN.

OpenVPN certificate IPv4 TCP fixture passed 100/100 uninterrupted same-process connection/traffic/teardown cycles, with 99 measured warm observations. Engine readiness median/p95 524.367/1561.847 ms, verified traffic 711.555/1986.218 ms, teardown 56.625/326.017 ms. Post-teardown FD 104-105; first/last ten warm observations median FD 105/104. Thread count 19-23, first/last ten medians 19/23: lifecycle endurance passed, thread growth remains an investigation item, not proof of leak freedom. No engine speedup claim across different runs.

Library search/protocol/source predicates now run in one pass, with sort mode selected once outside the comparator. Exact order parity across 192 filter/sort combinations including disabled/shared/legacy ownership, null and tied ranking keys. Synthetic host workload (2000 profiles, 36 cases, seven alternating repetitions; prewarmed corpus) median 20.342 ms previous multipass reference versus 16.913 ms current, 16.86% lower duration. Reference directly invokes old filtering implementation; current includes cache-key checks, not exact prior binary or UI frame evidence. Full Flutter 741/741, focused 10/10, changed-file analyzer clean.

Remaining: Mihomo cold p95 and full 100-cycle endurance, intermittent TCP root cause, OpenVPN thread-count trend, native throughput comparisons/tuning, device frame measurements (profile dependencies), real-device battery/thermal/CPU/RAM. Phase 11 remains open.

### Cold-start failure localization and OpenVPN bulk throughput (2026-12-03)

Emulator-5620: OpenVPN audited 100-cycle repeat failed at TCP connect on cycle 4; previous 100-cycle pass remains valid, repeatability and thread growth remain open. Mihomo cold 30-cycle attempt completed 17 individually verified cycles, then failed at own-UID IPv4 TCP read on cycle 18. VPN active and unchanged, running=true, held=false; successful protect count 0 before/after. Cumulative fixture payload success counts were 17 for each protocol; no additional successful echo on failed cycle. This narrows the failure but does not establish whether the broker was contacted or why no protect call succeeded. No p95 or cold acceptance; no timeout/security relaxation.

Private OpenVPN thread audit records fixed aggregate own-process comm categories (VPN worker, service executor, Binder, runtime, main, other) at baseline, first cycle, final cycle, and 5/30s after teardown. Successful report requires all five ordered observations; failed reports retain only validated partial snapshots. Warm resource trends now include non-overlapping first/last ten measured cycle medians. These coarse counts are not stack traces or proof of leak freedom.

OpenVPN fixed 8 MiB/direction, 128 KiB echo window benchmark implemented and runtime verified on emulator-5622 with own-UID certificate IPv4 TCP fixture, three direct and three tunneled repetitions. Median direct/tunnel payload goodput 13.495/6.027 Mbps (44.7% ratio); echo 4972.927/11134.315 ms. Upstream exact payload markers and instrumentation success validated, ordinary TCP/UDP/DNS checks and teardown preserved. Direct uses host-loopback-published fixed fixture port; tunnel uses its private TUN listener. Fixed order, different baseline path than Mihomo, not maximum link speed or head-to-head comparison. No active OpenVPN CPU/PSS or battery claim.

Host validation: 68/68 focused Python (including exact 8 MiB fixture exchange, corrupted payload rejection, strict inventory and mocked cleanup failure), 49/49 PowerShell, Ruff clean, private diagnostic APK build passed using previously verified local-only cached AndroidX artifacts. No tracked dependency or repository changes.

The subsequent 31-cycle OpenVPN thread-audit run on emulator-5622 passed all lifecycle checks. Total own-process threads baseline/first/final/5s/30s = 16/19/20/20/20; fixed runtime count 7, main 1, all additional threads classified other (8->12). No threads matched named VPN-worker or service-executor prefixes at these observations. Binder naming coverage is incomplete (zero recognized); unknown category prevents root-cause attribution or leak-free claim. First/last ten warm median FD 101/101, threads 18/20. The prior 100-cycle audited failure remains recorded. Both second-guest runs passed, wrapper exit 0 and owned cleanup confirmed. Remaining performance gates include Mihomo cold/100-cycle, intermittent TCP failures in both engines, residual thread attribution, OpenVPN CPU/PSS and all-engine matched comparisons/tuning, actual UI frames and physical battery/thermal.

### Socket protection diagnostics and OpenVPN resource profiling (2026-12-03)

Mihomo broker now records fixed aggregate connection/rejection/malformed/denial/I/O/security/accept-loop failure/success counters and worker liveness. Existing same-UID check, exactly one received descriptor, Android protect decision, ACK and failure-closed semantics retained. Private broker negative contract passed on Android with exact expected counters. Native APK library inventory and every native library hash unchanged versus prior pinned engine. Cold lifecycle attempt on emulator-5624 passed two individual cycles and failed overall cycle three at IPv4 TCP read: broker connections=0, success=0, all rejection/error counters zero, running=true, alive=true; VPN active/unchanged and not held. No successful protection request or upstream echo for that cycle. This localizes failure before broker receipt, not necessarily before native hook invocation; native dialing/TUN delivery or Unix transport remains unproven. No cold p95 or root-cause fix accepted.

OpenVPN resource-enabled 8 MiB/direction workload with three direct/tunnel samples and a verified 25s connected-idle interval passed. Median direct/tunnel goodput 15.596/10.564 Mbps (67.7% ratio), median echo 4302.842/6352.464 ms. Concurrent all-visible-private-UID samples require stable process inventory and conservative device-boottime bounds. Six connected-idle CPU windows median 0.5% of one core; six fully enclosed idle PSS samples median 58320.5 KiB (56.95 MiB). Only one active CPU window qualified (13.0%); active median withheld pending denser sampling. No causal speedup claim across different guest runs, no physical/battery measurement.

Host validation: focused Python 70/70, PowerShell 49/49, Android JVM 141/141 (no failures/errors/skips), both private Android builds passed, Ruff and diff checks clean. Existing local-only verified AndroidX test cache used; no tracked dependency/repository changes. First emulator preflight refused insufficient host memory; second refused a mistyped instrumentation hash, corrected against actual build output before any install. Final run used pinned artifacts and cleaned owned emulator/fixtures.

### OpenVPN dense active CPU and isolated native hook tracing (2026-12-03)

OpenVPN active-only resource sampling now omits memory/battery queries and inter-sample delay; stable exact-UID inventories and conservative clock containment remain required. Emulator-5626 accepted all six 8 MiB/direction payloads and teardown, with 8 qualifying active CPU windows, median 6.95% of one core; 8 idle windows median 0.0%. PSS intentionally not sampled (prior resource-enabled run measured connected PSS median 58320.5 KiB). Direct/tunnel median goodput 11.916/5.851 Mbps, no causal speedup claim across guest runs. Controlled OpenVPN active CPU gate complete; physical-device battery/thermal remains open.

Mihomo private diagnostic overlay adds bounded fixed-byte native hook-stage trace, at most 256 events including initialization, in unique app-private session sidecar; no addresses, payloads, descriptors or raw error text. Trace records hook entry, raw control callback, Unix dial/connect, transport/send/ack and control failure categories. Existing protection decisions and failure-closed semantics retained. Default overlay regenerated byte-identically from pinned source. Separate emulator-only debug flag/staging, bounded parser and owned sidecar cleanup, instrumentation requires observed acknowledgement on successful trace workload. Native diagnostic build and APKs compiled, ELF and staged binary hashes checked. Release/ARM/non-direct trace builds refused, ordinary release dry run passed. Runtime of new trace APK not exercised: free host memory below 12 GiB admission threshold after build. Root cause, Mihomo cold p95 and 100-cycle endurance remain unresolved.

Validation: focused Python 78/78 (including direct provenance), Android JVM 142/142 zero failures/errors/skips, PowerShell 49/49, Ruff clean. Existing private OpenVPN workload only, no production release or dependency versions changed.

### Mihomo readiness correction candidate (2026-12-03)

Pinned diagnostic baseline emulator-5628 failed on first process-cold IPv4 TCP read with EOFException; trace had only initialization (1 event, no hook entry), broker alive with zero connections, no upstream traffic. Source inspection shows listener ReCreateTun publishes the inherited-TUN marker before executor.ApplyConfig reaches tunnel.OnRunning; isHandle closes ordinary TCP connections while suspended/inner-loading. This is a concrete premature-readiness defect consistent with the observed failure. Isolated --ready-after-config candidate moves publication after initial hub.Parse returns, checks tunnel.Running and locked live inherited TUN listener/config, retains exclusive private marker and fail-closed socket protection. Default overlay remains unchanged; candidate requires hook-trace emulator debug flag.

Matched APK content comparison: identical instrumentation APK and 242 unchanged ZIP entry SHA-256 values; only lib/x86_64/libmihomo.so changed. Corrected emulator-5630 first cycle passed all eight IPv4/IPv6 payload fixture markers, but failed a generic stop assertion. No completed lifecycle cycle, p95 or reliability acceptance; comparison is across different disposable guests, not definitive causal proof. New diagnostic test distinguishes callback timeout/failure, running/held/cleanup state, private-file cleanup and resource inventory without changing criteria. Test APK compiled; repeat blocked by free memory below 12 GiB. Focused Python 83/83, PowerShell 49/49, Ruff clean, corrected native/Android builds passed, ordinary release dry run passed, isolation refusal passed. Both emulators/fixtures cleaned. No promotion or release.

### Corrected Mihomo repeated cold lifecycle (2026-12-03)

The isolated post-config readiness candidate completed 23 consecutive process-cold lifecycle cycles on emulator-5632 with the detailed teardown instrumentation. Each completed cycle passed own-UID dual-stack payload, native hook acknowledgement, socket protection, denied-traffic sentinel and teardown assertions. Cycle 24 returned an invalid instrumentation result without a recognized failure marker; upstream fixture inventory remained exactly 23 successes per protocol. Neither previous payload nor teardown failure recurred in completed cycles. No cause established for the unclassified interruption, no 30-cycle p95 or full acceptance. Both earlier failure reports remain valid.

Lifecycle failure reporting now retains validated completed-batch samples and output hashes in a separate failed report, classifies instrumentation status/code and transport/deadline failures, and captures bounded package exit-reason history before force-stop cleanup. Historical exit reasons do not prove causation. Raw instrumentation output, process identifiers, profile text and exception messages are not retained. Failed reports still cannot satisfy acceptance or publish p95. Focused Python 86/86 including synthetic failure after a successful cold prefix, Ruff and diff checks passed.

### Shared local SOCKS startup deadline (2026-12-03)

Production LocalSocksReadiness used the same socket timeout independently for each greeting/authentication read, allowing a slow loopback responder to renew the intended attempt budget. Now the connect timeout and each response read derive remaining time from one monotonic per-attempt deadline bounded by the overall startup deadline; a late success is rejected, retries retain the existing interval/eligibility and authentication remains mandatory where configured. No claim of hard real-time bounds for OS scheduling, DNS resolution or blocking writes; actual callers use fixed loopback. Two real loopback JVM regressions delay greeting bytes or greeting plus RFC1929 reply by 250+250 ms with a 400 ms budget; both reject. Full Android JVM 144/144, no failed/error/skipped tests. Initial offline Gradle attempt failed existing AndroidX cache resolution; retry using previously verified local-only test cache succeeded, no tracked dependency/repository changes. Host memory below 12 GiB admission before any emulator launch and after JVM build, so no corrected Mihomo runtime rerun or native speedup claimed.

### Unchanged-feed ownership hot path (2026-12-03)

Single and batch duplicate imports now share source-ownership handling: existing owner lists are validated, unchanged ownership avoids record copies and set allocation, and repeated already-staged identities avoid redundant attribution work. New ownership preserves prior owner ordering and newest primary source; single-save dedup index is copied before mutation rather than changing the stored map in place. Synthetic encrypted Hive workload, 2000 existing shared profiles, 30 unchanged-feed imports, seven alternating repetitions: prior duplicate-only branch 126679/178668/189439 us min/median/max versus current 80834/108770/129673 us, 39.12% lower median duration (1.64x). Previous reference directly accesses Hive rather than the old service binary/mutation queue; current executes the production service. Zero write events, identical ownership and profile counts, no network/device throughput claim. Focused 22/22, full Flutter 742/742, changed-file analyzer clean.

Corrected Mihomo runtime rerun remained blocked by host free memory below the existing 12 GiB admission threshold; no guest launched. Prior 23/30 cold lifecycle result unchanged. No native artifacts, security policy or dependencies changed.

### Sort-specific cache invalidation and lifecycle resource evidence (2026-12-03)

Library filtered-list cache now depends on visibility plus the active ordering's actual input epoch. Name order ignores result/date updates; recently-added ignores result updates; speed ignores saved-date updates. Reactive reads remain, relevant changes still invalidate, and pre-initialization reads never reuse an untracked cache. Regression verifies ordered results, pagination, fresh benchmark/stats, source policy and pre-init changes. Synthetic host alphabetical workload: 2000 seeded/1466 visible profiles, 100 result updates, seven alternating repeats; prior uncached sort reference 29011/33413/44538 us versus current 106/194/505 us min/median/max (172.23x median). Reference directly copies and sorts visible rows, rather than executing old binary/cache-key overhead; current uses actual cached getter. No UI frame or device speedup claim. Full Flutter 744/744, focused 20/20, changed-file analyzer clean.

Lifecycle runner optional --guest-memory-evidence records four validated aggregate guest memory/swap fields before each instrumentation batch and on failure, outside timing windows; unavailable readings null. This supports diagnosis of interrupted cold series, not proof of cause. Both lifecycle and OpenVPN bulk runners label fixture ownership and reconcile ambiguous failed Docker launches by exact name/label and full container ID; bounded post-removal inventory check, no unrelated cleanup. Existing normal cleanup/acceptance unchanged. Synthetic regression includes launch deadline, missing/ambiguous inventory, memory field validation and partial cold failure. Focused Python 90/90, PowerShell 49/49, Ruff/diff clean. Runtime of these new runner paths not exercised; host memory below 12 GiB admission, corrected Mihomo remains 23/30.

### Isolated Flutter profile runtime harness (2026-12-03)

Added test_driver/library_performance_driver.dart and tool/ui_frame_performance.py for prebuilt hash-pinned x86-64 profile UI lab APKs. Driver runs the actual 2000-profile synthetic library search/scroll workload, requires successful integrationDriver response, writes to an exclusive temporary response path, and never accepts a skipped workload. Host runner checks exact lab package/version suffix and native ABI/AOT inventory, disposable emulator identity, absence of existing lab package, exact installed APK and UID, successful bounded driver exit, strict report schema and final APK/driver identity. Publishes acceptance only after verified lab-package cleanup; refuses to uninstall a substituted APK. Uses installed SDK snapshot without build or pub resolution; local SDK drive help confirms flags. Fixed schema now rejects extra arbitrary data. UI packaging rejects new native hook/readiness diagnostic flags. Mocked success and failure branches, actual wrong native APK rejection, host frame-summary/workload tests and Gradle dry runs passed.

Profile APK packaging remains blocked: exact Flutter embedding profile artifact and several AndroidX artifacts are absent from local Maven cache; Flutter SDK profile flutter.jar is not substituted for missing Maven artifacts. Previous official artifact endpoint returned 403 and existing mirror timed out; no new dependency substitution or version change. Host free memory 8435044 KiB below existing 12 GiB guest admission, so no profile emulator or corrected Mihomo rerun launched. No measured frame timings or UI acceptance claim. Focused Python 95/95, Dart host UI 3/3, driver analyzer and Ruff clean; full Flutter 744/744 and JVM 144/144 are previous results.
When exact dependencies and adequate guest resources are available, build the private profile APK using the existing isolated profile target, with BLACKOUT_PERFORMANCE_LAB=true Dart define, then invoke python -m tool.ui_frame_performance --sdk <Android SDK> --flutter-root <Flutter SDK> --aapt <aapt executable> --apk <pinned profile APK> --expected-apk-sha256 <SHA-256> --serial <owned emulator> --disposable-emulator --output <new report path>. A validated report is limited to the synthetic emulator workload and 60 Hz reference budget.

### Measurement cache independence (2026-12-03)

Single fastest eligible profile selection now reuses a measurement/visibility revision cache, including empty selections, retaining first-visible tie behavior and returning a fresh list. Saved-date updates invalidate recent ordering but not benchmark ranking, statistics or fastest selection. Existing source-policy and result invalidation, pre-init uncached behavior and reactive reads retained. Host synthetic 2000 seeded/1466 visible profiles, 100 date updates with fastest selection plus ranking, seven alternating repetitions: prior direct single-pass/sort reference min/median/max 65984/79629/89276 us versus actual cached getters 76/164/227 us (485.5x median for this specific workload). Reference executes previous algorithms, not old binary or UI; no device speed or frame claim. Focused 25/25, full Flutter 745/745, changed-file analyzer clean. First focused attempt failed due to an immutable test fixture source list, corrected before final passing run. Native emulator not launched: free memory 8418164 KiB below existing 12 GiB admission. Corrected Mihomo runtime gate unchanged.

### Physical battery and thermal observation harness (2026-12-03)

Added opt-in read-only tool/physical_battery_trial.py for explicitly authorized ARM Android hardware, pinned installed APK and exact UID, 31 observations at 60-second cadence over approximately 30 minutes. Checks physical device indicators, unplugged discharging battery, unique gauge fields, rejects known battery/thermal overrides, validates device-boottime sampling intervals, rechecks installed identity before publishing. Reports battery level and temperature, whole-device charge-counter delta only with complete nonincreasing readings, thermal status only with complete coverage; missing thermal data is unknown. Conservative lab abort at battery temperature >=45 C, thermal status >=3 or level <=15%; no device state changes or automatic disconnect. Incomplete runs publish separate evidence without summary. No app-specific energy, workload verification or comparative performance claim.

Use python -m tool.physical_battery_trial --help before a later authorized hardware run. Use wireless ADB on the selected unplugged test phone; manually establish the intended workload on synthetic/authorized endpoints, verify tunnel traffic and leak behavior separately, keep display/radio/network/ambient conditions matched and repeat disconnected-idle, connected-idle and connected-load observations. Do not bypass thermal safeguards or alter battery statistics. Compare whole-device observations only with separately documented matching conditions and workload evidence. Current validation is entirely synthetic host tests, not actual phone battery measurements. Host RAM 9156220 KiB below existing 12 GiB emulator admission, no device contacted.

### Historical engine workload revalidation (2026-12-03)

Replayed five retained synthetic 8 MiB/direction, 128 KiB-window workload observations using tool/engine_repeatability.py. Both Mihomo inputs were checked against recorded raw log/resource SHA-256 hashes; three OpenVPN reports checked against recorded report hashes and revalidated from retained instrumentation/fixture markers plus resource windows. Identical engine APK identity within each engine's historical runs, but resource profiles and guest executions differ.

| Engine | Sampling profile | Direct median Mbps | Tunnel median Mbps | Tunnel/direct |
| --- | --- | ---: | ---: | ---: |
| Mihomo | resources | 17.342 | 12.651 | 72.95% |
| Mihomo | active CPU only | 18.654 | 10.290 | 55.16% |
| OpenVPN | none | 13.495 | 6.027 | 44.66% |
| OpenVPN | resources | 15.596 | 10.564 | 67.74% |
| OpenVPN | active CPU only | 11.916 | 5.851 | 49.10% |

Each row is a separate historical run, not matched head-to-head evidence. No pooled mean, cross-engine ranking or repeatability acceptance: every exact engine/artifact/sampling-profile stratum has one run. Mihomo's direct baseline includes SOCKS negotiation and OpenVPN's direct baseline uses raw TCP; resource windows and guest scheduling differ. Next comparative gate requires repeated same-profile runs with fixed workload, artifact identity and controlled guest settings, alternating engine order and verified cleanup. Historical Mihomo reports do not identify the test APK separately. No new runtime measurements or engine speedup claim.

### OpenVPN event-driven readiness (2026-12-03)

OpenVpnSession now signals a bounded single-element readiness queue when native link state changes or the worker exits, rather than waiting for the next 50 ms poll after a successful callback. The existing bounded polling interval remains a fallback for external ticket cancellation; one monotonic startup deadline is enforced, nonpositive budgets fail closed, and native worker join/ownership and recovery rules remain unchanged. No additional worker or periodic poller. Synthetic host JVM callback-to-readiness observation (15 alternating pairs after warmup, waiter in timed wait before callback): legacy equivalent polling 52943200/56962700/61554500 ns vs event-driven 27500/51900/253400 ns min/median/max. Median reduction 99.91% for notification overhead only; Windows scheduling and synthetic callbacks preclude total VPN startup or device speedup claims. All 148 JVM tests passed including four new tests for callback wakeups, repeated events, worker exit/cancellation and deadline enforcement/timing observation. Emulator runtime remains blocked by host RAM 8178608 KiB below existing 12 GiB admission; no phone or native build tested.

### Superseded startup request disposal (2026-12-03)

VpnSessionExecutor now separates request-local disposal from generation-gated UI completion. Every admitted start invokes its finished hook on the serialized worker, including a queued start skipped after supersession, a failed start and a completed start whose UI delivery is stale. BlackoutVpnService uses that hook to discard its exact unused OpenVPN handoff token; refused starts retain caller ownership and dispose locally. A taken payload remains owned by the native session; no TUN release or native interruption added. This closes a staged-profile retention path without waiting for plugin watchdog/UI dispatch once the queued operation is reached. Does not bound retention while a preceding native operation is still blocked. Three new JVM regressions cover credential byte clearing, stale UI suppression, failure and refusal. Full JVM 151/151, zero failures/errors/skips. Host free RAM 9974064 KiB below existing 12 GiB emulator admission; no native runtime rerun or device timing claim.

### OpenVPN residual-thread identity audit (2026-12-03)

Private lifecycle instrumentation adds opt-in --thread-identity-audit with --thread-audit for OpenVPN warm runs. Tracks in-memory task ID plus /proc task start-time identity, verifies identity around comm reads, reports only aggregate baseline-retained, new-since-baseline, previous-retained and new-other counts at existing five observation points. Recognizes additional exact app-worker truncation variants and lowercase Binder prefixes. Old six-class reports remain readable; mixed or missing requested identity schemas fail validation. These are point-in-time observations, not proof of continuous survival, ownership or leak freedom; kernel tick resolution can allow identity collisions. Host Java contract covers reused ID, parenthesized comm, malformed input and aggregate counts. Python 109/109, JVM 151/151, Ruff and diff checks passed; private OpenVPN engine/instrumentation APKs built. All five native library entries byte-identical to retained OpenVPN resource-probe APK. New application APK differs in other contents; size difference is not attributed to this instrumentation. Host free RAM 8112300 KiB below existing 12 GiB admission; no runtime test or residual-thread attribution established.

### Subprocess monitor ownership and bounded teardown (2026-12-03)

EngineRunner now retains its monitor thread until exit is confirmed. Cancellation interrupts the existing monitor and joins it with a 500 ms monotonic budget, preserving caller interrupt state. A timeout retains the monitor handle, attempts existing child cleanup, and reports cleanup pending instead of releasing session resources or allowing a replacement monitor. Existing native child termination and retained TUN policy unchanged. Host regression verifies 100 consecutive monitor replacements, a stuck monitor that ignores interruption until explicitly released, and restoration of caller interrupt. Full Android JVM 154/154, no failures/errors/skips. Host memory 12126912 KiB after final test, below 12 GiB admission; no native emulator rerun or actual tunnel endurance claim.

### Readiness-corrected Mihomo warm lifecycle acceptance (2026-12-03)

Recovered emulator-5634 cold attempt: 8/30 completed, ninth instrumentation reported process-crashed/code 0 before additional upstream payload markers. Exit history contains LOW_MEMORY followed by two USER REQUESTED records; guest MemAvailable before batches 3589992-4329244 KiB and after failure 4448676 KiB, so neither history nor snapshots establish the cause. Cleanup confirmed. New 6 GiB read-only/no-snapshot guest emulator-5636 ran the same pinned readiness-corrected engine and stop-stage test APK, 31 uninterrupted warm cycles, all eight fixture protocol counts exact, runner exit 0 and owned emulator exit confirmed. Excluding first cycle, 30 measured service readiness median/p95/max 1292.091/4676.585/5704.400 ms, verified dual-stack traffic 7008.447/12452.614/14089.684 ms, stop 203.986/858.875/1955.695 ms. Own-process FD first/last ten measured medians 104/104, maximum 106; thread medians 19/20, maximum 21. This accepts the warm p95 gate for the historical readiness-corrected diagnostic APK only; no leak-free or latest-production runtime claim. Cold 30 and warm 100 remain open. No new code or dependency change.

### Current-source Mihomo diagnostic build (2026-12-03)

Rebuilt the isolated x86-64 post-config readiness/hook-trace candidate from fda410c (production code at 60c9074) using the existing offline reviewed native inputs and local-only AndroidX test cache. Both staged Mihomo and tun2socks hashes matched their recorded provenance; all six decompressed native .so paths/hashes in the new APK match the historical readiness-corrected warm-accepted APK exactly. Local diagnostic artifacts: .cache/perf-current-mihomo-60c9074-x64/engine.apk (101936944 bytes, SHA256 27981012bc027366929665c5804b1e895103be69083bf74448cfac3d9ca43103) and engine-test.apk (37180 bytes, SHA256 e1c6696a99e29e66b8deb18d2c6342613cb972c2975618cc7ebbc9cee9e3d96f); LOCAL_BUILD_EVIDENCE.json retains artifact and native hashes. Build successful, Android JVM 154/154 with zero failures/errors/skips. Package size difference is not a measured optimization; build is private debug diagnostic, not release or signed source attestation. Available host RAM fell from 11551768 KiB to 9072240 KiB, below the 12 GiB guest gate. Unrelated QuizCraft Docker job untouched. No emulator launched or current-source runtime result; 30 cold and 100 warm endurance gates remain open. No new dependencies or production code changes.

### Cold-start exit history delta evidence (2026-12-03)

Added opt-in --exit-delta-evidence to lifecycle runner. Takes a bounded package-specific exit history snapshot after cold force-stop and before each instrumentation batch, and compares a failure snapshot before runner cleanup. Uses timestamp/PID/process identity only in memory and requires a shared unchanged record across snapshots. Exports numeric reason and main/secondary process scope for up to eight newly observed records, total counts and baseline records missing. Missing, unsupported, duplicated or incompatible records return unknown, not zero. Historical reason-only diagnostics retained. New observations are not proof of when or why a process exited; Android history may lag or evict entries. Synthetic crash regression distinguishes a newly observed reason 3 from prior force-stop reason 10. Focused Python 111/111, Ruff and diff checks passed. Initial edit aborted on exact-anchor assertion before file writes; corrected and retested. Host free RAM 11053776 KiB below existing 12 GiB gate; other QuizCraft jobs left untouched. No new runtime or production code change.
