import unittest
from unittest.mock import patch

from tool.device_metrics import (
    parse_battery, parse_cpu, parse_memory, summarize,
    parse_package_uid, parse_uid_processes, parse_pid_cpu, sample_uid,
    verify_installed_apk,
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
