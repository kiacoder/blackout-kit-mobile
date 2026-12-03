'''Launch a disposable, pinned x86-64 Mihomo lifecycle lab on Windows.

The inner lifecycle report covers the VPN test. The separate wrapper report
covers guest admission and teardown; both are required for an owned run.
'''
import argparse
import hashlib
import json
import re
import socket
import subprocess
import time
from pathlib import Path

from tool.lifecycle_performance import command, execute as lifecycle, failure_path, publish_report, summary
from tool.device_metrics import verify_installed_apk

MIN_FREE_KIB = 12 * 1024 * 1024
ROOT = Path(__file__).resolve().parents[1]


def verify_artifact(path, expected):
    if not re.fullmatch(r"[a-f0-9]{64}", expected) or not path.is_file():
        raise ValueError("Pinned APK required")
    with path.open("rb") as stream:
        actual = hashlib.file_digest(stream, "sha256").hexdigest()
    if actual != expected:
        raise ValueError("APK identity mismatch")


def host_memory():
    raw = command("powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
                  "(Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory", timeout=15).strip()
    if not re.fullmatch(r"[1-9][0-9]{0,11}", raw):
        raise ValueError("Host memory observation unavailable")
    return int(raw)


def emulator_inventory(adb):
    raw = command(adb, "devices", timeout=15)
    rows = raw.strip().splitlines()
    if not rows or rows[0] != "List of devices attached":
        raise ValueError("ADB inventory unavailable")
    emulators = set()
    for row in rows[1:]:
        fields = row.split()
        if len(fields) != 2:
            raise ValueError("Unexpected ADB inventory")
        if fields[0].startswith("emulator-"):
            if not re.fullmatch(r"emulator-[0-9]+", fields[0]) or fields[0] in emulators:
                raise ValueError("Ambiguous emulator inventory")
            emulators.add(fields[0])
    return emulators


def require_free_ports(port):
    # Admission observation only; the operator must reserve this serial.
    sockets = []
    try:
        for candidate in (port, port + 1):
            sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            sockets.append(sock)
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            sock.bind(("127.0.0.1", candidate))
    except OSError:
        raise ValueError("Emulator port already in use") from None
    finally:
        for sock in sockets:
            sock.close()


def install(adb, serial, path):
    raw = command(adb, "-s", serial, "install", "--no-streaming", str(path), timeout=240)
    if raw.splitlines().count("Success") != 1:
        raise ValueError("APK installation not confirmed")


def await_boot(adb, serial, process):
    deadline = time.monotonic() + 200
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError("Owned emulator exited before boot")
        try:
            if (command(adb, "-s", serial, "get-state", timeout=5).strip() == "device"
                    and command(adb, "-s", serial, "shell", "getprop",
                                "sys.boot_completed", timeout=5).strip() == "1"):
                return
        except RuntimeError:
            pass
        time.sleep(2)
    raise RuntimeError("Owned emulator boot deadline exceeded")


def stop_owned(adb, serial, process):
    # Only address the newly launched serial while its process is alive.
    # Never kill an existing emulator or unrelated Windows process.
    if process.poll() is None:
        try:
            if serial in emulator_inventory(adb):
                command(adb, "-s", serial, "emu", "kill", timeout=10)
        except (RuntimeError, ValueError):
            pass
        try:
            process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=15)
    # A launcher can exit while a descendant survives. Refuse to claim
    # cleanup until both the process handle and ADB inventory confirm it.
    # ADB can retain a disconnected serial briefly after the emulator
    # process exits. Require a bounded, positive absence observation.
    deadline = time.monotonic() + 15
    while True:
        if process.poll() is not None:
            try:
                if serial not in emulator_inventory(adb):
                    return
            except (RuntimeError, ValueError):
                pass
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError("Owned emulator cleanup not confirmed")
        time.sleep(min(0.5, remaining))


def validated_inner_hash(output, args):
    """Bind the wrapper to the expected completed inner report, not file existence."""
    if failure_path(output).exists() or not output.is_file() or not 0 < output.stat().st_size <= 2_000_000:
        raise ValueError("Lifecycle report missing or incomplete")
    raw = output.read_bytes()
    if not 0 < len(raw) <= 2_000_000:
        raise ValueError("Lifecycle report size invalid")
    report = json.loads(raw)
    expected = {"engine": "mihomo", "mode": args.mode, "cycles": args.cycles,
                "engine_apk_sha256": args.engine_sha, "test_apk_sha256": args.test_sha,
                "device_abi": "x86_64"}
    if (not isinstance(report, dict) or "status" in report
            or any(report.get(k) != v for k, v in expected.items())
            or type(report.get("cycles")) is not int
            or not isinstance(report.get("api"), str)
            or not re.fullmatch(r"[1-9][0-9]{0,2}", report["api"])):
        raise ValueError("Lifecycle report identity mismatch")
    rows = report.get("samples")
    fields = {"ready_ns", "traffic_ns", "stop_ns", "fd_before", "fd_after",
              "threads_before", "threads_after"}
    if not isinstance(rows, list) or len(rows) != args.cycles:
        raise ValueError("Lifecycle report sample inventory invalid")
    for row in rows:
        if (not isinstance(row, dict) or set(row) != fields
                or any(type(value) is not int or value <= 0 for value in row.values())
                or not row["ready_ns"] < row["traffic_ns"] <= 120_000_000_000
                or row["stop_ns"] > 20_000_000_000
                or any(row[k] > 999999 for k in fields if not k.endswith("_ns"))):
            raise ValueError("Lifecycle report sample invalid")
    batches = args.cycles if args.mode == "cold" else 1
    hashes = report.get("instrumentation_output_sha256")
    memory = report.get("guest_memory_samples")
    if (not isinstance(hashes, list) or len(hashes) != batches
            or any(not isinstance(h, str) or not re.fullmatch(r"[a-f0-9]{64}", h) for h in hashes)
            or not isinstance(memory, list) or len(memory) != batches
            or any(not isinstance(item, dict) or set(item) != {"completed_cycles", "before"}
                   or type(item["completed_cycles"]) is not int or item["completed_cycles"] != i
                   for i, item in enumerate(memory))
            or report.get("summary") != summary(rows, args.mode)):
        raise ValueError("Lifecycle report evidence mismatch")
    return hashlib.sha256(raw).hexdigest()


