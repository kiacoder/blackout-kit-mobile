'''Opt-in, hash-bound lifecycle measurement for disposable Android emulators.'''
import argparse
import base64
import hashlib
import json
import math
import os
import re
import statistics
import subprocess
import tempfile
import time
import uuid
from pathlib import Path

from tool.device_metrics import read, verify_installed_apk, verify_package_uid, parse_uid_processes
from tool.mihomo_performance_report import PROTOCOLS

PACKAGES = {"mihomo": "com.blackoutkit.vpn.mihomotest", "openvpn": "com.blackoutkit.vpn.openvpntest"}
RUNNERS = {"mihomo": "MihomoEmulatorAcceptance", "openvpn": "OpenVpnCandidateAcceptance"}
SAMPLE = re.compile(
    r"BLACKOUT_LIFECYCLE_SAMPLE engine=(mihomo|openvpn) cycle=([1-9][0-9]{0,2})"
    r" ready_ns=([1-9][0-9]{0,14}) traffic_ns=([1-9][0-9]{0,14})"
    r" stop_ns=([1-9][0-9]{0,14}) fd_before=([1-9][0-9]{0,5}) fd_after=([1-9][0-9]{0,5})"
    r" threads_before=([1-9][0-9]{0,5}) threads_after=([1-9][0-9]{0,5})"
)


def parse_block(raw, engine, cycles):
    lines = [line.strip() for line in raw.splitlines()]
    if ([line for line in lines if line.startswith("INSTRUMENTATION_CODE:")] != ["INSTRUMENTATION_CODE: -1"]
            or lines.count("BLACKOUT_LIFECYCLE_PASS") != 1
            or any("shortMsg=" in line or "INSTRUMENTATION_FAILED" in line or "INSTRUMENTATION_ABORTED" in line
                   or line.startswith(("OPENVPN_CANDIDATE_FAIL", "MIHOMO_ANDROID_SERVICE_FAIL")) for line in lines)):
        raise ValueError("Lifecycle instrumentation did not pass")
    marker = lines.index("BLACKOUT_LIFECYCLE_PASS")
    if marker >= lines.index("INSTRUMENTATION_CODE: -1"):
        raise ValueError("Lifecycle success marker out of order")
    rows = []
    for index, line in enumerate(lines):
        if not line.startswith("BLACKOUT_LIFECYCLE_SAMPLE"):
            continue
        match = SAMPLE.fullmatch(line)
        if not match or match[1] != engine or int(match[2]) != len(rows) + 1 or index >= marker:
            raise ValueError("Lifecycle sample inventory invalid")
        ready, traffic, stop, fd_before, fd_after, thread_before, thread_after = map(int, match.groups()[2:])
        if not 0 < ready < traffic <= 120000000000 or not 0 < stop <= 20000000000:
            raise ValueError("Lifecycle timing outside bounded scope")
        rows.append(dict(ready_ns=ready, traffic_ns=traffic, stop_ns=stop,
                         fd_before=fd_before, fd_after=fd_after,
                         threads_before=thread_before, threads_after=thread_after))
    if len(rows) != cycles:
        raise ValueError("Incomplete lifecycle sample inventory")
    return rows


