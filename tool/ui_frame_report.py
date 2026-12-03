'''Validate the isolated profile-mode synthetic library timing report.'''
import argparse
import hashlib
import json
import math
import re
from pathlib import Path

from tool.lifecycle_performance import publish_report


def validate(data):
    if not isinstance(data, dict):
        raise ValueError("Missing frame report")
    report = data.get("blackout_library_frames")
    if not isinstance(report, dict):
        raise ValueError("Missing library timings; skipped tests are not acceptance")
    if (report.get("scope") != "profile-mode synthetic library; no VPN or production data"
            or report.get("profiles") != 2000 or report.get("search_changes") != 20
            or report.get("scroll_drags") != 12 or report.get("budget_reference_us") != 16667
            or report.get("profile_mode") is not True):
        raise ValueError("Unexpected workload inventory")
    if set(data) != {"blackout_library_frames"} or set(report) != {
            "scope", "profiles", "search_changes", "scroll_drags", "budget_reference_us",
            "profile_mode", "build", "raster", "total_span"}:
        raise ValueError("Unexpected frame report fields")
    counts = []
    for key in ("build", "raster", "total_span"):
        row = report.get(key)
        if not isinstance(row, dict) or set(row) != {
                "frames", "median_us", "p95_nearest_rank_us", "max_us", "over_60hz_reference_budget"}:
            raise ValueError("Invalid timing distribution fields")
        n = row.get("frames")
        if type(n) is not int or not 20 <= n <= 20000:
            raise ValueError("Invalid frame count")
        counts.append(n)
        median, p95, maximum = (row.get(k) for k in ("median_us", "p95_nearest_rank_us", "max_us"))
        if (any(type(v) not in (int, float) or not math.isfinite(v) for v in (median, p95, maximum))
                or not 0 <= median <= p95 <= maximum <= 180000000
                or type(p95) is not int or type(maximum) is not int):
            raise ValueError("Invalid timing distribution")
        slow = row.get("over_60hz_reference_budget")
        if (type(slow) is not int or not 0 <= slow <= n
                or (maximum <= 16667 and slow != 0)
                or (maximum > 16667 and slow == 0)
                or (p95 <= 16667 and slow > n - math.ceil(n * .95))
                or (p95 > 16667 and slow < n - math.ceil(n * .95) + 1)):
            raise ValueError("Inconsistent frame-budget counts")
    if len(set(counts)) != 1:
        raise ValueError("Distributions do not share the same frame inventory")
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--apk", type=Path, required=True)
    parser.add_argument("--expected-apk-sha256", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    digest = args.expected_apk_sha256.lower()
    if not re.fullmatch(r"[a-f0-9]{64}", digest):
        raise ValueError("Invalid expected APK identity")
    with args.apk.open("rb") as stream:
        actual = hashlib.file_digest(stream, "sha256").hexdigest()
    if actual != digest:
        raise ValueError("Profile APK identity mismatch")
    raw = args.input.read_bytes()
    report = validate(json.loads(raw))
    result = {
        "status": "validated-report-content",
        "expected_apk_sha256": digest,
        "input_sha256": hashlib.sha256(raw).hexdigest(),
        "frame_timings": report,
        "limitations": "Requires separate profile APK manifest, successful driver exit and owned-device cleanup evidence. "
                       "Emulator timings are not physical-device measurements; 60 Hz budget is a reference.",
    }
    publish_report(args.output, result)
    print("UI_FRAME_REPORT_VALIDATED")


if __name__ == "__main__":
    main()
