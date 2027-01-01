import json
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path
from unittest.mock import patch

from tool.physical_battery_trial import (
    parse_battery_trial, parse_thermal_status, summarize, execute, observation,
)

BATTERY = (
    "AC powered: false\nUSB powered: false\nWireless powered: false\n"
    "Dock powered: false\npresent: true\nstatus: 3\nlevel: 80\n"
    "scale: 100\ntemperature: 310\nCharge counter: 4000000\n"
)


def row(index):
    start = index * 60_000_000_000
    return {"start_ns": start, "end_ns": start + 1_000_000_000,
            "level_percent": 80 - index//10, "battery_temperature_deci_c": 310,
            "charge_counter_uah": 4000000 - index*1000, "thermal_status": 0}


class PhysicalBatteryTrialTests(unittest.TestCase):
    def test_exact_discharge_and_unsupported_counter(self):
        self.assertEqual(parse_battery_trial(BATTERY), {
            "level_percent": 80, "battery_temperature_deci_c": 310,
            "charge_counter_uah": 4000000,
        })
        for counter in ("0", "-1", "9999999999"):
            self.assertIsNone(parse_battery_trial(
                BATTERY.replace("4000000", counter))["charge_counter_uah"])
        self.assertIsNone(parse_battery_trial(
            BATTERY.replace("Charge counter: 4000000\n", ""))["charge_counter_uah"])

    def test_rejects_power_override_and_invalid_battery(self):
        for bad in (BATTERY.replace("AC powered: false", "AC powered: true"),
                    BATTERY.replace("USB powered: false", "USB powered: true"),
                    BATTERY.replace("Wireless powered: false", "Wireless powered: true"),
                    BATTERY.replace("Dock powered: false", "Dock powered: true"),
                    BATTERY.replace("status: 3", "status: 2"),
                    BATTERY.replace("present: true", "present: false"),
                    BATTERY.replace("level: 80", "level: 101"),
                    BATTERY.replace("scale: 100", "scale: 1"),
                    BATTERY.replace("temperature: 310", "temperature: 9999"),
                    BATTERY + "level: 80\n", BATTERY + "UPDATES STOPPED\n",
                    BATTERY.replace("AC powered: false\n", "")):
            with self.assertRaises(ValueError):
                parse_battery_trial(bad)

    def test_thermal_status_is_optional_but_override_rejected(self):
        self.assertEqual(parse_thermal_status("Thermal Status: 2\n"), 2)
        for raw in ("", "Thermal Status: 9", "Thermal Status: 0\nThermal Status: 1"):
            self.assertIsNone(parse_thermal_status(raw))
        with self.assertRaises(ValueError):
            parse_thermal_status("IsStatusOverride: true\nThermal Status: 0")

    def test_timing_and_counter_reset(self):
        rows = [row(i) for i in range(31)]
        self.assertEqual(summarize(rows)["charge_counter_delta_uah"], 30000)
        self.assertEqual(summarize(rows)["elapsed_seconds"], 1800)
        rows[10]["charge_counter_uah"] = 4000000
        self.assertIsNone(summarize(rows)["charge_counter_delta_uah"])
        rows[10]["thermal_status"] = None
        self.assertIsNone(summarize(rows)["thermal_status_max"])
        rows[10]["start_ns"] = rows[9]["start_ns"]
        with self.assertRaises(ValueError):
            summarize(rows)
        with self.assertRaises(ValueError):
            summarize(rows[:30])

    def test_observation_rejects_slow_dump(self):
        with (patch("tool.physical_battery_trial.device_uptime_ns", side_effect=[0, 30_000_000_000]),
              patch("tool.physical_battery_trial.command", side_effect=[BATTERY, "Thermal Status: 0"]),
              self.assertRaises(ValueError)):
            observation("adb", "fixture")

    def test_authorization_and_emulator_rejection(self):
        with tempfile.TemporaryDirectory() as directory:
            args = Namespace(authorized_physical_device=False, serial="fixture",
                             package="com.blackoutkit.vpn", expected_apk_sha256="a"*64,
                             adb="adb", output=Path(directory)/"report.json", scenario="connected-idle")
            with patch("tool.physical_battery_trial.command") as cmd, self.assertRaises(ValueError):
                execute(args)
            cmd.assert_not_called()
            args.authorized_physical_device = True
            with (patch("tool.physical_battery_trial.command", side_effect=["device", "1"]),
                  self.assertRaises(ValueError)):
                execute(args)

    def test_complete_run_and_safety_or_identity_failure(self):
        for failure in ("none", "thermal", "identity", "power"):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as directory:
                args = Namespace(authorized_physical_device=True, serial="fixture",
                                 package="com.blackoutkit.vpn", expected_apk_sha256="a"*64,
                                 adb="adb", output=Path(directory)/"report.json", scenario="connected-idle")
                observations = [row(i) for i in range(31)]
                if failure == "thermal":
                    observations[2]["thermal_status"] = 3
                if failure == "power":
                    observations[2] = ValueError("external power")
                with (patch("tool.physical_battery_trial.command",
                            side_effect=["device", "", "0", "arm64-v8a", "34"]) as cmd,
                      patch("tool.physical_battery_trial.verify_installed_apk"),
                      patch("tool.physical_battery_trial.verify_package_uid",
                            side_effect=[10042, 10043 if failure == "identity" else 10042]),
                      patch("tool.physical_battery_trial.observation", side_effect=observations),
                      patch("tool.physical_battery_trial.time.monotonic", return_value=0),
                      patch("tool.physical_battery_trial.time.sleep")):
                    if failure == "none":
                        execute(args)
                    else:
                        with self.assertRaises(RuntimeError):
                            execute(args)
                self.assertEqual(cmd.call_count, 5)
                if failure == "none":
                    report = json.loads(args.output.read_text(encoding="utf-8"))
                    self.assertEqual(report["status"], "completed-operator-labelled-observation")
                    self.assertEqual(report["summary"]["charge_counter_delta_uah"], 30000)
                else:
                    self.assertFalse(args.output.exists())
                    report = json.loads(args.output.with_name("report.json.failed.json").read_text(encoding="utf-8"))
                    self.assertEqual(report["status"], "incomplete")
                    self.assertNotIn("summary", report)
                    if failure == "thermal":
                        self.assertEqual(report["stage"], "safety-stop")
                self.assertNotIn("serial", report)

    def test_preflight_sanitizes_identity_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            args = Namespace(authorized_physical_device=True, serial="fixture",
                             package="com.blackoutkit.vpn", expected_apk_sha256="a"*64,
                             adb="adb", output=Path(directory)/"report.json", scenario="connected-idle")
            with (patch("tool.physical_battery_trial.command",
                        side_effect=["device", "", "0", "arm64-v8a", "34"]),
                  patch("tool.physical_battery_trial.verify_installed_apk",
                        side_effect=OSError("private serial and local path")),
                  self.assertRaisesRegex(ValueError, "^Physical battery APK or UID admission failed$")):
                execute(args)
            self.assertFalse(args.output.exists())

    def test_missing_thermal_service_does_not_invent_zero(self):
        with (patch("tool.physical_battery_trial.device_uptime_ns", side_effect=[0, 1_000_000_000]),
              patch("tool.physical_battery_trial.command", side_effect=[BATTERY, RuntimeError("unavailable")])):
            result = observation("adb", "fixture")
        self.assertIsNone(result["thermal_status"])
        self.assertEqual(result["charge_counter_uah"], 4000000)