# Failure evidence deliberately excludes raw logs, addresses and profile text.
FAILURE = re.compile(
    r"(?:OPENVPN_CANDIDATE_FAIL|MIHOMO_ANDROID_SERVICE_FAIL) phase=[a-z0-9-]{1,48}"
    r" type=[A-Za-z0-9]{1,48}(?: stage=[a-z0-9-]{1,48}"
    r" category=[A-Za-z0-9]{1,48} errno=(?:-1|[0-9]{1,3}))?"
    r"(?: cycle=([1-9][0-9]{0,2}))?"
)
FIXTURE_COUNTERS = tuple(f"{name}_FIXTURE_PASS" for name in PROTOCOLS) + (
    "FIXTURE_TCP_EOF", "FIXTURE_TCP_TIMEOUT", "FIXTURE_TCP_IO_ERROR",
    "FIXTURE_TARGET_REFUSED", "FIXTURE_INVALID_HEADER",
    "FIXTURE_ADDRESS_TYPE_REFUSED", "FIXTURE_AUTH_REFUSED",
    "FIXTURE_UDP_ASSOC_IDLE", "DIRECT_SENTINEL_PASS",
    "FIXTURE_TCP_ACCEPTED", "FIXTURE_PREFIX_REFUSED", "FIXTURE_AUTH_ACCEPTED",
    "FIXTURE_ECHO_TARGET_ACCEPTED", "FIXTURE_ECHO_PAYLOAD_RECEIVED",
    "FIXTURE_ECHO_PAYLOAD_MISMATCH",
)
OWN_UID_EVIDENCE = re.compile(
    r"MIHOMO_OWN_UID_FAILURE_EVIDENCE protected_before=([0-9]{1,10}) protected_after=([0-9]{1,10})"
    r" running=(true|false) held=(true|false) vpn_active=(true|false) network_changed=(true|false)"
)


BROKER_FIELDS = ("connections", "peer_rejected", "malformed", "denied", "io_failed",
                 "security_failed", "accept_failed", "success")
BROKER_EVIDENCE = re.compile(
    r"MIHOMO_BROKER_FAILURE_EVIDENCE" + "".join(r" " + key + r"=([0-9]{1,10})" for key in BROKER_FIELDS)
    + r" running=(true|false) alive=(true|false)"
)


HOOK_FIELDS = ("entered", "control", "dial_failed", "unix_connected", "transport_failed",
               "write_failed", "sent", "ack_failed", "acknowledged", "control_failed")
HOOK_EVIDENCE = re.compile(
    r"MIHOMO_HOOK_TRACE_EVIDENCE events=([1-9][0-9]{0,2}) capped=(true|false)"
    + "".join(r" " + key + r"=([0-9]{1,3})" for key in HOOK_FIELDS)
)


def instrumentation_failure_summary(raw):
    """Fixed categories only; never retain arbitrary instrumentation output."""
    lines = [line.strip() for line in raw.splitlines()]
    codes = [line for line in lines if line.startswith("INSTRUMENTATION_CODE:")]
    code = "missing" if not codes else "multiple" if len(codes) != 1 else "invalid"
    if len(codes) == 1:
        match = re.fullmatch(r"INSTRUMENTATION_CODE:\s*(-?[0-9]{1,6})", codes[0])
        if match:
            code = int(match[1])
    if "INSTRUMENTATION_RESULT: shortMsg=Process crashed." in lines:
        kind = "process-crashed"
    elif any(line.startswith(("INSTRUMENTATION_FAILED", "INSTRUMENTATION_ABORTED")) for line in lines):
        kind = "instrumentation-aborted"
    elif any(line.startswith("INSTRUMENTATION_RESULT: shortMsg=") for line in lines):
        kind = "instrumentation-error"
    else:
        kind = "unclassified"
    return {"code": code, "kind": kind, "pass_markers": min(101, lines.count("BLACKOUT_LIFECYCLE_PASS"))}


def exit_reason_history(raw):
    """Historical exit reasons only; not necessarily associated with this run."""
    reasons = []
    for line in raw.splitlines():
        match = re.search(r"\breason=([0-9]{1,3})\s*\(([A-Z_ -]{1,48})\)", line)
        if match:
            reasons.append({"reason": int(match[1]), "label": match[2]})
            if len(reasons) == 3:
                break
    return reasons


def collect_exit_history(adb, serial, package):
    try:
        return exit_reason_history(command(adb, "-s", serial, "shell", "dumpsys", "activity", "exit-info", package))
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError):
        return None


