import codecs
import copy
import unittest

from tool.mihomo_performance_report import PROTOCOLS, active_cpu_summary, decode_log, summarize_run

HASH = "a" * 64


def fixture():
    lines = []
    for mode in ("direct", "tunnel"):
        lines += [f"MIHOMO_PERF_SAMPLE mode={mode} bytes=1048576 "
                  "connect_ns=100000000 echo_ns=1000000000"] * 3
        lines += ["MIHOMO_PERF_PASS", "INSTRUMENTATION_CODE: -1"]
        if mode == "direct":
            lines += ["MIHOMO_ANDROID_PROBE_PASS", "INSTRUMENTATION_CODE: -1"]
    lines += ["MIHOMO_ANDROID_SERVICE_PASS", "INSTRUMENTATION_CODE: -1"]
    lines += ["BULK_FIXTURE_PASS"] * 6
    for protocol in PROTOCOLS:
        lines += [f"{protocol}_FIXTURE_PASS"] * 2
    lines += ["MIHOMO_CONNECTED_PSS_PASS", "MIHOMO_ANDROID_ACCEPTANCE_PASS"]
    resources = {
        "installed_apk_sha256": HASH, "scenario": "connected",
        "package": "com.blackoutkit.vpn.mihomotest", "device_abi": "x86_64",
        "scope": "visible user-0 app UID processes; stable inventory required",
        "samples": [{"inventory_stable": True, "process_count": 2,
                     "pss_kib": value, "cpu_percent": 1.5}
                    for value in (100, 120, 110)],
    }
    return lines, resources


