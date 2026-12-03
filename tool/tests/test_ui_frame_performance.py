import hashlib
import json
import os
import subprocess
import tempfile
import unittest
import warnings
import zipfile
from argparse import Namespace
from pathlib import Path
from unittest.mock import patch

from tool.tests.test_ui_frame_report import fixture
from tool.ui_frame_performance import PACKAGE, execute, validate_apk, package_present, run_driver


BADGING = ("package: name='com.blackoutkit.vpn.uiperflab' versionCode='2065' "
           "versionName='1.20.0-ui-perf-lab'\nnative-code: 'x86_64'\n")


class UiFramePerformanceTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.apk = self.root / "profile.apk"
        self.write_apk()
        self.output = self.root / "report.json"
        self.args = Namespace(disposable_emulator=True, serial="emulator-5554",
                              sdk=self.root, flutter_root=self.root, aapt=self.root / "aapt",
                              apk=self.apk, expected_apk_sha256=self.digest(), output=self.output)

    def write_apk(self, extra=None, duplicate=False):
        with zipfile.ZipFile(self.apk, "w") as archive:
            archive.writestr("lib/x86_64/libapp.so", b"aot")
            archive.writestr("lib/x86_64/libflutter.so", b"engine")
            if extra:
                archive.writestr(extra, b"extra")
            if duplicate:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", UserWarning)
                    archive.writestr("lib/x86_64/libapp.so", b"duplicate")

    def digest(self):
        return hashlib.sha256(self.apk.read_bytes()).hexdigest()

    def test_exact_private_package_and_abi(self):
        validate_apk(self.apk, self.digest(), BADGING)
        for bad in (BADGING.replace(".uiperflab", ""), BADGING.replace("-ui-perf-lab", ""),
                    BADGING.replace("'x86_64'", "'arm64-v8a'"), BADGING + BADGING):
            with self.assertRaises(ValueError):
                validate_apk(self.apk, self.digest(), bad)
        with self.assertRaises(ValueError):
            validate_apk(self.apk, "0"*64, BADGING)
        self.write_apk(extra="lib/arm64-v8a/libextra.so")
        with self.assertRaises(ValueError):
            validate_apk(self.apk, self.digest(), BADGING)
        self.write_apk(duplicate=True)
        with self.assertRaises(ValueError):
            validate_apk(self.apk, self.digest(), BADGING)

    def test_package_inventory_requires_valid_listing(self):
        for raw in ("", "error", "package:system\npackage:system", "package:system\nerror"):
            with patch("tool.ui_frame_performance.read", return_value=raw), self.assertRaises(ValueError):
                package_present("adb", "emulator-5554")
        with patch("tool.ui_frame_performance.read", return_value="package:android\npackage:" + PACKAGE):
            self.assertTrue(package_present("adb", "emulator-5554"))
        with patch("tool.ui_frame_performance.read", return_value="package:android"):
            self.assertFalse(package_present("adb", "emulator-5554"))

    def test_no_physical_device_or_existing_installation(self):
        self.args.serial = "physical-phone"
        with patch("tool.ui_frame_performance.command") as cmd, self.assertRaises(ValueError):
            execute(self.args)
        cmd.assert_not_called()
        self.args.serial = "emulator-5554"
        with (patch("tool.ui_frame_performance.command", return_value=BADGING) as cmd,
              patch("tool.ui_frame_performance.read", side_effect=["device", "1", "x86_64", "37"]),
              patch("tool.ui_frame_performance.package_present", return_value=True),
              self.assertRaisesRegex(ValueError, "must not be overwritten")):
            execute(self.args)
        self.assertEqual(cmd.call_count, 1)
        self.assertFalse(self.output.exists())

    def test_driver_leaves_teardown_to_verified_runner(self):
        root = self.root / "flutter"
        cache = root / "bin/cache"
        for path in (cache / "dart-sdk/bin" / ("dart.exe" if os.name == "nt" else "dart"),
                     cache / "flutter_tools.snapshot",
                     root / "packages/flutter_tools/.dart_tool/package_config.json"):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        response = self.root / "response.json"
        with patch("tool.ui_frame_performance.subprocess.run") as call:
            call.return_value.returncode = 0
            run_driver(root, self.root, self.args.serial, self.apk, response)
        argv = call.call_args.args[0]
        self.assertIn("--keep-app-running", argv)
        self.assertNotIn("--no-keep-app-running", argv)
        self.assertIn("--no-build", argv)
        self.assertIn("--no-pub", argv)
        self.assertEqual(call.call_args.kwargs["env"]["BLACKOUT_UI_FRAME_OUTPUT"], str(response))

    def test_runtime_acceptance_and_failures(self):
        for failure in ("none", "install", "driver", "report", "identity", "driver-uninstalled", "cleanup"):
            with self.subTest(failure=failure):
                self.args.output = self.root / (failure + ".json")
                installed = False
                calls = []
                identities = 0

                def fake_command(*argv, **kwargs):
                    nonlocal installed
                    calls.append(argv)
                    if "badging" in argv:
                        return BADGING
                    if "install" in argv:
                        installed = True
                        if failure == "install":
                            raise RuntimeError("synthetic install timeout")
                        return "Success\n"
                    if "uninstall" in argv:
                        if failure == "cleanup":
                            raise RuntimeError("synthetic cleanup failure")
                        installed = False
                        return "Success\n"
                    return ""

                def fake_driver(root, sdk, serial, apk, response):
                    nonlocal installed
                    if failure == "driver-uninstalled":
                        installed = False
                    if failure == "driver":
                        raise RuntimeError("synthetic driver failure")
                    response.write_text(json.dumps({} if failure == "report" else fixture()), encoding="utf-8")

                def verify(*args):
                    nonlocal identities
                    identities += 1
                    if not installed:
                        raise subprocess.CalledProcessError(1, "pm path")
                    if failure == "identity" and identities > 1:
                        raise ValueError("APK identity changed")

                with (patch("tool.ui_frame_performance.command", side_effect=fake_command),
                      patch("tool.ui_frame_performance.read", side_effect=["device", "1", "x86_64", "37"]),
                      patch("tool.ui_frame_performance.package_present", side_effect=lambda *a: installed),
                      patch("tool.ui_frame_performance.verify_installed_apk", side_effect=verify),
                      patch("tool.ui_frame_performance.verify_package_uid", return_value=10042),
                      patch("tool.ui_frame_performance.run_driver", side_effect=fake_driver)):
                    if failure == "none":
                        execute(self.args)
                    else:
                        with self.assertRaises((ValueError, RuntimeError, subprocess.SubprocessError)):
                            execute(self.args)
                failed = self.args.output.with_name(self.args.output.name + ".failed.json")
                if failure == "none":
                    report = json.loads(self.args.output.read_text(encoding="utf-8"))
                    self.assertEqual(report["status"], "accepted-synthetic-profile-workload")
                    self.assertTrue(report["cleanup_ok"])
                    self.assertFalse(failed.exists())
                else:
                    self.assertFalse(self.args.output.exists())
                    report = json.loads(failed.read_text(encoding="utf-8"))
                    self.assertEqual(report["status"], "failed")
                    self.assertEqual(report["cleanup_ok"], failure not in ("identity", "cleanup"))
                    self.assertNotIn("frame_timings", report)
                if failure in ("identity", "driver-uninstalled"):
                    self.assertFalse(any("uninstall" in call for call in calls))
                else:
                    self.assertTrue(any(call[-2:] == ("uninstall", PACKAGE) for call in calls))