def exit_record_inventory(raw, package):
    """Recognize bounded timestamp/PID records; keep identities in memory only."""
    if len(raw) > 262144:
        return None
    records = {}
    for line in raw.splitlines():
        if not re.search(r"\breason=", line):
            continue
        stamp = re.findall(
            r"\btimestamp=([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3})(?:\s|$)", line)
        pid = re.findall(r"\bpid=([1-9][0-9]{0,9})(?:\s|$)", line)
        process = re.findall(r"\bprocess=([A-Za-z0-9_.:]+)(?:\s|$)", line)
        reason = re.findall(r"\breason=([0-9]{1,3})\s*\(([A-Z_ -]{1,48})\)", line)
        if any(len(values) != 1 for values in (stamp, pid, process, reason)):
            return None
        name = process[0]
        if name != package and not name.startswith(package + ":"):
            return None
        identity = (stamp[0], pid[0], name)
        if identity in records or len(records) >= 64:
            return None
        records[identity] = {"reason": int(reason[0][0]),
                             "process_scope": "main" if name == package else "secondary"}
    return records or None


def exit_record_delta(before, after):
    """Newly observed records are not proof that this batch caused an exit."""
    if before is None or after is None:
        return None
    overlap = before.keys() & after.keys()
    if not overlap or any(before[key] != after[key] for key in overlap):
        return None
    new = [record for key, record in after.items() if key not in before]
    return {"baseline_records": len(before), "observed_records": len(after),
            "shared_records": len(overlap), "new_records_count": len(new),
            "new_records": new[:8],
            "baseline_records_missing": len(before.keys() - after.keys()),
            "limitations": "Newly observed records, not proven exits caused by this batch."}


def collect_exit_inventory(adb, serial, package):
    try:
        raw = command(adb, "-s", serial, "shell", "dumpsys", "activity", "exit-info", package, timeout=5)
        return exit_record_inventory(raw, package)
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError):
        return None


def failure_diagnostics(raw, fixture, cycles):
    failures = [match for line in raw.splitlines() if (match := FAILURE.fullmatch(line.strip()))]
    detail = None
    if len(failures) == 1 and (failures[0][1] is None or int(failures[0][1]) <= cycles):
        detail = failures[0][0]
    lines = fixture.splitlines() if fixture is not None else None
    own_uid = None
    matches = [match for line in raw.splitlines() if (match := OWN_UID_EVIDENCE.fullmatch(line.strip()))]
    if (detail is not None and detail.startswith("MIHOMO_ANDROID_SERVICE_FAIL phase=own-uid-payloads ")
            and len(matches) == 1 and all(int(v) <= 2147483647 for v in matches[0].groups()[:2])):
        before, after, running, held, active, changed = matches[0].groups()
        own_uid = {
            "protected_before": int(before), "protected_after": int(after),
            "running": running == "true", "held": held == "true",
            "vpn_active": active == "true", "network_changed": changed == "true",
        }
    result = {"failure": detail, "instrumentation": instrumentation_failure_summary(raw),
              "instrumentation_output_sha256": hashlib.sha256(raw.encode("utf-8")).hexdigest(),
              "own_uid": own_uid, "fixture_counts": (
        {marker: lines.count(marker) for marker in FIXTURE_COUNTERS} if lines is not None else None
    )}
    if own_uid is not None:
        broker = [m for line in raw.splitlines() if (m := BROKER_EVIDENCE.fullmatch(line.strip()))]
        if len(broker) == 1:
            values = list(map(int, broker[0].groups()[:len(BROKER_FIELDS)]))
            if all(0 <= v <= 2147483647 for v in values):
                counters = dict(zip(BROKER_FIELDS, values))
                # Counts are independent atomic snapshots, not a transactional ledger.
                result["broker"] = {**counters, "running": broker[0].groups()[-2] == "true",
                                    "alive": broker[0].groups()[-1] == "true"}
    if own_uid is not None:
        trace = [m for line in raw.splitlines() if (m := HOOK_EVIDENCE.fullmatch(line.strip()))]
        if len(trace) == 1:
            events = int(trace[0][1])
            capped = trace[0][2] == "true"
            values = list(map(int, trace[0].groups()[2:]))
            if 1 <= events <= 256 and capped == (events == 256) and sum(values) == events - 1:
                result["hook_trace"] = {"events": events, "capped": capped, **dict(zip(HOOK_FIELDS, values))}
    if detail is not None and detail.startswith("OPENVPN_CANDIDATE_FAIL "):
        try:
            partial, _ = thread_audit_rows(raw)
        except ValueError:
            partial = {}
        if partial:
            result["thread_audit_partial"] = partial
    return result