def wrapper_path(output):
    return output.with_name(output.name + ".wrapper.json")


def run(args):
    if (not args.disposable_emulator or not 5554 <= args.port <= 5682 or args.port % 2
            or not 1 <= args.cycles <= 100 or args.mode not in ("cold", "warm")):
        raise ValueError("Require explicit disposable emulator and bounded port/cycles")
    output = args.output.resolve()
    wrapper = wrapper_path(output)
    stdout = output.with_name(output.name + ".emulator.stdout")
    stderr = output.with_name(output.name + ".emulator.stderr")
    if not output.parent.is_dir() or any(p.exists() for p in (output, failure_path(output), wrapper, stdout, stderr)):
        raise ValueError("Require new artifact paths")
    sdk = args.sdk.resolve()
    adb = str(sdk / "platform-tools/adb.exe")
    emulator = sdk / "emulator/emulator.exe"
    if not Path(adb).is_file() or not emulator.is_file():
        raise ValueError("Android SDK tools unavailable")
    files = [(args.engine_apk.resolve(), args.engine_sha),
             (args.test_apk.resolve(), args.test_sha),
             (args.probe_apk.resolve(), args.probe_sha)]
    for path, digest in files:
        verify_artifact(path, digest)
    if emulator_inventory(adb):
        raise ValueError("Another emulator is already present")
    serial = f"emulator-{args.port}"
    require_free_ports(args.port)
    free = host_memory()
    if free < MIN_FREE_KIB:
        raise ValueError(f"Host memory admission refused ({free} KiB)")
    stage = "launch"
    process = None
    cleaned = False
    failure = None
    validated_hash = None
    # The runner has exclusive use of this fresh serial. Do not start
    # another emulator on it concurrently.
    try:
        with stdout.open("xb") as out, stderr.open("xb") as err:
            process = subprocess.Popen(
                [str(emulator), "-avd", "Pixel_8", "-port", str(args.port),
                 "-read-only", "-no-snapshot", "-no-window", "-no-audio",
                 "-gpu", "swiftshader_indirect", "-memory", "6144"],
                cwd=ROOT, stdout=out, stderr=err)
            stage = "boot"
            await_boot(adb, serial, process)
            print("OWNED_EMULATOR_BOOT_PASS", flush=True)
            stage = "install"
            for path, digest in files:
                verify_artifact(path, digest)
                install(adb, serial, path)
                print("PINNED_APK_INSTALL_PASS " + digest, flush=True)
            stage = "identity"
            verify_installed_apk(adb, serial, "com.blackoutkit.vpn.openvpntest", args.probe_sha)
            stage = "lifecycle"
            lifecycle(argparse.Namespace(
                adb=adb, serial=serial, disposable_emulator=True,
                engine="mihomo", mode=args.mode, cycles=args.cycles,
                engine_apk_sha256=args.engine_sha, test_apk_sha256=args.test_sha,
                output=output, guest_memory_evidence=True, exit_delta_evidence=True))
            validated_hash = validated_inner_hash(output, args)
            stage = "identity-recheck"
            verify_installed_apk(adb, serial, "com.blackoutkit.vpn.openvpntest", args.probe_sha)
            stage = "complete"
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError, KeyboardInterrupt) as exc:
        failure = exc
    finally:
        if process is not None:
            try:
                stop_owned(adb, serial, process)
                cleaned = True
            except (ValueError, RuntimeError, OSError, subprocess.SubprocessError):
                cleaned = False
        inner = output if output.is_file() else failure_path(output)
        inner_hash = None
        try:
            if inner.is_file() and 0 < inner.stat().st_size <= 2_000_000:
                inner_hash = hashlib.sha256(inner.read_bytes()).hexdigest()
        except OSError:
            pass
        accepted = (stage == "complete" and failure is None and cleaned
                    and validated_hash is not None and inner_hash == validated_hash
                    and not failure_path(output).exists())
        publish_report(wrapper, {"status": "accepted" if accepted else "incomplete",
                                 "inner_report_sha256": inner_hash,
                                 "stage": stage, "host_free_kib_at_admission": free,
                                 "guest_memory_mib": 6144, "mode": args.mode, "cycles": args.cycles,
                                 "engine_apk_sha256": args.engine_sha, "test_apk_sha256": args.test_sha,
                                 "probe_apk_sha256": args.probe_sha, "owned_guest_cleanup_confirmed": cleaned,
                                 "limitations": "Separate wrapper evidence; host interruption and concurrent serial use are outside cleanup guarantee."})
    if failure is not None or not accepted:
        raise RuntimeError("Owned lifecycle attempt incomplete") from None
    print("OWNED_LIFECYCLE_ACCEPTANCE_PASS", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("sdk", "engine-apk", "test-apk", "probe-apk", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    for name in ("engine-sha", "test-sha", "probe-sha"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--cycles", type=int, required=True)
    parser.add_argument("--mode", choices=("cold", "warm"), required=True)
    parser.add_argument("--disposable-emulator", action="store_true")
    run(parser.parse_args())


if __name__ == "__main__":
    main()
