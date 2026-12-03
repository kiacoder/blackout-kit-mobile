'''Revalidate retained 8 MiB workload evidence, without ranking engines.

Reports are hash-pinned local evidence, not signed attestations. Different
resource sampling profiles and guests are deliberately not pooled.
'''
import argparse
import hashlib
import json
import re
from pathlib import Path

from tool.lifecycle_performance import publish_report
from tool.mihomo_performance_report import decode_log, summarize_run
from tool.openvpn_bulk_report import validate, summarize_resources

PAYLOAD = 8388608
WINDOW = 131072


def pinned(path, digest):
    if not re.fullmatch(r"[a-f0-9]{64}", digest):
        raise ValueError("Invalid input hash")
    if not 0 < path.stat().st_size <= 2_000_000:
        raise ValueError("Evidence size outside bounds")
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != digest:
        raise ValueError("Evidence hash mismatch")
    return raw


def sample_digest(samples):
    """Fingerprint validated numeric samples, independent of source formatting."""
    return hashlib.sha256(json.dumps(samples, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def measurement(summary, key):
    direct = summary["direct"][key]
    tunnel = summary["tunnel"][key]
    return {"direct_mbps": direct, "tunnel_mbps": tunnel,
            "tunnel_direct_ratio": tunnel / direct}


def mihomo_run(log, resources, engine_hash):
    resource_data = json.loads(resources)
    if resource_data.get("api") != "37":
        raise ValueError("Mihomo retained API mismatch")
    report = summarize_run(decode_log(log), resource_data, engine_hash, "long")
    active = report["active_cpu_percent"]
    return {
        "engine": "mihomo", "engine_apk_sha256": engine_hash,
        "test_apk_sha256": None,
        "sampling_profile": active["sampling_profile"] if active is not None else "resources",
        **measurement(report["measurements"], "median_echo_payload_mbps"),
        "active_cpu_percent_one_core": active["median"] if active else None,
        "connected_pss_kib": report["connected_pss_kib"]["median"],
        "input_sha256": {"log": hashlib.sha256(log).hexdigest(),
                         "resources": hashlib.sha256(resources).hexdigest(),
                         "validated_samples": sample_digest({mode: row["samples"] for mode, row in report["measurements"].items()})},
    }


def openvpn_run(raw, engine_hash):
    data = json.loads(raw)
    if (not re.fullmatch(r"[a-f0-9]{64}", engine_hash)
            or data.get("engine_apk_sha256") != engine_hash
            or data.get("device_abi") != "x86_64" or data.get("api") != "37"
            or data.get("window_bytes") != WINDOW
            or "status" in data
            or not re.fullmatch(r"[a-f0-9]{64}", data.get("test_apk_sha256", ""))):
        raise ValueError("OpenVPN retained identity mismatch")
    # Replay the actual retained markers instead of trusting reported medians.
    for field in ("instrumentation_evidence", "fixture_evidence"):
        if (not isinstance(data.get(field), list)
                or any(not isinstance(line, str) or "\n" in line or "\r" in line
                       for line in data[field])):
            raise ValueError("Malformed retained markers")
    report = validate("\n".join(data["instrumentation_evidence"]),
                      "\n".join(data["fixture_evidence"]))
    for key in ("samples", "summary", "idle_span", "window_bytes"):
        if report[key] != data.get(key):
            raise ValueError("OpenVPN derived measurement mismatch")
    profile = "none"
    cpu, pss = None, None
    if "resources" in data:
        prior = data["resources"]
        profile = prior.get("sampling_profile", "resources")
        if profile not in ("resources", "active-cpu-only"):
            raise ValueError("Unknown sampling profile")
        checked = summarize_resources(report, data["resource_samples"], active_only=profile == "active-cpu-only")
        # Early report predates explicit profile field.
        if "sampling_profile" not in prior:
            checked.pop("sampling_profile")
        if checked != prior:
            raise ValueError("OpenVPN resource derivation mismatch")
        cpu = checked["active_cpu_percent_one_core"]["median"]
        pss = checked["idle_pss_kib"]["median"]
    elif "resource_samples" in data:
        raise ValueError("Resource evidence missing summary")
    return {"engine": "openvpn", "engine_apk_sha256": engine_hash,
            "test_apk_sha256": data["test_apk_sha256"], "sampling_profile": profile,
            **measurement(report["summary"], "median_payload_mbps"),
            "active_cpu_percent_one_core": cpu, "connected_pss_kib": pss,
            "input_sha256": {"report": hashlib.sha256(raw).hexdigest(),
                             "validated_samples": sample_digest(report["samples"]),
                             "retained_instrumentation": hashlib.sha256(
                                 "\n".join(data["instrumentation_evidence"]).encode()).hexdigest()}}


def audit(runs):
    if not 2 <= len(runs) <= 30:
        raise ValueError("Require 2-30 independently retained runs")
    seen = set()
    groups = {}
    for index, run in enumerate(runs):
        inputs = set(run["input_sha256"].values())
        if inputs & seen:
            raise ValueError("Repeated evidence input")
        seen.update(inputs)
        test_hash = run["test_apk_sha256"]
        # Unknown instrumentation identity cannot establish an exact stratum.
        # Keep such runs separate even if other fields happen to match.
        key = (run["engine"], run["engine_apk_sha256"], run["sampling_profile"],
               test_hash or "", index if test_hash is None else -1)
        groups.setdefault(key, []).append(run)
    strata = []
    for (engine, digest, profile, test_hash, _), rows in sorted(groups.items()):
        # Only within exact engine/artifact/profile strata; no pooled median
        # and no claim that separate runs are matched conditions.
        values = [r["tunnel_mbps"] for r in rows]
        strata.append({"engine": engine, "engine_apk_sha256": digest,
                       "sampling_profile": profile, "test_apk_sha256": test_hash or None,
                       "exact_instrumentation_identity": bool(test_hash), "runs": len(rows),
                       "observed_tunnel_range_mbps": [min(values), max(values)],
                       "repeatability_established": False})
    return {"status": "revalidated-historical-observations",
            "bytes_per_direction": PAYLOAD, "window_bytes": WINDOW,
            "runs": runs, "strata": strata,
            "cross_engine_comparison_accepted": False,
            "limitations": "Different direct paths, guests and sampling overhead; "
                           "no pooling, ranking, causal speedup or repeatability acceptance. "
                           "Unknown test APK identities are isolated, not matched. "
                           "Outer cleanup and same-run input association require independent evidence."}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mihomo", nargs=5, action="append", default=[],
                        metavar=("LOG", "LOG_SHA", "RESOURCES", "RESOURCES_SHA", "ENGINE_SHA"))
    parser.add_argument("--openvpn", nargs=3, action="append", default=[],
                        metavar=("REPORT", "REPORT_SHA", "ENGINE_SHA"))
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    if args.output.exists() or not args.output.parent.is_dir():
        parser.error("Require new output path")
    runs = [mihomo_run(pinned(Path(log), lh), pinned(Path(resources), rh), engine)
            for log, lh, resources, rh, engine in args.mihomo]
    runs += [openvpn_run(pinned(Path(report), digest), engine)
             for report, digest, engine in args.openvpn]
    publish_report(args.output, audit(runs))
    print("ENGINE_HISTORICAL_OBSERVATIONS_REVALIDATED", flush=True)


if __name__ == "__main__":
    main()