THREAD_STAGES = ("baseline", "first", "final", "settled_5s", "settled_30s")
THREAD_CLASSES = ("vpn_worker", "session_executor", "binder", "runtime", "main", "other")
THREAD_IDENTITY_FIELDS = ("baseline_retained", "new_since_baseline", "previous_retained", "new_other")
THREAD_ROW = re.compile(
    r"BLACKOUT_THREAD_AUDIT stage=([a-z0-9_]+) total=([1-9][0-9]{0,3})"
    + "".join(r" " + key + r"=(0|[1-9][0-9]{0,3})" for key in THREAD_CLASSES)
    + "(?:" + "".join(r" " + key + r"=(0|[1-9][0-9]{0,3})" for key in THREAD_IDENTITY_FIELDS) + ")?"
)


def thread_audit_rows(raw):
    """Parse only the fixed, ordered snapshot prefix; no raw names or IDs."""
    lines = [line.strip() for line in raw.splitlines()]
    result = {}
    locations = []
    identity_mode = None
    for index, line in enumerate(lines):
        if not line.startswith("BLACKOUT_THREAD_AUDIT"):
            continue
        match = THREAD_ROW.fullmatch(line)
        if not match or len(result) >= len(THREAD_STAGES) or match[1] != THREAD_STAGES[len(result)]:
            raise ValueError("Invalid thread audit inventory")
        total = int(match[2])
        counts = dict(zip(THREAD_CLASSES, map(int, match.groups()[2:2+len(THREAD_CLASSES)])))
        if total > 1024 or sum(counts.values()) != total:
            raise ValueError("Invalid thread audit counts")
        extra = match.groups()[2+len(THREAD_CLASSES):]
        has_identity = extra[0] is not None
        if identity_mode is not None and identity_mode != has_identity:
            raise ValueError("Mixed thread audit schemas")
        identity_mode = has_identity
        if has_identity:
            retained, new, previous, other = map(int, extra)
            base_total = result.get("baseline", {"total": total})["total"]
            prior_total = next(reversed(result.values()))["total"] if result else total
            if (retained + new != total or retained > base_total
                    or previous > min(total, prior_total) or other > min(new, counts["other"])
                    or (not result and (retained != total or previous != total or new != 0))):
                raise ValueError("Invalid thread identity counts")
            counts.update(zip(THREAD_IDENTITY_FIELDS, (retained, new, previous, other)))
        result[match[1]] = {"total": total, **counts}
        locations.append(index)
    return result, locations


def parse_thread_audit(raw, cycles, require_identity=False):
    """Require the complete ordered inventory within successful lifecycle output."""
    lines = [line.strip() for line in raw.splitlines()]
    result, locations = thread_audit_rows(raw)
    if tuple(result) != THREAD_STAGES:
        raise ValueError("Incomplete thread audit")
    if require_identity and "baseline_retained" not in result["baseline"]:
        raise ValueError("Thread identity evidence required")
    sample_positions = [i for i, line in enumerate(lines) if line.startswith("BLACKOUT_LIFECYCLE_SAMPLE")]
    if (len(sample_positions) != cycles or not locations[0] < sample_positions[0] < locations[1]
            < sample_positions[1] <= sample_positions[-1] < locations[2]
            < locations[3] < locations[4] < lines.index("BLACKOUT_LIFECYCLE_PASS")):
        raise ValueError("Thread audit markers out of order")
    return result


