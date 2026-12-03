'''Opt-in OpenVPN 8 MiB direct/tunnel benchmark on an owned x86-64 emulator.'''
import argparse
import base64
import hashlib
import json
import re
import subprocess
import tempfile
import time
import uuid
from pathlib import Path

from tool.device_metrics import read, verify_installed_apk, verify_package_uid, parse_uid_processes
from tool.lifecycle_performance import command, publish_report, failure_path, failure_diagnostics
from tool.openvpn_bulk_report import validate

PACKAGE = "com.blackoutkit.vpn.openvpntest"
TEST_PACKAGE = PACKAGE + ".test"
RUNNER = TEST_PACKAGE + "/com.blackoutkit.vpn.OpenVpnCandidateAcceptance"


def execute(args):
    if (not args.disposable_emulator or not re.fullmatch(r"emulator-[0-9]+", args.serial)
            or not all(re.fullmatch(r"[a-fA-F0-9]{64}", digest)
                       for digest in (args.engine_apk_sha256, args.test_apk_sha256))
            or args.output.exists() or failure_path(args.output).exists() or not args.output.parent.is_dir()):
        raise ValueError("Require owned disposable emulator, pinned APKs and a new report")
    adb, serial = args.adb, args.serial
    engine_hash, test_hash = args.engine_apk_sha256.lower(), args.test_apk_sha256.lower()
    if (read(adb, serial, "get-state").strip() != "device"
            or read(adb, serial, "shell", "getprop", "ro.kernel.qemu").strip() != "1"
            or read(adb, serial, "shell", "getprop", "ro.product.cpu.abi").strip() != "x86_64"):
        raise ValueError("Expected disposable x86-64 emulator")
    verify_installed_apk(adb, serial, PACKAGE, engine_hash)
    verify_installed_apk(adb, serial, TEST_PACKAGE, test_hash)
    uid = verify_package_uid(adb, serial, PACKAGE)
    api = read(adb, serial, "shell", "getprop", "ro.build.version.sdk").strip()

    def force_stop():
        command(adb, "-s", serial, "shell", "am", "force-stop", PACKAGE)
        for _ in range(20):
            processes = parse_uid_processes(read(adb, serial, "shell", "ps", "-A", "-o", "UID,PID,NAME"), uid)
            if not processes:
                return
            time.sleep(.25)
        raise ValueError("Package process inventory not empty")

    root = Path(__file__).resolve().parents[1]
    name = "blackout-bulk-" + uuid.uuid4().hex
    started, consent_attempted, cleanup_ok = False, False, True
    failed, stage, raw, fixture = True, "setup", "", None
    with tempfile.TemporaryDirectory(prefix="bk-openvpn-bulk-") as directory:
        try:
            force_stop()
            consent_attempted = True
            command(adb, "-s", serial, "shell", "cmd", "appops", "set", PACKAGE, "ACTIVATE_VPN", "allow")
            command("docker", "run", "--pull", "never", "--rm", "-d", "--name", name,
                    "--cap-drop", "ALL", "--cap-add", "NET_ADMIN", "--cap-add", "NET_BIND_SERVICE",
                    "--device", "/dev/net/tun", "--security-opt", "no-new-privileges",
                    "--sysctl", "net.ipv4.ip_forward=0", "--sysctl", "net.ipv6.conf.all.forwarding=0",
                    "-p", "127.0.0.1:11940:11940/tcp", "-p", "127.0.0.1:11941:41008/tcp",
                    "-v", str(root) + ":/repo:ro", "-v", directory + ":/fixture",
                    "blackout-openvpn-server-lab:review", "bash", "/repo/tool/test_openvpn_bulk_fixture.sh",
                    timeout=60)
            started = True
            for _ in range(120):
                lines = command("docker", "logs", name).splitlines()
                if lines.count("OPENVPN_BULK_FIXTURE_READY") == 1 and lines.count("SYNTHETIC_ANDROID_FIXTURE_READY") == 1:
                    break
                time.sleep(.25)
            else:
                raise ValueError("Bulk fixture readiness not confirmed")
            data = (Path(directory) / "profile.ovpn").read_bytes()
            if not 0 < len(data) <= 65536:
                raise ValueError("Synthetic profile size invalid")
            profile = base64.b64encode(data).decode("ascii")
            stage = "instrumentation"
            raw = command(adb, "-s", serial, "shell", "am", "instrument", "-w", "-r",
                          "-e", "mode", "bulk-throughput", "-e", "fixture", profile, RUNNER, timeout=360)
            fixture = command("docker", "logs", name)
            stage = "validate"
            report = validate(raw, fixture)
            stage = "identity-recheck"
            verify_installed_apk(adb, serial, PACKAGE, engine_hash)
            verify_installed_apk(adb, serial, TEST_PACKAGE, test_hash)
            if verify_package_uid(adb, serial, PACKAGE) != uid:
                raise ValueError("Package identity changed")
            stage = "cleanup"
            failed = False
        finally:
            actions = [force_stop]
            if consent_attempted:
                actions.append(lambda: command(adb, "-s", serial, "shell", "cmd", "appops", "set", PACKAGE, "ACTIVATE_VPN", "default"))
            if started:
                actions.append(lambda: command("docker", "stop", "-t", "2", name))
            for action in actions:
                try:
                    action()
                except (ValueError, RuntimeError, OSError, subprocess.SubprocessError):
                    cleanup_ok = False
                    print("OPENVPN_BULK_CLEANUP_INCOMPLETE", flush=True)
            if failed or not cleanup_ok:
                diagnosis = failure_diagnostics(raw, None, 1)
                try:
                    publish_report(failure_path(args.output), {
                        "status": "failed", "stage": stage, "cleanup_ok": cleanup_ok,
                        "engine_apk_sha256": engine_hash, "test_apk_sha256": test_hash,
                        "failure": diagnosis["failure"],
                        "fixture_pass_count": sum(line in ("OPENVPN_BULK_FIXTURE_PASS mode=direct",
                                                           "OPENVPN_BULK_FIXTURE_PASS mode=tunnel")
                                                  for line in fixture.splitlines()) if fixture is not None else None,
                    })
                except (ValueError, OSError):
                    print("OPENVPN_BULK_FAILURE_REPORT_UNAVAILABLE", flush=True)
        if not cleanup_ok:
            raise ValueError("Bulk cleanup incomplete")
        report.update(engine_apk_sha256=engine_hash, test_apk_sha256=test_hash, api=api,
                      device_abi="x86_64", instrumentation_sha256=hashlib.sha256(raw.encode()).hexdigest(),
                      fixture_sha256=hashlib.sha256(fixture.encode()).hexdigest())
        publish_report(args.output, report)
        print(json.dumps(report["summary"]), flush=True)
        print("OPENVPN_BULK_ACCEPTANCE_PASS", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial", required=True)
    parser.add_argument("--disposable-emulator", action="store_true")
    parser.add_argument("--engine-apk-sha256", required=True)
    parser.add_argument("--test-apk-sha256", required=True)
    parser.add_argument("--output", type=Path, required=True)
    execute(parser.parse_args())


if __name__ == "__main__":
    main()
