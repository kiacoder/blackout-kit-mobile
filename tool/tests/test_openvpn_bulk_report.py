import socket
import json
import tempfile
from argparse import Namespace
from pathlib import Path
from unittest.mock import patch
import threading
import unittest

from tool.openvpn_bulk_fixture import CHUNK, CHUNKS, echo_workload, exact
from tool.openvpn_bulk_report import validate
from tool.openvpn_bulk_performance import execute


def evidence():
    rows = [f"OPENVPN_BULK_SAMPLE mode={mode} bytes=8388608 connect_ns=1000000 echo_ns=2000000000"
            for mode in ("direct", "tunnel") for _ in range(3)]
    logs = ["OPENVPN_BULK_FIXTURE_READY"] + ["OPENVPN_BULK_FIXTURE_PASS mode=direct"] * 3
    logs += ["OPENVPN_BULK_FIXTURE_PASS mode=tunnel"] * 3
    return rows + ["OPENVPN_BULK_PASS", "INSTRUMENTATION_CODE: -1"], logs


class OpenVpnBulkReportTests(unittest.TestCase):
    def test_exact_echo_window(self):
        server, client = socket.socketpair()
        errors = []

        def worker():
            try:
                with server:
                    echo_workload(server)
            except (OSError, ValueError, EOFError) as error:
                errors.append(error)

        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        with client:
            client.settimeout(5)
            for _ in range(CHUNKS // 8):
                client.sendall(CHUNK * 8)
                for _ in range(8):
                    self.assertEqual(exact(client, len(CHUNK)), CHUNK)
            self.assertEqual(client.recv(1), b"")
        thread.join(5)
        self.assertFalse(thread.is_alive())
        self.assertEqual(errors, [])

    def test_integrity_failure(self):
        server, client = socket.socketpair()
        with server, client:
            client.sendall(bytes(len(CHUNK)))
            with self.assertRaises(ValueError):
                echo_workload(server)

    def test_exact_report(self):
        raw, logs = evidence()
        result = validate("\n".join(raw), "\n".join(logs))
        self.assertEqual(len(result["samples"]), 6)
        self.assertAlmostEqual(result["summary"]["direct"]["median_payload_mbps"], 33.554432)
        self.assertEqual(validate(chr(10).join(result["instrumentation_evidence"]),
                                  chr(10).join(result["fixture_evidence"])), result)

    def test_reject_incomplete_failed_or_mixed_evidence(self):
        raw, logs = evidence()
        for bad in (raw[1:], raw + [raw[0]], raw[:-1],
                    raw + ["INSTRUMENTATION_CODE: 0"],
                    [line.replace("bytes=8388608", "bytes=1048576") for line in raw],
                    [line.replace("echo_ns=2000000000", "echo_ns=45000000000") for line in raw],
                    [line.replace("mode=tunnel", "mode=direct") for line in raw]):
            with self.assertRaises(ValueError):
                validate("\n".join(bad), "\n".join(logs))
        for bad in (logs[1:], logs[:-1], logs + ["OPENVPN_BULK_FIXTURE_FAIL"],
                    logs + [logs[-1]], list(reversed(logs))):
            with self.assertRaises(ValueError):
                validate("\n".join(raw), "\n".join(bad))

    def test_runner_validates_before_publication_and_cleans_up(self):
        for fail in ("none", "payload", "cleanup"):
            with self.subTest(fail=fail), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / "report.json"
                args = Namespace(disposable_emulator=True, serial="emulator-5554",
                                 adb="adb", engine_apk_sha256="a"*64, test_apk_sha256="b"*64,
                                 output=output)
                calls = []
                raw, fixture = evidence()
                if fail == "payload":
                    raw[-1] = "INSTRUMENTATION_CODE: 0"
                def fake_command(*argv, **kwargs):
                    calls.append(argv)
                    if argv[:2] == ("docker", "run"):
                        volume = next(arg for arg in argv if arg.endswith(":/fixture"))
                        Path(volume.removesuffix(":/fixture"), "profile.ovpn").write_bytes(b"synthetic")
                    if argv[:2] == ("docker", "logs"):
                        return "SYNTHETIC_ANDROID_FIXTURE_READY" + chr(10) + chr(10).join(fixture)
                    if "instrument" in argv:
                        return chr(10).join(raw)
                    if argv[:2] == ("docker", "stop") and fail == "cleanup":
                        raise RuntimeError("synthetic cleanup failure")
                    return ""
                with (patch("tool.openvpn_bulk_performance.read",
                            side_effect=["device", "1", "x86_64", "37", "", ""]),
                      patch("tool.openvpn_bulk_performance.verify_installed_apk"),
                      patch("tool.openvpn_bulk_performance.verify_package_uid", return_value=10042),
                      patch("tool.openvpn_bulk_performance.parse_uid_processes", return_value={}),
                      patch("tool.openvpn_bulk_performance.command", side_effect=fake_command)):
                    if fail == "none":
                        execute(args)
                    else:
                        with self.assertRaises(ValueError):
                            execute(args)
                self.assertTrue(any(c[:2] == ("docker", "stop") for c in calls))
                self.assertTrue(any(c[-2:] == ("ACTIVATE_VPN", "default") for c in calls))
                if fail == "none":
                    report = json.loads(output.read_text(encoding="utf-8"))
                    self.assertEqual(len(report["samples"]), 6)
                    self.assertFalse(output.with_name(output.name + ".failed.json").exists())
                else:
                    self.assertFalse(output.exists())
                    report = json.loads(output.with_name(output.name + ".failed.json").read_text(encoding="utf-8"))
                    self.assertEqual(report["status"], "failed")
                    self.assertEqual(report["cleanup_ok"], fail != "cleanup")

    def test_runner_rejects_non_disposable_before_adb(self):
        with tempfile.TemporaryDirectory() as directory:
            args = Namespace(disposable_emulator=False, serial="emulator-5554",
                             adb="adb", engine_apk_sha256="a"*64, test_apk_sha256="b"*64,
                             output=Path(directory) / "report.json")
            with patch("tool.openvpn_bulk_performance.read") as reader, self.assertRaises(ValueError):
                execute(args)
            reader.assert_not_called()