def summary(rows, mode):
    if mode not in ("cold", "warm") or not 1 <= len(rows) <= 100:
        raise ValueError("Invalid lifecycle run")
    measured = rows if mode == "cold" else rows[1:]
    result = {}
    for key in ("ready_ns", "traffic_ns", "stop_ns"):
        values = sorted(row[key] / 1e6 for row in measured)
        result[key.removesuffix("_ns") + "_ms"] = {
            "count": len(values),
            "median": statistics.median(values) if values else None,
            "p95_nearest_rank": values[math.ceil(0.95 * len(values)) - 1] if len(values) >= 30 else None,
            "max": max(values) if values else None,
        }
    # Count trend is evidence for investigation, not a proof of leak freedom.
    for field in ("fd", "threads"):
        result[field] = {
            "first_before": rows[0][field + "_before"],
            "last_after": rows[-1][field + "_after"],
            "max_after": max(row[field + "_after"] for row in rows),
            "max_cycle_delta": max(row[field + "_after"] - row[field + "_before"] for row in rows),
        }
        # A trend only has meaning within a continuous process. With at
        # least 20 measured cycles use non-overlapping ten-cycle windows.
        if mode == "warm" and len(measured) >= 20:
            first = statistics.median(row[field + "_after"] for row in measured[:10])
            last = statistics.median(row[field + "_after"] for row in measured[-10:])
            result[field]["warm_trend"] = {
                "window_cycles": 10, "first_median": first,
                "last_median": last, "delta": last - first,
            }
    return result


def command(*args, timeout=30):
    try:
        completed = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    except (subprocess.SubprocessError, OSError):
        raise RuntimeError("Lifecycle command unavailable or exceeded its deadline") from None
    if completed.returncode:
        # Never echo command arguments: fixture profile is passed as base64.
        raise RuntimeError("Lifecycle command failed")
    return completed.stdout


def fixture_owner_label(name):
    if not re.fullmatch(r"blackout-(?:lifecycle|bulk)-[0-9a-f]{32}", name):
        raise ValueError("Invalid owned fixture name")
    return "blackout.lab.owner=" + name


def remove_uncertain_fixture(run_command, name):
    """Reconcile a timed-out/failed Docker start without touching other jobs."""
    label = fixture_owner_label(name)

    def lookup():
        raw = run_command("docker", "ps", "-a", "--no-trunc",
                          "--filter", "name=^/" + name + "$", "--filter", "label=" + label,
                          "--format", "{{.ID}}", timeout=10)
        ids = raw.splitlines()
        if len(ids) > 1 or any(not re.fullmatch(r"[0-9a-f]{64}", item) for item in ids):
            raise ValueError("Ambiguous owned fixture inventory")
        return ids

    ids = lookup()
    if ids:
        # A failed run can leave a created-but-not-running container. Stop
        # alone would not remove it. Only remove the exact labelled ID.
        run_command("docker", "rm", "-f", ids[0], timeout=15)
    if lookup():
        raise ValueError("Owned fixture cleanup incomplete")


MEMORY_FIELDS = ("MemTotal", "MemAvailable", "SwapTotal", "SwapFree")


def parse_guest_memory(raw):
    values = {}
    for key in MEMORY_FIELDS:
        lines = [line for line in raw.splitlines() if line.startswith(key + ":")]
        if len(lines) != 1:
            raise ValueError("Guest memory inventory unavailable or ambiguous")
        match = re.fullmatch(re.escape(key) + r":\s+([0-9]{1,12}) kB\s*", lines[0])
        if not match:
            raise ValueError("Invalid guest memory value")
        values[key] = int(match[1])
    if not 0 < values["MemTotal"] or values["MemAvailable"] > values["MemTotal"] or values["SwapFree"] > values["SwapTotal"]:
        raise ValueError("Inconsistent guest memory values")
    return {key + "_kib": value for key, value in values.items()}


def guest_memory(adb, serial):
    try:
        return parse_guest_memory(command(adb, "-s", serial, "shell", "cat", "/proc/meminfo", timeout=5))
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError):
        return None


