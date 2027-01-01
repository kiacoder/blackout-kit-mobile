import io
import unittest
from unittest.mock import patch

from tool.device_metrics import (
    parse_battery, parse_cpu, parse_memory, summarize,
    parse_package_uid, parse_uid_processes, parse_pid_cpu, parse_top_cpu, sample_uid, device_uptime_ns,
    verify_installed_apk, parse_single_process_memory, verify_package_uid, main,
)


class DeviceMetricsTest(unittest.TestCase):
    def test_memory_formats_and_missing_data(self):
        self.assertEqual(parse_memory(" TOTAL PSS: 1234 TOTAL RSS: 4567"), 1234)
        self.assertEqual(parse_memory(" TOTAL  456  123  78"), 456)
        self.assertIsNone(parse_memory("No process found"))

    def test_cpu_only_exact_app_and_child(self):
        raw = (
            "  4.5% 123/com.blackoutkit.vpn: 2% user\n"
            "  2% 456/com.blackoutkit.vpn:worker: 1% user\n"
            "  9% 789/com.blackoutkit.vpn.other: 9% user\n"
        )
        self.assertEqual(parse_cpu(raw), 6.5)
        self.assertIsNone(parse_cpu("  3% 1/system: 3% user"))

    def test_multiple_memory_sections_do_not_double_count(self):
        raw = ("  TOTAL  1234  55  66\n TOTAL PSS: 1234 TOTAL RSS: 2000\n"
               "  TOTAL  2345  55  66\n TOTAL PSS: 2345 TOTAL RSS: 3000")
        self.assertEqual(parse_memory(raw), 3579)
        self.assertEqual(parse_memory(" TOTAL  123  4\n TOTAL  234  5"), 357)

    def test_private_candidate_cpu_does_not_count_other_apps_or_native_names(self):
        raw = ("  2.5% 123/com.blackoutkit.vpn.mihomotest: 1% user\n"
               "  4% 456/com.blackoutkit.vpn.mihomotest:worker: 2% user\n"
               "  9% 789/com.blackoutkit.vpn: 8% user\n"
               "  8% 555/libmihomo.so: 7% user\n")
        self.assertEqual(parse_cpu(raw, "com.blackoutkit.vpn.mihomotest"), 6.5)
        self.assertEqual(parse_cpu(raw), 9)

    def test_cpu_includes_new_process_and_excludes_exited_process(self):
        raw = (" +0% 2237/com.blackoutkit.vpn: 0% user + 0% kernel\n"
               " -9% 123/com.blackoutkit.vpn: 9% user\n")
        self.assertEqual(parse_cpu(raw), 0.0)

    def test_battery_and_summary(self):
        self.assertEqual(parse_battery("  level: 80\n  temperature: 310\n")["level"], 80)
        self.assertIsNone(parse_battery("")["temperature"])
        self.assertEqual(summarize([{"cpu": 2}, {"cpu": None}, {"cpu": 4}], "cpu")["median"], 3)
        self.assertIsNone(summarize([{"cpu": None}], "cpu"))

    def test_uid_inventory_only_includes_exact_numeric_uid(self):
        raw = ("UID PID NAME\n10042 100 com.blackoutkit.vpn.mihomotest\n"
               "10042 101 libmihomo.so\n10043 102 other\n")
        self.assertEqual(parse_uid_processes(raw, 10042),
                         {100: "com.blackoutkit.vpn.mihomotest", 101: "libmihomo.so"})
        for invalid in ("USER PID NAME\nu0_a42 100 app", "UID PID NAME\nx 1 app",
                        "UID PID NAME\n10042 100 app\n10042 100 other"):
            with self.assertRaises(ValueError):
                parse_uid_processes(invalid, 10042)

    def test_exact_package_uid_required(self):
        pkg = "com.blackoutkit.vpn.mihomotest"
        self.assertEqual(parse_package_uid(
            f"package:{pkg}.other uid:10043\npackage:{pkg} uid:10042", pkg), 10042)
        for raw in (f"package:{pkg}.other uid:10043", f"package:{pkg} uid:1000",
                    f"package:{pkg} uid:10042\npackage:{pkg} uid:10043"):
            with self.assertRaises(ValueError):
                parse_package_uid(raw, pkg)

    def test_pid_cpu_requires_complete_process_coverage(self):
        raw = (" 3.5% 100/app: 2% user\n +1.5% 101/libmihomo.so: 1% user\n"
               " -8% 102/old: 8% user\n 9% 103/other: 9% user")
        self.assertEqual(parse_pid_cpu(raw, {100, 101}), 5.0)
        self.assertIsNone(parse_pid_cpu(raw, {100, 102}))
        self.assertIsNone(parse_pid_cpu(raw, {100, 104}))

    def test_top_window_uses_second_complete_frame_including_idle(self):
        raw = "Tasks: 2 total\nPID %CPU\n100 45.0\n101 12.0\nTasks: 2 total\nPID %CPU\n101 0.0\n100 1.5"
        self.assertEqual(parse_top_cpu(raw, {100, 101}), 1.5)
        self.assertEqual(parse_top_cpu(raw.replace("PID %CPU", "PID[%CPU"), {100, 101}), 1.5)
        for invalid in (
            raw.rsplit("\n", 1)[0], raw + "\n101 0.0",
            raw.replace("101 0.0", "102 0.0"), raw.replace("101 0.0", "101 -"),
            raw.replace("101 12.0", "101 NaN"), raw + "\nPID %CPU\n100 0.0\n101 0.0",
        ):
            self.assertIsNone(parse_top_cpu(invalid, {100, 101}))

    def test_targeted_top_command_and_stable_uid(self):
        inventory = "UID PID NAME\n10042 100 app\n10042 101 native"
        raw = "PID %CPU\n100 5.0\n101 8.0\nPID %CPU\n100 0.0\n101 0.0"
        with patch("tool.device_metrics.read", side_effect=[
            inventory, "TOTAL PSS: 100", "TOTAL PSS: 200", raw,
            inventory, "level: 75",
        ]) as reader:
            result = sample_uid("adb", "fixture", 10042, cpu_method="top-window")
        self.assertEqual(result["cpu_percent"], 0.0)
        self.assertEqual(result["pss_kib"], 300)
        reader.assert_any_call("adb", "fixture", "shell", "top", "-b", "-n", "2",
                               "-d", "2", "-p", "100,101", "-o", "PID,%CPU")

    def test_device_uptime_uses_integer_centiseconds(self):
        with patch("tool.device_metrics.read", return_value="123.45 88.99"):
            self.assertEqual(device_uptime_ns("adb", "fixture"), 123450000000)
        for raw in ("nan 0.00", "1.1 2.00", "12.34", "-1.00 2.00"):
            with patch("tool.device_metrics.read", return_value=raw):
                with self.assertRaises(ValueError):
                    device_uptime_ns("adb", "fixture")

    def test_cpu_window_bounds_are_conservative(self):
        inventory = "UID PID NAME" + chr(10) + "10042 100 app" + chr(10) + "10042 101 native"
        raw = chr(10).join(["PID %CPU", "100 0.0", "101 0.0",
                           "PID %CPU", "100 2.0", "101 3.0"])
        replies = [inventory, "TOTAL PSS: 100", "TOTAL PSS: 200",
                   "100.00 90.00", raw, "102.01 92.00", inventory, "level: 75"]
        with patch("tool.device_metrics.read", side_effect=replies):
            result = sample_uid("adb", "fixture", 10042, "top-window", True)
        self.assertEqual(result["cpu_percent"], 5.0)
        self.assertEqual(result["cpu_start_ns"], 100000000000)
        self.assertEqual(result["cpu_end_ns"], 102020000000)
        replies[5] = "100.01 90.01"
        with patch("tool.device_metrics.read", side_effect=replies):
            result = sample_uid("adb", "fixture", 10042, "top-window", True)
        self.assertIsNone(result["cpu_percent"])
        self.assertEqual(result["pss_kib"], 300)

    def test_top_window_preserves_memory_on_unavailable_cpu(self):
        inventory = "UID PID NAME" + chr(10) + "10042 100 app" + chr(10) + "10042 101 native"
        with patch("tool.device_metrics.read", side_effect=[
            inventory, "TOTAL PSS: 100", "TOTAL PSS: 200",
            OSError("fixture"), inventory, "level: 75",
        ]):
            result = sample_uid("adb", "fixture", 10042, cpu_method="top-window")
        self.assertIsNone(result["cpu_percent"])
        self.assertEqual(result["pss_kib"], 300)
        self.assertTrue(result["inventory_stable"])

    def test_top_window_does_not_cap_multicore_cpu(self):
        raw = chr(10).join(["PID %CPU", "100 0.0", "101 0.0",
                           "PID %CPU", "100 70.0", "101 50.0"])
        self.assertEqual(parse_top_cpu(raw, {100, 101}), 120.0)

    def test_uid_sample_includes_native_child_and_discards_churn(self):
        inventory = "UID PID NAME\n10042 100 app\n10042 101 libmihomo.so"
        replies = [inventory, "TOTAL PSS: 100", "TOTAL PSS: 200",
                   " 3% 100/app: 3% user\n 4% 101/libmihomo.so: 4% user",
                   inventory, "level: 75"]
        with patch("tool.device_metrics.read", side_effect=replies):
            result = sample_uid("adb", "fixture", 10042)
        self.assertEqual(result["pss_kib"], 300)
        self.assertEqual(result["cpu_percent"], 7.0)
        self.assertEqual(result["process_count"], 2)
        self.assertTrue(result["inventory_stable"])
        self.assertNotIn("libmihomo", str(result))
        replies[4] = "UID PID NAME\n10042 100 app"
        with patch("tool.device_metrics.read", side_effect=replies):
            result = sample_uid("adb", "fixture", 10042)
        self.assertIsNone(result["pss_kib"])
        self.assertIsNone(result["cpu_percent"])
        self.assertFalse(result["inventory_stable"])

    def test_uid_sample_never_sums_partial_memory(self):
        inventory = "UID PID NAME\n10042 100 app\n10042 101 native"
        with patch("tool.device_metrics.read", side_effect=[
            inventory, "TOTAL PSS: 100", "No process found", "",
            inventory, "level: 75",
        ]):
            result = sample_uid("adb", "fixture", 10042)
        self.assertIsNone(result["pss_kib"])
        self.assertIsNone(result["cpu_percent"])

    def test_installed_hash_and_single_apk_required(self):
        digest = "a" * 64
        path = "package:/data/app/~~fixture==/com.blackoutkit.vpn.mihomotest/base.apk"
        with patch("tool.device_metrics.read", side_effect=[path, digest + "  base.apk"]):
            verify_installed_apk("adb", "fixture", "private", digest)
        with patch("tool.device_metrics.read", side_effect=[path, "b" * 64 + "  base.apk"]):
            with self.assertRaises(ValueError):
                verify_installed_apk("adb", "fixture", "private", digest)
        with patch("tool.device_metrics.read", return_value=path + "\npackage:/data/app/x/split.apk"):
            with self.assertRaises(ValueError):
                verify_installed_apk("adb", "fixture", "private", digest)

    def test_single_process_memory_rejects_ambiguous_totals(self):
        self.assertEqual(parse_single_process_memory(
            "TOTAL 123 4 5\nTOTAL PSS: 123 TOTAL RSS: 456"), 123)
        for raw in ("TOTAL PSS: 123\nTOTAL PSS: 456",
                    "TOTAL 123 4 5\nTOTAL 456 4 5",
                    "TOTAL 123 4 5\nTOTAL PSS: 456",
                    "No process found"):
            self.assertIsNone(parse_single_process_memory(raw))

    def test_shared_uid_rejected_even_for_unrelated_package(self):
        pkg = "com.blackoutkit.vpn.mihomotest"
        raw = f"package:{pkg} uid:10042\npackage:unrelated uid:10042"
        with self.assertRaises(ValueError):
            parse_package_uid(raw, pkg)
        with patch("tool.device_metrics.read", return_value=raw) as reader:
            with self.assertRaises(ValueError):
                verify_package_uid("adb", "fixture", pkg)
            reader.assert_called_once_with(
                "adb", "fixture", "shell", "pm", "list", "packages", "--user", "0", "-U")

    def test_uid_sample_rejects_multiple_processes_in_one_dump(self):
        inventory = "UID PID NAME\n10042 100 app\n10042 101 native"
        with patch("tool.device_metrics.read", side_effect=[
            inventory, "TOTAL PSS: 100\nTOTAL PSS: 200", "TOTAL PSS: 300",
            "3% 100/app: 3% user\n4% 101/native: 4% user",
            inventory, "level: 75",
        ]):
            result = sample_uid("adb", "fixture", 10042)
        self.assertIsNone(result["pss_kib"])
        self.assertEqual(result["cpu_percent"], 7.0)

    def test_active_only_omits_memory_and_battery_queries(self):
        inventory = "UID PID NAME" + chr(10) + "10042 100 app" + chr(10) + "10042 101 native"
        raw = chr(10).join(["PID %CPU", "100 0.0", "101 0.0",
                           "PID %CPU", "100 2.0", "101 3.0"])
        with patch("tool.device_metrics.read",
                   side_effect=[inventory, "100.00 90.00", raw, "102.01 92.00", inventory]) as reader:
            result = sample_uid("adb", "fixture", 10042, "top-window", True, True)
        self.assertEqual(reader.call_count, 5)
        self.assertEqual(result["cpu_percent"], 5.0)
        self.assertIsNone(result["pss_kib"])
        self.assertIsNone(result["battery"])
        self.assertTrue(result["inventory_stable"])

    def test_active_only_invalid_options_fail_before_adb(self):
        for extra in ([], ["--uid-processes"], ["--uid-processes", "--capture-cpu-window", "--cpu-method", "top-window"]):
            args = ["device_metrics", "--serial", "emulator-5554", "--scenario", "connected",
                    "--active-cpu-only"] + extra
            with (patch("sys.argv", args), patch("sys.stderr", io.StringIO()),
                  patch("tool.device_metrics.read") as reader, self.assertRaises(SystemExit)):
                main()
            reader.assert_not_called()

    def test_uid_change_blocks_report_publication(self):
        args = ["device_metrics", "--serial", "emulator-5554", "--package",
                "com.blackoutkit.vpn.mihomotest", "--disposable-emulator",
                "--uid-processes", "--expected-apk-sha256", "a" * 64,
                "--scenario", "connected", "--samples", "1"]
        record = {"elapsed_monotonic_s": 1.0, "pss_kib": 100, "cpu_percent": 1.0}
        output = io.StringIO()
        with (patch("sys.argv", args),
              patch("sys.stdout", output),
              patch("tool.device_metrics.read", side_effect=["device", "1", "x86_64"]),
              patch("tool.device_metrics.verify_installed_apk") as verify,
              patch("tool.device_metrics.verify_package_uid", side_effect=[10042, 10043]),
              patch("tool.device_metrics.sample_uid", return_value=record)):
            with self.assertRaisesRegex(ValueError, "UID changed"):
                main()
            self.assertEqual(verify.call_count, 2)
        self.assertEqual(output.getvalue(), "")
