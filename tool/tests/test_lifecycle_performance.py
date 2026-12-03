import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tool.lifecycle_performance import parse_block, summary, publish_report, execute, failure_diagnostics, failure_path, parse_thread_audit, instrumentation_failure_summary, exit_reason_history, parse_guest_memory, remove_uncertain_fixture, exit_record_inventory, exit_record_delta


def fixture(cycles=3, engine="mihomo"):
    return [
        f"BLACKOUT_LIFECYCLE_SAMPLE engine={engine} cycle={i} ready_ns=1000000000 "
        "traffic_ns=2000000000 stop_ns=300000000 fd_before=30 fd_after=31 "
        "threads_before=10 threads_after=11"
        for i in range(1, cycles + 1)
    ] + ["BLACKOUT_LIFECYCLE_PASS", "INSTRUMENTATION_CODE: -1"]


class LifecyclePerformanceTest(unittest.TestCase):
    def test_exact_inventory_both_engines(self):
        for engine in ("mihomo", "openvpn"):
            rows = parse_block("\n".join(fixture(engine=engine)), engine, 3)
            self.assertEqual(len(rows), 3)
            self.assertEqual(summary(rows, "cold")["traffic_ms"]["median"], 2000)
            self.assertEqual(summary(rows, "warm")["traffic_ms"]["count"], 2)
            self.assertIsNone(summary(rows, "warm")["traffic_ms"]["p95_nearest_rank"])
            self.assertEqual(summary(rows, "warm")["fd"]["max_cycle_delta"], 1)

    def test_reject_incomplete_or_failed_cycles(self):
        lines = fixture()
        for bad in (lines[1:], lines + [lines[0]], lines + [lines[-1]], lines[:-1],
                    lines + ["INSTRUMENTATION_CODE: 0"], lines + ["INSTRUMENTATION_RESULT: shortMsg=Process crashed."],
                    [lines[1], lines[0], *lines[2:]],
                    [line.replace("traffic_ns=2000000000", "traffic_ns=500000000") for line in lines],
                    [line.replace("stop_ns=300000000", "stop_ns=30000000000") for line in lines]):
            with self.assertRaises(ValueError):
                parse_block("\n".join(bad), "mihomo", 3)
        with self.assertRaises(ValueError):
            parse_block("\n".join(lines), "openvpn", 3)

    def test_p95_requires_thirty_measured_cycles(self):
        rows = parse_block("\n".join(fixture(31)), "mihomo", 31)
        for i, row in enumerate(rows):
            row["traffic_ns"] = (i + 1) * 1000000
        self.assertEqual(summary(rows, "warm")["traffic_ms"]["p95_nearest_rank"], 30)
        self.assertIsNone(summary(rows[:30], "warm")["traffic_ms"]["p95_nearest_rank"])
        self.assertEqual(summary(rows[:30], "cold")["traffic_ms"]["p95_nearest_rank"], 29)

    def test_publication_is_exclusive_and_never_partial(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "report.json"
            publish_report(path, {"cycles": 3})
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")), {"cycles": 3})
            with self.assertRaises(FileExistsError):
                publish_report(path, {"cycles": 99})
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")), {"cycles": 3})
            bad = Path(directory) / "bad.json"
            with self.assertRaises(ValueError):
                publish_report(bad, {"invalid": float("nan")})
            self.assertFalse(bad.exists())
            self.assertEqual(list(Path(directory).iterdir()), [path])

    def test_preflight_invalid_options_do_not_touch_adb(self):
        from argparse import Namespace
        with tempfile.TemporaryDirectory() as directory:
            args = Namespace(disposable_emulator=False, serial="emulator-5554",
                             cycles=3, engine_apk_sha256="a"*64, test_apk_sha256="b"*64,
                             output=Path(directory) / "report.json")
            with patch("tool.lifecycle_performance.read") as reader, self.assertRaises(ValueError):
                execute(args)
            reader.assert_not_called()

    def test_failure_diagnostics_are_bounded_and_do_not_leak_raw_logs(self):
        line = ("MIHOMO_ANDROID_SERVICE_FAIL phase=own-uid-payloads type=PayloadFailure"
                " stage=ipv4-tcp-read category=SocketException errno=-1 cycle=7")
        fixture = "TCP_FIXTURE_PASS" + chr(10) + "FIXTURE_TCP_EOF" + chr(10) + "secret"
        result = failure_diagnostics(line, fixture, 31)
        self.assertEqual(result["failure"], line)
        self.assertEqual(result["fixture_counts"]["TCP_FIXTURE_PASS"], 1)
        self.assertEqual(result["fixture_counts"]["FIXTURE_TCP_EOF"], 1)
        self.assertNotIn("secret", json.dumps(result))
        self.assertIsNone(failure_diagnostics(line, fixture, 3)["failure"])
        self.assertIsNone(failure_diagnostics(line + chr(10) + line, fixture, 31)["failure"])
        self.assertIsNone(failure_diagnostics(line + " secret", fixture, 31)["failure"])

        self.assertIsNone(failure_diagnostics(line, None, 31)["fixture_counts"])

    def test_failed_report_path_is_distinct_and_exclusive(self):
        from argparse import Namespace
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "run.json"
            failed = failure_path(output)
            self.assertNotEqual(output, failed)
            publish_report(failed, {"status": "failed"})
            args = Namespace(disposable_emulator=True, serial="emulator-5554",
                             cycles=3, engine_apk_sha256="a"*64, test_apk_sha256="b"*64,
                             output=output)
            with patch("tool.lifecycle_performance.read") as reader, self.assertRaises(ValueError):
                execute(args)
            reader.assert_not_called()
            self.assertFalse(output.exists())
            self.assertEqual(json.loads(failed.read_text(encoding="utf-8")), {"status": "failed"})

    def test_failed_runtime_persists_diagnostics_after_cleanup(self):
        from argparse import Namespace
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "run.json"
            args = Namespace(disposable_emulator=True, serial="emulator-5554",
                             cycles=3, engine="mihomo", mode="warm", adb="adb",
                             engine_apk_sha256="a"*64, test_apk_sha256="b"*64,
                             output=output)
            failure = ("MIHOMO_ANDROID_SERVICE_FAIL phase=own-uid-payloads type=PayloadFailure"
                       " stage=ipv4-tcp-read category=SocketException errno=-1 cycle=2")
            calls = []
            def fake_command(*argv, **kwargs):
                calls.append(argv)
                if "instrument" in argv:
                    return failure + chr(10) + "INSTRUMENTATION_CODE: 0"
                if argv[:2] == ("docker", "logs"):
                    return "MIHOMO_FIXTURE_READY" + chr(10) + "TCP_FIXTURE_PASS"
                return ""
            with (patch("tool.lifecycle_performance.read", side_effect=["device", "1", "x86_64", "37", "", ""]),
                  patch("tool.lifecycle_performance.verify_installed_apk"),
                  patch("tool.lifecycle_performance.verify_package_uid", return_value=10042),
                  patch("tool.lifecycle_performance.parse_uid_processes", return_value={}),
                  patch("tool.lifecycle_performance.command", side_effect=fake_command),
                  self.assertRaisesRegex(ValueError, "instrumentation did not pass")):
                execute(args)
            report = json.loads(failure_path(output).read_text(encoding="utf-8"))
            self.assertEqual(report["status"], "failed")
            self.assertEqual(report["stage"], "instrumentation")
            self.assertTrue(report["cleanup_ok"])
            self.assertEqual(report["verified_completed_cycles"], 0)
            self.assertEqual(report["diagnostics"]["failure"], failure)
            self.assertEqual(report["diagnostics"]["fixture_counts"]["TCP_FIXTURE_PASS"], 1)
            self.assertFalse(output.exists())
            self.assertTrue(any(call[:2] == ("docker", "stop") for call in calls))
            self.assertTrue(any(call[-2:] == ("ACTIVATE_VPN", "default") for call in calls))

    def test_own_uid_diagnostics_are_fixed_numeric_and_boolean_fields(self):
        failure = ("MIHOMO_ANDROID_SERVICE_FAIL phase=own-uid-payloads type=PayloadFailure"
                   " stage=ipv4-tcp-read category=SocketException errno=-1 cycle=1")
        evidence = ("MIHOMO_OWN_UID_FAILURE_EVIDENCE protected_before=0 protected_after=1"
                    " running=true held=false vpn_active=true network_changed=false")
        raw = failure + chr(10) + evidence
        result = failure_diagnostics(raw, "FIXTURE_TCP_ACCEPTED", 31)
        self.assertEqual(result["own_uid"], {
            "protected_before": 0, "protected_after": 1, "running": True, "held": False,
            "vpn_active": True, "network_changed": False,
        })
        self.assertEqual(result["fixture_counts"]["FIXTURE_TCP_ACCEPTED"], 1)
        self.assertIsNone(failure_diagnostics(raw + chr(10) + evidence, None, 31)["own_uid"])
        self.assertIsNone(failure_diagnostics(raw + " private", None, 31)["own_uid"])
        self.assertIsNone(failure_diagnostics(raw.replace("after=1", "after=9999999999"), None, 31)["own_uid"])

    def test_thread_audit_order_and_exact_counts(self):
        rows = fixture(3, "openvpn")
        def audit(stage):
            return ("BLACKOUT_THREAD_AUDIT stage=" + stage + " total=19 vpn_worker=0 "
                    "session_executor=1 binder=5 runtime=7 main=1 other=5")
        lines = [audit("baseline"), rows[0], audit("first"), rows[1], rows[2],
                 audit("final"), audit("settled_5s"), audit("settled_30s"), *rows[3:]]
        raw = chr(10).join(lines)
        result = parse_thread_audit(raw, 3)
        self.assertEqual(result["settled_30s"]["total"], 19)
        self.assertEqual(result["final"]["vpn_worker"], 0)
        for bad in (lines[1:], lines + [audit("first")],
                    [line.replace("total=19", "total=20") for line in lines],
                    [lines[0], lines[2], lines[1], *lines[3:]]):
            with self.assertRaises(ValueError):
                parse_thread_audit(chr(10).join(bad), 3)

    def test_thread_identity_audit_counts_and_schema(self):
        rows = fixture(3, "openvpn")
        def audit(stage, retained=18, new=1, prior=18, other=1):
            return ("BLACKOUT_THREAD_AUDIT stage=" + stage + " total=19 vpn_worker=0 "
                    "session_executor=1 binder=5 runtime=7 main=1 other=5"
                    f" baseline_retained={retained} new_since_baseline={new}"
                    f" previous_retained={prior} new_other={other}")
        lines = [audit("baseline", 19, 0, 19, 0), rows[0], audit("first"),
                 rows[1], rows[2], audit("final"), audit("settled_5s"),
                 audit("settled_30s"), *rows[3:]]
        raw = chr(10).join(lines)
        result = parse_thread_audit(raw, 3, require_identity=True)
        self.assertEqual(result["final"]["new_other"], 1)
        for bad in (raw.replace("new_since_baseline=1", "new_since_baseline=2"),
                    raw.replace("previous_retained=18", "previous_retained=20"),
                    raw.replace("new_other=1", "new_other=2"),
                    raw.replace("baseline_retained=19 new_since_baseline=0 previous_retained=19 new_other=0",
                                "baseline_retained=18 new_since_baseline=1 previous_retained=19 new_other=0"),
                    raw.replace(" baseline_retained=18 new_since_baseline=1 previous_retained=18 new_other=1", "", 1)):
            with self.assertRaises(ValueError):
                parse_thread_audit(bad, 3, require_identity=True)
        legacy = chr(10).join(line.split(" baseline_retained=")[0] for line in lines)
        with self.assertRaises(ValueError):
            parse_thread_audit(legacy, 3, require_identity=True)
        self.assertNotIn("new_other", parse_thread_audit(legacy, 3)["final"])

    def test_partial_thread_snapshots_only_in_failure_diagnostics(self):
        raw = ("OPENVPN_CANDIDATE_FAIL phase=tcp type=ConnectException cycle=4"
               + chr(10) + "BLACKOUT_THREAD_AUDIT stage=baseline total=19 vpn_worker=0 "
               "session_executor=1 binder=5 runtime=7 main=1 other=5")
        result = failure_diagnostics(raw, None, 100)
        self.assertEqual(result["thread_audit_partial"]["baseline"]["total"], 19)
        self.assertNotIn("thread_audit_partial", failure_diagnostics(raw.replace("total=19", "total=20"), None, 100))
        with self.assertRaises(ValueError):
            parse_thread_audit(raw, 100)

    def test_resource_trend_excludes_initial_cycle_and_cold_processes(self):
        rows = parse_block(chr(10).join(fixture(21, "openvpn")), "openvpn", 21)
        rows[0]["threads_after"] = 100
        for row in rows[1:11]:
            row["threads_after"] = 19
        for row in rows[11:]:
            row["threads_after"] = 23
        self.assertEqual(summary(rows, "warm")["threads"]["warm_trend"],
                         {"window_cycles": 10, "first_median": 19,
                          "last_median": 23, "delta": 4})
        self.assertNotIn("warm_trend", summary(rows[:-1], "warm")["threads"])
        self.assertNotIn("warm_trend", summary(rows, "cold")["threads"])

    def test_broker_counters_only_with_valid_own_uid_failure(self):
        failure = ("MIHOMO_ANDROID_SERVICE_FAIL phase=own-uid-payloads type=PayloadFailure"
                   " stage=ipv4-tcp-read category=SocketException errno=-1 cycle=1")
        own = ("MIHOMO_OWN_UID_FAILURE_EVIDENCE protected_before=0 protected_after=0"
               " running=true held=false vpn_active=true network_changed=false")
        broker = ("MIHOMO_BROKER_FAILURE_EVIDENCE connections=1 peer_rejected=0 malformed=0"
                  " denied=1 io_failed=0 security_failed=0 accept_failed=0 success=0 running=true alive=true")
        raw = chr(10).join([failure, own, broker])
        self.assertEqual(failure_diagnostics(raw, None, 1)["broker"]["denied"], 1)
        for bad in (raw + chr(10) + broker, raw + " secret", raw.replace("denied=1", "denied=9999999999"),
                    chr(10).join([failure, broker])):
            self.assertNotIn("broker", failure_diagnostics(bad, None, 1))

    def test_native_trace_rejects_malformed_or_unbounded_counts(self):
        failure = ("MIHOMO_ANDROID_SERVICE_FAIL phase=own-uid-payloads type=PayloadFailure"
                   " stage=ipv4-tcp-read category=SocketException errno=-1 cycle=1")
        own = ("MIHOMO_OWN_UID_FAILURE_EVIDENCE protected_before=0 protected_after=0"
               " running=true held=false vpn_active=true network_changed=false")
        trace = ("MIHOMO_HOOK_TRACE_EVIDENCE events=4 capped=false entered=1 control=1 dial_failed=1"
                 " unix_connected=0 transport_failed=0 write_failed=0 sent=0 ack_failed=0"
                 " acknowledged=0 control_failed=0")
        raw = chr(10).join([failure, own, trace])
        self.assertEqual(failure_diagnostics(raw, None, 1)["hook_trace"]["dial_failed"], 1)
        for bad in (raw + " secret", raw + chr(10) + trace, raw.replace("events=4", "events=5"),
                    raw.replace("capped=false", "capped=true"), chr(10).join([failure, trace])):
            self.assertNotIn("hook_trace", failure_diagnostics(bad, None, 1))

    def test_instrumentation_failure_categories_are_sanitized(self):
        for raw, code, kind in (
            ("INSTRUMENTATION_RESULT: shortMsg=Process crashed.\nINSTRUMENTATION_CODE: 0", 0, "process-crashed"),
            ("INSTRUMENTATION_ABORTED: private text", "missing", "instrumentation-aborted"),
            ("INSTRUMENTATION_RESULT: shortMsg=secret.example", "missing", "instrumentation-error"),
            ("INSTRUMENTATION_CODE: 0\nINSTRUMENTATION_CODE: -1", "multiple", "unclassified"),
            ("INSTRUMENTATION_CODE: private", "invalid", "unclassified"),
            ("arbitrary output", "missing", "unclassified"),
        ):
            result = instrumentation_failure_summary(raw)
            self.assertEqual(result, {"code": code, "kind": kind, "pass_markers": 0})

    def test_exit_history_bounded_without_raw_details(self):
        raw = ("pid=123 reason=3 (LOW_MEMORY) description=private\n"
               "pid=456 reason=6 (ANR) description=secret\n"
               "reason=10 (USER REQUESTED)\nreason=2 (SIGNALED)")
        self.assertEqual(exit_reason_history(raw), [
            {"reason": 3, "label": "LOW_MEMORY"}, {"reason": 6, "label": "ANR"},
            {"reason": 10, "label": "USER REQUESTED"},
        ])
        self.assertEqual(exit_reason_history("reason=3 (private.address)"), [])

    def test_failed_cold_series_retains_validated_prefix_without_acceptance(self):
        from argparse import Namespace
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "run.json"
            args = Namespace(disposable_emulator=True, serial="emulator-5554",
                             cycles=3, engine="mihomo", mode="cold", adb="adb",
                             engine_apk_sha256="a"*64, test_apk_sha256="b"*64, output=output,
                             guest_memory_evidence=True)
            attempts = 0
            def fake_command(*argv, **kwargs):
                nonlocal attempts
                if "instrument" in argv:
                    attempts += 1
                    if attempts == 1:
                        return chr(10).join(fixture(1))
                    return "INSTRUMENTATION_RESULT: shortMsg=Process crashed.\nINSTRUMENTATION_CODE: 0"
                if "/proc/meminfo" in argv:
                    if attempts == 1:
                        raise RuntimeError("memory observation unavailable")
                    return "MemTotal: 6000000 kB\nMemAvailable: 100000 kB\nSwapTotal: 1000 kB\nSwapFree: 0 kB"
                if "exit-info" in argv:
                    return "reason=3 (LOW_MEMORY) description=private"
                if argv[:2] == ("docker", "logs"):
                    return "MIHOMO_FIXTURE_READY"
                return ""
            with (patch("tool.lifecycle_performance.read", side_effect=["device", "1", "x86_64", "37", "", "", "", ""]),
                  patch("tool.lifecycle_performance.verify_installed_apk"),
                  patch("tool.lifecycle_performance.verify_package_uid", return_value=10042),
                  patch("tool.lifecycle_performance.parse_uid_processes", return_value={}),
                  patch("tool.lifecycle_performance.command", side_effect=fake_command),
                  self.assertRaisesRegex(ValueError, "instrumentation did not pass")):
                execute(args)
            report = json.loads(failure_path(output).read_text(encoding="utf-8"))
            self.assertFalse(output.exists())
            self.assertEqual(report["verified_completed_cycles"], 1)
            self.assertEqual(len(report["completed_batch_samples"]), 1)
            self.assertEqual(len(report["completed_batch_output_sha256"]), 1)
            self.assertNotIn("summary", report)
            self.assertEqual(report["diagnostics"]["instrumentation"]["kind"], "process-crashed")
            self.assertEqual(report["diagnostics"]["exit_reason_history"], [{"reason": 3, "label": "LOW_MEMORY"}])

            self.assertEqual(len(report["guest_memory_samples"]), 2)
            self.assertEqual(report["guest_memory_samples"][0]["before"]["MemAvailable_kib"], 100000)
            self.assertEqual(report["guest_memory_samples"][1], {"completed_cycles": 1, "before": None})
            self.assertEqual(report["diagnostics"]["guest_memory_at_failure"]["SwapFree_kib"], 0)

    def test_guest_memory_requires_exact_consistent_fields(self):
        raw = "MemTotal: 6000000 kB\nMemAvailable: 100000 kB\nSwapTotal: 1000 kB\nSwapFree: 0 kB"
        self.assertEqual(parse_guest_memory(raw)["MemAvailable_kib"], 100000)
        self.assertEqual(parse_guest_memory(raw)["SwapFree_kib"], 0)
        for bad in (raw + "\nMemTotal: 1 kB", raw.replace("100000 kB", "7000000 kB"),
                    raw.replace("SwapFree: 0", "SwapFree: 1001"), raw.replace(" kB", " MB"),
                    raw.replace("MemAvailable", "Unknown"), raw.replace("6000000", "0")):
            with self.assertRaises(ValueError):
                parse_guest_memory(bad)

    def test_uncertain_fixture_cleanup_is_exact_and_bounded(self):
        from unittest.mock import Mock
        name = "blackout-lifecycle-" + "a"*32
        container = "b"*64
        command = Mock(side_effect=[container + "\n", "", ""])
        remove_uncertain_fixture(command, name)
        first = command.call_args_list[0].args
        self.assertIn("name=^/" + name + "$", first)
        self.assertIn("label=blackout.lab.owner=" + name, first)
        self.assertEqual(command.call_args_list[1].args, ("docker", "rm", "-f", container))
        command = Mock(side_effect=["", ""])
        remove_uncertain_fixture(command, name)
        self.assertEqual(command.call_count, 2)
        for invalid in (container + "\n" + "c"*64, "malformed-id"):
            command = Mock(return_value=invalid)
            with self.assertRaises(ValueError):
                remove_uncertain_fixture(command, name)
            self.assertEqual(command.call_count, 1)
        command = Mock(side_effect=[container, "", container])
        with self.assertRaises(ValueError):
            remove_uncertain_fixture(command, name)
        command = Mock()
        with self.assertRaises(ValueError):
            remove_uncertain_fixture(command, "unrelated-container")
        command.assert_not_called()

    def test_launch_timeout_reconciles_owned_fixture_and_preserves_failure(self):
        from argparse import Namespace
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "run.json"
            args = Namespace(disposable_emulator=True, serial="emulator-5554",
                             cycles=3, engine="mihomo", mode="cold", adb="adb",
                             engine_apk_sha256="a"*64, test_apk_sha256="b"*64, output=output,
                             guest_memory_evidence=True)
            calls = []
            owned = "c"*64
            def fake_command(*argv, **kwargs):
                calls.append(argv)
                if argv[:2] == ("docker", "run"):
                    self.assertIn("--label", argv)
                    raise RuntimeError("synthetic start deadline")
                if argv[:2] == ("docker", "ps"):
                    return "" if ("docker", "rm", "-f", owned) in calls else owned
                if "/proc/meminfo" in argv:
                    return "MemTotal: 6000000 kB\nMemAvailable: 100000 kB\nSwapTotal: 1000 kB\nSwapFree: 0 kB"
                return ""
            with (patch("tool.lifecycle_performance.read", side_effect=["device", "1", "x86_64", "37", "", ""]),
                  patch("tool.lifecycle_performance.verify_installed_apk"),
                  patch("tool.lifecycle_performance.verify_package_uid", return_value=10042),
                  patch("tool.lifecycle_performance.parse_uid_processes", return_value={}),
                  patch("tool.lifecycle_performance.command", side_effect=fake_command),
                  self.assertRaisesRegex(RuntimeError, "synthetic start deadline")):
                execute(args)
            report = json.loads(failure_path(output).read_text(encoding="utf-8"))
            self.assertTrue(report["cleanup_ok"])
            self.assertFalse(output.exists())
            self.assertEqual(report["guest_memory_samples"], [])
            self.assertEqual(report["diagnostics"]["guest_memory_at_failure"]["MemAvailable_kib"], 100000)
            self.assertIn(("docker", "rm", "-f", owned), calls)
            self.assertFalse(any("instrument" in call for call in calls))

    def test_exit_delta_requires_shared_unchanged_records(self):
        package = "com.blackoutkit.vpn.mihomotest"
        old = f"timestamp=2026-12-03 15:00:00.001 pid=123 process={package} reason=10 (USER REQUESTED) description=private"
        new = f"timestamp=2026-12-03 15:00:01.001 pid=124 process={package} reason=3 (LOW_MEMORY) description=secret"
        secondary = f"timestamp=2026-12-03 15:00:02.001 pid=125 process={package}:worker reason=6 (ANR)"
        before = exit_record_inventory(old, package)
        after = exit_record_inventory(chr(10).join([secondary, new, old]), package)
        delta = exit_record_delta(before, after)
        self.assertEqual(delta["new_records_count"], 2)
        self.assertEqual(delta["new_records"], [
            {"reason": 6, "process_scope": "secondary"},
            {"reason": 3, "process_scope": "main"},
        ])
        self.assertEqual(delta["shared_records"], 1)
        self.assertNotIn(package, json.dumps(delta))
        self.assertNotIn("timestamp", json.dumps(delta))
        self.assertNotIn("description", json.dumps(delta))
        for bad in ("", "reason=3 (LOW_MEMORY)", old + chr(10) + old,
                    old.replace("pid=123", "pid=zero"), old.replace(package, "unrelated"),
                    old.replace("timestamp=", "date=")):
            self.assertIsNone(exit_record_inventory(bad, package))
        self.assertIsNone(exit_record_delta(before, exit_record_inventory(new, package)))
        self.assertIsNone(exit_record_delta(before, exit_record_inventory(old.replace("10 (USER REQUESTED)", "3 (LOW_MEMORY)"), package)))
        self.assertEqual(exit_record_delta(before, before)["new_records_count"], 0)

    def test_exit_delta_opt_in_records_new_exit_on_failed_cold_batch(self):
        from argparse import Namespace
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "run.json"
            args = Namespace(disposable_emulator=True, serial="emulator-5554",
                             cycles=1, engine="mihomo", mode="cold", adb="adb",
                             engine_apk_sha256="a"*64, test_apk_sha256="b"*64, output=output,
                             exit_delta_evidence=True)
            package = "com.blackoutkit.vpn.mihomotest"
            old = f"timestamp=2026-12-03 15:00:00.001 pid=123 process={package} reason=10 (USER REQUESTED)"
            new = f"timestamp=2026-12-03 15:00:01.001 pid=124 process={package} reason=3 (LOW_MEMORY)"
            invoked = False

            def fake_command(*argv, **kwargs):
                nonlocal invoked
                if "instrument" in argv:
                    invoked = True
                    return "INSTRUMENTATION_RESULT: shortMsg=Process crashed.\nINSTRUMENTATION_CODE: 0"
                if "exit-info" in argv:
                    return new + chr(10) + old if invoked else old
                if argv[:2] == ("docker", "logs"):
                    return "MIHOMO_FIXTURE_READY"
                return ""

            with (patch("tool.lifecycle_performance.read", side_effect=["device", "1", "x86_64", "37", "", "", ""]),
                  patch("tool.lifecycle_performance.verify_installed_apk"),
                  patch("tool.lifecycle_performance.verify_package_uid", return_value=10042),
                  patch("tool.lifecycle_performance.parse_uid_processes", return_value={}),
                  patch("tool.lifecycle_performance.command", side_effect=fake_command),
                  self.assertRaisesRegex(ValueError, "instrumentation did not pass")):
                execute(args)
            self.assertFalse(output.exists())
            report = json.loads(failure_path(output).read_text(encoding="utf-8"))
            self.assertEqual(report["diagnostics"]["exit_record_delta"]["new_records"],
                             [{"reason": 3, "process_scope": "main"}])
            self.assertTrue(report["cleanup_ok"])