class MihomoPerformanceReportTests(unittest.TestCase):
    def test_windows_and_modern_log_encodings(self):
        lines, resources = fixture()
        log = chr(10).join(lines)
        for data in (log.encode("utf-8"),
                     codecs.BOM_UTF8 + log.encode("utf-8"),
                     codecs.BOM_UTF16_LE + log.encode("utf-16-le"),
                     codecs.BOM_UTF16_BE + log.encode("utf-16-be")):
            self.assertEqual(decode_log(data), log)
            self.assertEqual(summarize_run(decode_log(data), resources, HASH)
                             ["connected_pss_kib"]["median"], 110)
        with self.assertRaises(UnicodeError):
            decode_log(bytes([255]))

    def test_exact_accepted_inventory(self):
        lines, resources = fixture()
        result = summarize_run("\n".join(lines), resources, HASH)
        self.assertAlmostEqual(result["measurements"]["direct"]["median_echo_payload_mbps"], 8.388608)
        self.assertEqual(result["connected_pss_kib"]["median"], 110)
        self.assertEqual(result["connected_cpu_percent"]["median"], 1.5)

    def test_pipelined_evidence_is_separate_from_sequential(self):
        lines, resources = fixture()
        pipe = [line.replace("MIHOMO_PERF_", "MIHOMO_PIPE_") for line in lines]
        report = summarize_run(chr(10).join(pipe), resources, HASH, "pipelined")
        self.assertEqual(report["window_bytes"], 131072)
        self.assertEqual(report["workload"], "pipelined")
        for invalid, workload in (
            (pipe, "sequential"), (lines, "pipelined"),
            ([lines[0]] + pipe[1:], "pipelined"),
            (pipe + ["MIHOMO_PERF_PASS"], "pipelined"),
        ):
            with self.assertRaises(ValueError):
                summarize_run(chr(10).join(invalid), resources, HASH, workload)

    def test_long_workload_has_distinct_bytes_markers_and_time_bounds(self):
        lines, resources = fixture()
        long_lines = []
        start = 10000000000
        for line in lines:
            if line.startswith("MIHOMO_PERF_SAMPLE"):
                line = line.replace("MIHOMO_PERF_", "MIHOMO_LONG_").replace("1048576", "8388608")
                line += f" start_ns={start} end_ns={start + 1000000000}"
                start += 2000000000
            elif line == "MIHOMO_PERF_PASS":
                line = "MIHOMO_LONG_PASS"
            elif line == "BULK_FIXTURE_PASS":
                line = "LONG_FIXTURE_PASS"
            long_lines.append(line)
        result = summarize_run(chr(10).join(long_lines), resources, HASH, "long")
        self.assertEqual(result["workload_bytes_per_direction"], 8388608)
        self.assertAlmostEqual(result["measurements"]["direct"]["median_echo_payload_mbps"], 67.108864)
        for invalid in (
            long_lines + ["BULK_FIXTURE_PASS"],
            [line.replace("end_ns=11000000000", "end_ns=11000000001") for line in long_lines],
            [line.replace("bytes=8388608", "bytes=1048576") for line in long_lines],
            [line.replace("start_ns=12000000000 end_ns=13000000000",
                          "start_ns=10500000000 end_ns=11500000000") for line in long_lines],
        ):
            with self.assertRaises(ValueError):
                summarize_run(chr(10).join(invalid), resources, HASH, "long")

    def test_active_cpu_requires_full_overlapping_windows(self):
        _, resources = fixture()
        resources.update(cpu_method="top-window", cpu_window_seconds=2,
                         cpu_clock="device-boottime-conservative")
        second = 1000000000
        resources["samples"] = [
            {"cpu_start_ns": start * second, "cpu_end_ns": (start + 2) * second,
             "cpu_percent": value, "inventory_stable": True, "process_count": 2}
            for start, value in ((8, 99), (12, 3), (16, 5), (21, 7), (26, 99), (32, 99))
        ]
        intervals = [{"start_ns": 10 * second, "end_ns": 24 * second}]
        result = active_cpu_summary(resources, HASH, intervals)
        self.assertEqual(result["samples"], 3)
        self.assertEqual(result["median"], 5)
        resources["samples"][2]["inventory_stable"] = False
        self.assertIsNone(active_cpu_summary(resources, HASH, intervals)["median"])
        resources["samples"][1]["cpu_start_ns"] = 10 * second
        self.assertEqual(active_cpu_summary(resources, HASH, intervals)["samples"], 2)
        for key, value in (("cpu_clock", "host"), ("installed_apk_sha256", "b"*64)):
            invalid = copy.deepcopy(resources)
            invalid[key] = value
            with self.assertRaises(ValueError):
                active_cpu_summary(invalid, HASH, intervals)
        invalid = copy.deepcopy(resources)
        invalid["samples"][1]["cpu_start_ns"] = 7 * second
        with self.assertRaises(ValueError):
            active_cpu_summary(invalid, HASH, intervals)

    def test_dense_active_profile_requires_exact_inventory(self):
        _, resources = fixture()
        resources.update(cpu_method="top-window", cpu_window_seconds=2,
                         cpu_clock="device-boottime-conservative", sampling_profile="active-cpu-only")
        second = 1000000000
        resources["samples"] = [
            {"cpu_start_ns": start * second, "cpu_end_ns": (start + 2) * second,
             "cpu_percent": start, "inventory_stable": True, "process_count": 2,
             "pss_kib": None, "battery": None}
            for start in range(1, 25, 2)
        ]
        intervals = [{"start_ns": 5 * second, "end_ns": 13 * second}]
        result = active_cpu_summary(resources, HASH, intervals)
        self.assertEqual(result["values"], [5, 7, 9, 11])
        self.assertEqual(result["median"], 8)
        invalid = copy.deepcopy(resources)
        invalid["samples"].pop()
        with self.assertRaises(ValueError):
            active_cpu_summary(invalid, HASH, intervals)
        invalid = copy.deepcopy(resources)
        invalid["samples"][0]["pss_kib"] = 100
        with self.assertRaises(ValueError):
            active_cpu_summary(invalid, HASH, intervals)

    def test_explicit_cpu_window_metadata(self):
        lines, resources = fixture()
        resources.update(cpu_method="top-window", cpu_window_seconds=2)
        result = summarize_run(chr(10).join(lines), resources, HASH)
        self.assertEqual(result["connected_cpu_percent"]["method"], "top-window")
        self.assertEqual(result["connected_cpu_percent"]["window_seconds"], 2)
        for invalid in (None, 1, True, "2"):
            resources["cpu_window_seconds"] = invalid
            with self.assertRaises(ValueError):
                summarize_run(chr(10).join(lines), resources, HASH)

    def test_missing_cpu_is_unknown(self):
        lines, resources = fixture()
        resources["samples"][0]["cpu_percent"] = None
        result = summarize_run("\n".join(lines), resources, HASH)
        self.assertIsNone(result["connected_cpu_percent"]["median"])

    def test_reject_incomplete_failed_or_duplicate_logs(self):
        lines, resources = fixture()
        for invalid in (
            lines[:-1], lines + ["MIHOMO_ANDROID_ACCEPTANCE_PASS"],
            lines + ["INSTRUMENTATION_CODE: 0"],
            lines + ["INSTRUMENTATION_RESULT: shortMsg=Process crashed."],
            lines + ["Cleanup incomplete: fixture"],
            lines + ["BULK_FIXTURE_MISMATCH"],
            lines[1:], lines + [lines[0]],
            lines[3:5] + lines[:3] + lines[5:],
            [line for line in lines if line != "TCP6_FIXTURE_PASS"],
        ):
            with self.subTest(invalid=invalid[-1]), self.assertRaises(ValueError):
                summarize_run("\n".join(invalid), resources, HASH)

    def test_reject_wrong_identity_and_partial_memory(self):
        lines, resources = fixture()
        for key, value in (("installed_apk_sha256", "b" * 64), ("scenario", "idle"),
                           ("device_abi", "arm64-v8a")):
            invalid = copy.deepcopy(resources)
            invalid[key] = value
            with self.assertRaises(ValueError):
                summarize_run("\n".join(lines), invalid, HASH)
        for key, value in (("inventory_stable", False), ("process_count", 1),
                           ("pss_kib", None), ("cpu_percent", float("nan"))):
            invalid = copy.deepcopy(resources)
            invalid["samples"][0][key] = value
            with self.assertRaises(ValueError):
                summarize_run("\n".join(lines), invalid, HASH)
