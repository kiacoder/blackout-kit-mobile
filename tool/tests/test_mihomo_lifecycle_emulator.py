import hashlib
import json
import subprocess
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path
from unittest.mock import Mock, patch

from tool.mihomo_lifecycle_emulator import (
    MIN_FREE_KIB, emulator_inventory, install, run, stop_owned, verify_artifact, wrapper_path, validated_inner_hash,
)

from tool.lifecycle_performance import summary


class OwnedLifecycleTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        for tool in ("platform-tools/adb.exe", "emulator/emulator.exe"):
            path = self.root / tool
            path.parent.mkdir()
            path.write_bytes(b"fixture")
        self.args = Namespace(disposable_emulator=True, port=5638, cycles=30,
                              mode="cold", sdk=self.root, output=self.root/"result.json")
        for name in ("engine", "test", "probe"):
            path = self.root / (name + ".apk")
            path.write_bytes(name.encode())
            setattr(self.args, name + "_apk", path)
            setattr(self.args, name + "_sha", hashlib.sha256(path.read_bytes()).hexdigest())

    def inner_report(self):
        rows = [dict(ready_ns=1, traffic_ns=2, stop_ns=1, fd_before=1, fd_after=1,
                     threads_before=1, threads_after=1) for _ in range(self.args.cycles)]
        batches = self.args.cycles if self.args.mode == "cold" else 1
        return dict(engine="mihomo", mode=self.args.mode, cycles=self.args.cycles,
                    engine_apk_sha256=self.args.engine_sha, test_apk_sha256=self.args.test_sha,
                    device_abi="x86_64", api="37", samples=rows, summary=summary(rows, self.args.mode),
                    instrumentation_output_sha256=["a" * 64] * batches,
                    guest_memory_samples=[dict(completed_cycles=i, before=None) for i in range(batches)])

    def test_inner_report_rejects_mismatched_evidence(self):
        for mode in ("cold", "warm"):
            self.args.mode = mode
            report = self.inner_report()
            self.args.output.write_text(json.dumps(report), encoding="utf-8")
            self.assertEqual(validated_inner_hash(self.args.output, self.args),
                             hashlib.sha256(self.args.output.read_bytes()).hexdigest())
            for field, value in (("engine", "openvpn"), ("cycles", 1), ("samples", []),
                                 ("summary", {}), ("instrumentation_output_sha256", []),
                                 ("guest_memory_samples", []), ("status", "failed")):
                self.args.output.write_text(json.dumps({**report, field: value}), encoding="utf-8")
                with self.subTest(mode=mode, field=field), self.assertRaises(ValueError):
                    validated_inner_hash(self.args.output, self.args)

    def test_hash_and_inventory_rejection(self):
        verify_artifact(self.args.engine_apk, self.args.engine_sha)
        with self.assertRaises(ValueError):
            verify_artifact(self.args.engine_apk, "0"*64)
        for text in ("", "error", "List of devices attached\nemulator-5554 device\nemulator-5554 offline"):
            with patch("tool.mihomo_lifecycle_emulator.command", return_value=text), self.assertRaises(ValueError):
                emulator_inventory("adb")
        with patch("tool.mihomo_lifecycle_emulator.command", return_value="List of devices attached\nphone device\n"):
            self.assertEqual(emulator_inventory("adb"), set())

    def test_low_memory_and_existing_emulator_prevent_launch(self):
        with (patch("tool.mihomo_lifecycle_emulator.emulator_inventory", return_value=set()),
              patch("tool.mihomo_lifecycle_emulator.require_free_ports"),
              patch("tool.mihomo_lifecycle_emulator.host_memory", return_value=MIN_FREE_KIB-1),
              patch("tool.mihomo_lifecycle_emulator.subprocess.Popen") as popen,
              self.assertRaisesRegex(ValueError, "memory admission refused")):
            run(self.args)
        popen.assert_not_called()
        self.assertFalse(wrapper_path(self.args.output).exists())
        with (patch("tool.mihomo_lifecycle_emulator.emulator_inventory", return_value={"emulator-5554"}),
              patch("tool.mihomo_lifecycle_emulator.subprocess.Popen") as popen,
              self.assertRaisesRegex(ValueError, "already present")):
            run(self.args)
        popen.assert_not_called()

    def test_exact_install_marker(self):
        for raw in ("", "Success\nSuccess", "Failure", "Not Success"):
            with patch("tool.mihomo_lifecycle_emulator.command", return_value=raw), self.assertRaises(ValueError):
                install("adb", "emulator-5638", self.args.engine_apk)
        with patch("tool.mihomo_lifecycle_emulator.command", return_value="Success\n"):
            install("adb", "emulator-5638", self.args.engine_apk)

    def test_cleanup_refuses_surviving_serial(self):
        process = Mock()
        process.poll.side_effect = [None, 0]
        with (patch("tool.mihomo_lifecycle_emulator.emulator_inventory",
                    return_value={"emulator-5638"}),
              patch("tool.mihomo_lifecycle_emulator.time.monotonic", side_effect=[0, 15]),
              patch("tool.mihomo_lifecycle_emulator.command") as cmd,
              self.assertRaisesRegex(ValueError, "cleanup not confirmed")):
            stop_owned("adb", "emulator-5638", process)
        cmd.assert_called_once_with("adb", "-s", "emulator-5638", "emu", "kill", timeout=10)
        process.kill.assert_not_called()

    def test_cleanup_waits_for_delayed_adb_deregistration(self):
        process = Mock()
        process.poll.side_effect = [None, 0, 0, 0]
        with (patch("tool.mihomo_lifecycle_emulator.emulator_inventory",
                    side_effect=[{"emulator-5638"}, {"emulator-5638"}, RuntimeError("ADB unavailable"), set()]),
              patch("tool.mihomo_lifecycle_emulator.time.monotonic", side_effect=[0, 1, 2]),
              patch("tool.mihomo_lifecycle_emulator.time.sleep") as sleep,
              patch("tool.mihomo_lifecycle_emulator.command") as cmd):
            stop_owned("adb", "emulator-5638", process)
        self.assertEqual(sleep.call_count, 2)
        cmd.assert_called_once_with("adb", "-s", "emulator-5638", "emu", "kill", timeout=10)
        process.kill.assert_not_called()

    def test_cleanup_kills_only_owned_process_handle_on_timeout(self):
        process = Mock()
        process.poll.side_effect = [None, 0]
        process.wait.side_effect = [subprocess.TimeoutExpired("owned", 15), 0]
        with (patch("tool.mihomo_lifecycle_emulator.emulator_inventory", return_value=set()),
              patch("tool.mihomo_lifecycle_emulator.command") as cmd):
            stop_owned("adb", "emulator-5638", process)
        process.kill.assert_called_once_with()
        cmd.assert_not_called()

    def test_wrapper_requires_lifecycle_and_cleanup(self):
        for scenario in ("success", "install", "lifecycle", "cleanup", "probe", "invalid-report", "altered-report"):
            with self.subTest(scenario=scenario):
                self.args.output = self.root / (scenario + ".json")
                def inner(args):
                    self.assertTrue(args.guest_memory_evidence and args.exit_delta_evidence)
                    self.assertEqual(args.engine_apk_sha256, self.args.engine_sha)
                    if scenario == "lifecycle":
                        raise RuntimeError("synthetic lifecycle failure")
                    args.output.write_text(json.dumps({} if scenario == "invalid-report" else self.inner_report()), encoding="utf-8")
                def stop_inner(*_):
                    if scenario == "cleanup":
                        raise ValueError("cleanup")
                    if scenario == "altered-report":
                        self.args.output.write_text("{}", encoding="utf-8")
                with (patch("tool.mihomo_lifecycle_emulator.emulator_inventory", return_value=set()),
                      patch("tool.mihomo_lifecycle_emulator.require_free_ports"),
                      patch("tool.mihomo_lifecycle_emulator.host_memory", return_value=MIN_FREE_KIB),
                      patch("tool.mihomo_lifecycle_emulator.subprocess.Popen"),
                      patch("tool.mihomo_lifecycle_emulator.await_boot"),
                      patch("tool.mihomo_lifecycle_emulator.install",
                            side_effect=ValueError("install") if scenario == "install" else None),
                      patch("tool.mihomo_lifecycle_emulator.verify_installed_apk",
                            side_effect=ValueError("probe") if scenario == "probe" else None),
                      patch("tool.mihomo_lifecycle_emulator.lifecycle", side_effect=inner) as lifecycle,
                      patch("tool.mihomo_lifecycle_emulator.stop_owned",
                            side_effect=stop_inner) as stop):
                    if scenario == "success":
                        run(self.args)
                    else:
                        with self.assertRaises(RuntimeError):
                            run(self.args)
                    stop.assert_called_once()
                    if scenario in ("install", "probe"):
                        lifecycle.assert_not_called()
                report = json.loads(wrapper_path(self.args.output).read_text(encoding="utf-8"))
                self.assertEqual(report["status"], "accepted" if scenario == "success" else "incomplete")
                self.assertEqual(report["owned_guest_cleanup_confirmed"], scenario != "cleanup")
                self.assertEqual(report["host_free_kib_at_admission"], MIN_FREE_KIB)
                expected = hashlib.sha256(self.args.output.read_bytes()).hexdigest() if self.args.output.exists() else None
                self.assertEqual(report["inner_report_sha256"], expected)
