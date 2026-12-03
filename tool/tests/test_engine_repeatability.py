import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from tool.engine_repeatability import audit, mihomo_run, openvpn_run, pinned
from tool.openvpn_bulk_report import validate
from tool.tests.test_openvpn_bulk_report import evidence
from tool.tests.test_mihomo_performance_report import fixture, HASH


def openvpn_fixture():
    lines, logs = evidence()
    report = validate("\n".join(lines), "\n".join(logs))
    report.update(engine_apk_sha256=HASH, test_apk_sha256="b"*64,
                  api="37", device_abi="x86_64")
    return report


class EngineRepeatabilityTests(unittest.TestCase):
    def test_pinned_input_required(self):
        with tempfile.TemporaryDirectory() as directory:
            p = Path(directory)/"evidence"
            p.write_bytes(b"fixture")
            self.assertEqual(pinned(p, hashlib.sha256(b"fixture").hexdigest()), b"fixture")
            with self.assertRaises(ValueError):
                pinned(p, "0"*64)

    def test_openvpn_rederives_values_and_refuses_failed_or_changed_evidence(self):
        report = openvpn_fixture()
        raw = json.dumps(report).encode()
        self.assertAlmostEqual(openvpn_run(raw, HASH)["tunnel_mbps"], 33.554432)
        for key, value in (("status", "failed"), ("api", "34"), ("window_bytes", 16384),
                           ("engine_apk_sha256", "c"*64)):
            altered = report | {key: value}
            with self.assertRaises(ValueError):
                openvpn_run(json.dumps(altered).encode(), HASH)
        report["summary"]["direct"]["median_payload_mbps"] = 100
        with self.assertRaises(ValueError):
            openvpn_run(json.dumps(report).encode(), HASH)

    def test_mihomo_requires_long_accepted_evidence(self):
        lines, resources = fixture()
        resources["api"] = "37"
        long = []
        start = 10_000_000_000
        for line in lines:
            if line.startswith("MIHOMO_PERF_SAMPLE"):
                line = line.replace("MIHOMO_PERF_", "MIHOMO_LONG_").replace("1048576", "8388608")
                line += f" start_ns={start} end_ns={start+1000000000}"
                start += 2000000000
            elif line == "MIHOMO_PERF_PASS":
                line = "MIHOMO_LONG_PASS"
            elif line == "BULK_FIXTURE_PASS":
                line = "LONG_FIXTURE_PASS"
            long.append(line)
        raw = "\n".join(long).encode()
        res = json.dumps(resources).encode()
        self.assertAlmostEqual(mihomo_run(raw, res, HASH)["tunnel_mbps"], 67.108864)
        first = mihomo_run(raw, res, HASH)
        changed_resources = json.dumps(resources, indent=2).encode()
        reencoded = mihomo_run(("\r\n".join(long) + "\r\n").encode("utf-16"), changed_resources, HASH)
        self.assertNotEqual(first["input_sha256"]["log"], reencoded["input_sha256"]["log"])
        self.assertEqual(first["input_sha256"]["validated_samples"], reencoded["input_sha256"]["validated_samples"])
        with self.assertRaises(ValueError):
            audit([first, reencoded])
        with self.assertRaises(ValueError):
            mihomo_run("\n".join(lines).encode(), res, HASH)
        with self.assertRaises(ValueError):
            mihomo_run(raw, res, "c"*64)

    def test_separate_strata_and_no_duplicate_evidence(self):
        row = openvpn_run(json.dumps(openvpn_fixture()).encode(), HASH)
        changed = row | {"sampling_profile": "resources", "input_sha256": {"report": "c"*64},
                         "tunnel_mbps": 10}
        result = audit([row, changed])
        self.assertFalse(result["cross_engine_comparison_accepted"])
        self.assertEqual(len(result["strata"]), 2)
        self.assertTrue(all(not s["repeatability_established"] for s in result["strata"]))
        # Reformatting a report must not count as an independent trial.
        duplicate = openvpn_run(json.dumps(openvpn_fixture(), indent=2).encode(), HASH)
        with self.assertRaises(ValueError):
            audit([row, duplicate])
        with self.assertRaises(ValueError):
            audit([row, row])

    def test_strata_bind_known_test_apk_and_isolate_unknown(self):
        row = openvpn_run(json.dumps(openvpn_fixture()).encode(), HASH)
        def changed(i, test):
            return row | {"test_apk_sha256": test, "input_sha256": {"report": str(i)*64}}
        result = audit([changed(1, "a"*64), changed(2, "b"*64), changed(3, "a"*64)])
        self.assertEqual(sorted(s["runs"] for s in result["strata"]), [1, 2])
        self.assertTrue(all(s["exact_instrumentation_identity"] for s in result["strata"]))
        result = audit([changed(1, None), changed(2, None)])
        self.assertEqual(len(result["strata"]), 2)
        self.assertTrue(all(not s["exact_instrumentation_identity"] and s["runs"] == 1 for s in result["strata"]))