def publish_report(path, report):
    # Exclusive publication using a same-directory hard link after flushing.
    # A failed write never creates an accepted destination.
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=".lifecycle-", suffix=".tmp", delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(report, stream, indent=2, allow_nan=False)
            stream.flush()
            os.fsync(stream.fileno())
        except BaseException:
            stream.close()
            temporary.unlink(missing_ok=True)
            raise
    try:
        os.link(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def failure_path(output):
    return output.with_name(output.name + ".failed.json")


def execute(args):
    if (not args.disposable_emulator or not re.fullmatch(r"emulator-[0-9]+", args.serial)
            or not 1 <= args.cycles <= 100
            or not all(re.fullmatch(r"[a-fA-F0-9]{64}", digest)
                       for digest in (args.engine_apk_sha256, args.test_apk_sha256))
            or args.output.exists() or failure_path(args.output).exists()
            or not args.output.parent.is_dir()):
        raise ValueError("Require disposable emulator, exact APK hashes, 1-100 cycles and new report path")
    thread_audit = getattr(args, "thread_audit", False)
    thread_identity = getattr(args, "thread_identity_audit", False)
    if thread_identity and not thread_audit:
        raise ValueError("Thread identity audit requires thread audit")
    if thread_audit and (args.engine != "openvpn" or args.mode != "warm" or args.cycles < 3):
        raise ValueError("Thread audit requires OpenVPN warm mode with 3-100 cycles")
    adb, serial = args.adb, args.serial
    package = PACKAGES[args.engine]
    test_package = package + ".test"
    engine_hash, test_hash = args.engine_apk_sha256.lower(), args.test_apk_sha256.lower()
    if (read(adb, serial, "get-state").strip() != "device"
            or read(adb, serial, "shell", "getprop", "ro.kernel.qemu").strip() != "1"
            or read(adb, serial, "shell", "getprop", "ro.product.cpu.abi").strip() != "x86_64"):
        raise ValueError("Expected disposable x86-64 emulator")
    verify_installed_apk(adb, serial, package, engine_hash)
    verify_installed_apk(adb, serial, test_package, test_hash)
    uid = verify_package_uid(adb, serial, package)
    api = read(adb, serial, "shell", "getprop", "ro.build.version.sdk").strip()

    def force_stop():
        command(adb, "-s", serial, "shell", "am", "force-stop", package)
        for _ in range(20):
            processes = parse_uid_processes(read(adb, serial, "shell", "ps", "-A", "-o", "UID,PID,NAME"), uid)
            if not processes:
                return
            time.sleep(0.25)
        raise ValueError("Cold process inventory is not empty")

    root = Path(__file__).resolve().parents[1]
    name = "blackout-lifecycle-" + uuid.uuid4().hex
    rows, evidence = [], []
    thread_observations = None
    cleanup_ok = True
    consent_attempted = False
    started = False
    launch_attempted = False
    memory_evidence = getattr(args, "guest_memory_evidence", False)
    exit_delta_evidence = getattr(args, "exit_delta_evidence", False)
    memory_samples = []
    diagnostic = None
    stage = "setup"
    with tempfile.TemporaryDirectory(prefix="bk-lifecycle-") as directory:
        try:
            force_stop()
            consent_attempted = True
            command(adb, "-s", serial, "shell", "cmd", "appops", "set", package, "ACTIVATE_VPN", "allow")
            docker = ["docker", "run", "--pull", "never", "--rm", "-d", "--name", name,
                      "--label", fixture_owner_label(name), "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
                      "--sysctl", "net.ipv4.ip_forward=0", "--sysctl", "net.ipv6.conf.all.forwarding=0",
                      "-p", "127.0.0.1:11940:11940/tcp", "-v", str(root) + ":/repo:ro"]
            profile = None
            if args.engine == "mihomo":
                docker += ["-p", "127.0.0.1:11940:11940/udp", "-e", "BLACKOUT_FIXTURE_DIAGNOSTIC=1",
                           "blackout-openvpn-server-lab:review",
                           "python3", "/repo/tool/mihomo_android_socks_fixture.py"]
                ready = "MIHOMO_FIXTURE_READY"
            else:
                docker += ["--cap-add", "NET_ADMIN", "--cap-add", "NET_BIND_SERVICE", "--device", "/dev/net/tun",
                           "-v", directory + ":/fixture", "blackout-openvpn-server-lab:review",
                           "bash", "/repo/tool/test_openvpn_android_fixture.sh", "cert", "tcp",
                           str(min(7200, args.cycles * 80 + 120))]
                ready = "SYNTHETIC_ANDROID_FIXTURE_READY"
            launch_attempted = True
            command(*docker, timeout=60)
            started = True
            for _ in range(100):
                if ready in command("docker", "logs", name).splitlines():
                    break
                time.sleep(0.25)
            else:
                raise ValueError("Fixture readiness not confirmed")
            if args.engine == "openvpn":
                data = (Path(directory) / "profile.ovpn").read_bytes()
                if not 0 < len(data) <= 65536:
                    raise ValueError("Synthetic profile size invalid")
                profile = base64.b64encode(data).decode("ascii")
            stage = "instrumentation"
            batches = [1] * args.cycles if args.mode == "cold" else [args.cycles]
            for cycles in batches:
                if args.mode == "cold":
                    force_stop()
                if memory_evidence:
                    memory_samples.append({"completed_cycles": len(rows), "before": guest_memory(adb, serial)})
                before_exits = collect_exit_inventory(adb, serial, package) if exit_delta_evidence else None
                invocation = [adb, "-s", serial, "shell", "am", "instrument", "-w", "-r",
                              "-e", "mode", "lifecycle", "-e", "cycles", str(cycles)]
                if thread_audit:
                    invocation += ["-e", "threadAudit", "true"]
                if thread_identity:
                    invocation += ["-e", "threadIdentityAudit", "true"]
                if profile:
                    invocation += ["-e", "fixture", profile]
                invocation += [test_package + "/com.blackoutkit.vpn." + RUNNERS[args.engine]]
                try:
                    raw = command(*invocation, timeout=min(7200, 80 * cycles + (65 if thread_audit else 30)))
                except RuntimeError:
                    diagnostic = {"failure": None, "instrumentation": {"kind": "transport-or-deadline"},
                                  "previous_completed_batches": len(rows),
                                  "exit_reason_history": collect_exit_history(adb, serial, package)}
                    if exit_delta_evidence:
                        diagnostic["exit_record_delta"] = exit_record_delta(
                            before_exits, collect_exit_inventory(adb, serial, package))
                    raise
                try:
                    batch = parse_block(raw, args.engine, cycles)
                    if thread_audit:
                        thread_observations = parse_thread_audit(raw, cycles, require_identity=thread_identity)
                except ValueError:
                    try:
                        fixture = command("docker", "logs", name) if args.engine == "mihomo" else None
                    except RuntimeError:
                        fixture = None
                    diagnostic = failure_diagnostics(raw, fixture, cycles)
                    diagnostic["previous_completed_batches"] = len(rows)
                    diagnostic["exit_reason_history"] = collect_exit_history(adb, serial, package)
                    if exit_delta_evidence:
                        diagnostic["exit_record_delta"] = exit_record_delta(
                            before_exits, collect_exit_inventory(adb, serial, package))
                    print("LIFECYCLE_FAILURE_DIAGNOSTICS " + json.dumps(diagnostic), flush=True)
                    raise
                rows.extend(batch)
                evidence.append(hashlib.sha256(raw.encode("utf-8")).hexdigest())
                print(f"LIFECYCLE_PROGRESS {len(rows)}/{args.cycles}", flush=True)
            stage = "fixture-inventory"
            if args.engine == "mihomo":
                fixture_lines = command("docker", "logs", name).splitlines()
                if any(fixture_lines.count(f"{protocol}_FIXTURE_PASS") != args.cycles for protocol in PROTOCOLS):
                    raise ValueError("Upstream lifecycle payload inventory incomplete")
            else:
                # A fixture cannot silently expire or be replaced mid-series.
                if ready not in command("docker", "logs", name).splitlines():
                    raise ValueError("OpenVPN fixture evidence unavailable")
            stage = "identity-recheck"
            verify_installed_apk(adb, serial, package, engine_hash)
            verify_installed_apk(adb, serial, test_package, test_hash)
            if verify_package_uid(adb, serial, package) != uid:
                raise ValueError("Package identity changed")
            stage = "cleanup"
        except (ValueError, RuntimeError, subprocess.SubprocessError, OSError):
            if diagnostic is None:
                diagnostic = {"failure": None, "fixture_counts": None,
                              "previous_completed_batches": len(rows)}
            if memory_evidence:
                diagnostic["guest_memory_at_failure"] = guest_memory(adb, serial)
            raise
        finally:
            actions = [force_stop]
            if consent_attempted:
                actions.append(lambda: command(adb, "-s", serial, "shell", "cmd", "appops", "set", package, "ACTIVATE_VPN", "default"))
            if started:
                actions.append(lambda: command("docker", "stop", "-t", "2", name))
            elif launch_attempted:
                actions.append(lambda: remove_uncertain_fixture(command, name))
            for action in actions:
                try:
                    action()
                except (ValueError, RuntimeError, subprocess.SubprocessError, OSError):
                    cleanup_ok = False
                    print("LIFECYCLE_CLEANUP_INCOMPLETE", flush=True)
            if diagnostic is not None or not cleanup_ok:
                failure_report = {
                    "status": "failed", "engine": args.engine, "mode": args.mode,
                    "requested_cycles": args.cycles, "stage": stage,
                    "engine_apk_sha256": engine_hash, "test_apk_sha256": test_hash,
                    "cleanup_ok": cleanup_ok, "verified_completed_cycles": len(rows),
                    "completed_batch_samples": rows,
                    "completed_batch_output_sha256": evidence,
                    "diagnostics": diagnostic,
                    "scope": "failed synthetic lifecycle attempt; not acceptance evidence",
                }
                if memory_evidence:
                    failure_report["guest_memory_samples"] = memory_samples
                try:
                    publish_report(failure_path(args.output), failure_report)
                except (ValueError, OSError):
                    # Do not mask the original failure or publish a pass.
                    print("LIFECYCLE_FAILURE_REPORT_UNAVAILABLE", flush=True)
        if not cleanup_ok or len(rows) != args.cycles:
            raise ValueError("Lifecycle acceptance incomplete")
        report = {
            "engine": args.engine, "mode": args.mode, "cycles": len(rows),
            "engine_apk_sha256": engine_hash, "test_apk_sha256": test_hash,
            "device_abi": "x86_64", "api": api, "samples": rows, "summary": summary(rows, args.mode),
            "instrumentation_output_sha256": evidence,
            "scope": "synthetic emulator engine-session lifecycle; own UID traffic and own-process FD/thread counts",
            "limitations": "Warm excludes the first cycle. Cold means process force-stopped, not device boot or app first frame. "
                           "Counts are not all-UID memory or proof of leak freedom. No p95 below 30 observations. "
                           "OpenVPN certificate IPv4 fixture only (native load contract precedes timing); "
                           "Mihomo dual-stack own UID, not independent UID.",
        }
        if thread_audit:
            report["thread_audit"] = thread_observations
            report["limitations"] += " Thread classes are coarse own-process comm categories, not stack traces; audit observations add overhead outside measured intervals."
        if memory_evidence:
            report["guest_memory_samples"] = memory_samples
            report["limitations"] += " Guest memory observations occur before each instrumentation batch, not inside timed intervals; missing observations are null."
        publish_report(args.output, report)
        print("BLACKOUT_LIFECYCLE_ACCEPTANCE_PASS", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial", required=True)
    parser.add_argument("--disposable-emulator", action="store_true")
    parser.add_argument("--engine", choices=PACKAGES, required=True)
    parser.add_argument("--mode", choices=("cold", "warm"), required=True)
    parser.add_argument("--cycles", type=int, required=True)
    parser.add_argument("--thread-audit", action="store_true")
    parser.add_argument("--thread-identity-audit", action="store_true")
    parser.add_argument("--guest-memory-evidence", action="store_true")
    parser.add_argument("--exit-delta-evidence", action="store_true")
    parser.add_argument("--engine-apk-sha256", required=True)
    parser.add_argument("--test-apk-sha256", required=True)
    parser.add_argument("--output", type=Path, required=True)
    execute(parser.parse_args())


if __name__ == "__main__":
    main()
