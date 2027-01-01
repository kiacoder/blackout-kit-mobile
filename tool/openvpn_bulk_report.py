'''Validate the fixed 8 MiB OpenVPN direct/tunnel synthetic benchmark.'''
import math
import re
import statistics

SAMPLE = re.compile(
    r"OPENVPN_BULK_SAMPLE mode=(direct|tunnel) bytes=8388608"
    r" connect_ns=([1-9][0-9]{0,13}) echo_ns=([1-9][0-9]{0,13})"
    r"(?: start_ns=([1-9][0-9]{0,17}) end_ns=([1-9][0-9]{0,17}))?"
)


def validate(raw, fixture):
    lines = [line.strip() for line in raw.splitlines()]
    codes = [line for line in lines if line.startswith("INSTRUMENTATION_CODE:")]
    if (codes != ["INSTRUMENTATION_CODE: -1"] or lines.count("OPENVPN_BULK_PASS") != 1
            or any("shortMsg=" in line or "INSTRUMENTATION_FAILED" in line
                   or "INSTRUMENTATION_ABORTED" in line or line.startswith("OPENVPN_CANDIDATE_FAIL")
                   for line in lines)):
        raise ValueError("OpenVPN bulk instrumentation failed")
    marker = lines.index("OPENVPN_BULK_PASS")
    if marker >= lines.index(codes[0]):
        raise ValueError("OpenVPN bulk success marker out of order")
    rows = []
    for index, line in enumerate(lines):
        if not line.startswith("OPENVPN_BULK_SAMPLE"):
            continue
        match = SAMPLE.fullmatch(line)
        if (not match or len(rows) >= 6 or index >= marker
                or match[1] != ("direct" if len(rows) < 3 else "tunnel")):
            raise ValueError("OpenVPN bulk inventory invalid")
        connect, echo = map(int, match.groups()[1:3])
        if not 0 < connect <= 10000000000 or not 0 < echo < 45000000000:
            raise ValueError("OpenVPN bulk timing outside bounds")
        row = {"mode": match[1], "bytes": 8388608, "connect_ns": connect, "echo_ns": echo}
        if match[4] is not None:
            start, end = int(match[4]), int(match[5])
            if end - start != echo or (rows and start < rows[-1].get("end_ns", 0)):
                raise ValueError("Invalid bulk clock bounds")
            row.update(start_ns=start, end_ns=end)
        rows.append(row)
    if len(rows) != 6:
        raise ValueError("Incomplete OpenVPN bulk inventory")
    fixture_lines = fixture.splitlines()
    markers = [line for line in fixture_lines if line.startswith("OPENVPN_BULK_FIXTURE_")]
    if markers != (["OPENVPN_BULK_FIXTURE_READY"] + ["OPENVPN_BULK_FIXTURE_PASS mode=direct"] * 3
                   + ["OPENVPN_BULK_FIXTURE_PASS mode=tunnel"] * 3):
        raise ValueError("OpenVPN upstream payload inventory invalid")
    result = {}
    for mode in ("direct", "tunnel"):
        samples = [row for row in rows if row["mode"] == mode]
        echo_ns = statistics.median(row["echo_ns"] for row in samples)
        result[mode] = {"median_connect_ms": statistics.median(row["connect_ns"] for row in samples) / 1e6,
                        "median_echo_ms": echo_ns / 1e6,
                        "median_payload_mbps": 8388608 * 8 * 1000 / echo_ns}
    if any("start_ns" in row for row in rows) and not all("start_ns" in row for row in rows):
        raise ValueError("Mixed clock evidence")
    idle = [line for line in lines if line.startswith("OPENVPN_IDLE_INTERVAL")]
    idle_span = None
    if idle:
        match = re.fullmatch(r"OPENVPN_IDLE_INTERVAL start_ns=([1-9][0-9]{0,17}) end_ns=([1-9][0-9]{0,17})", idle[0])
        if (len(idle) != 1 or not match or "end_ns" not in rows[-1]
                or not rows[-1]["end_ns"] <= int(match[1]) < int(match[2])
                or not 25000000000 <= int(match[2]) - int(match[1]) <= 45000000000
                or not lines.index(idle[0]) < marker
                or lines.index(idle[0]) <= max(i for i, line in enumerate(lines) if line.startswith("OPENVPN_BULK_SAMPLE"))):
            raise ValueError("Invalid connected idle interval")
        idle_span = {"start_ns": int(match[1]), "end_ns": int(match[2])}
    return {"samples": rows, "summary": result, "window_bytes": 131072, "idle_span": idle_span,
            "instrumentation_evidence": [line for line in lines if line.startswith("OPENVPN_BULK_SAMPLE")
                                         or line.startswith("OPENVPN_IDLE_INTERVAL")
                                         or line == "OPENVPN_BULK_PASS" or line == codes[0]],
            "fixture_evidence": markers,
            "scope": "synthetic 8 MiB per-direction echo; OpenVPN own UID certificate IPv4 TCP fixture",
            "limitations": "Direct first, fixed order; connection and echo paths differ. Not saturated link capacity or physical-device performance."}

def summarize_resources(report, records, active_only=False):
    idle = report.get("idle_span")
    tunnel = [row for row in report["samples"] if row["mode"] == "tunnel"]
    if idle is None or any("start_ns" not in row for row in tunnel):
        raise ValueError("Missing resource clock evidence")
    if not isinstance(records, list) or len(records) > 120:
        raise ValueError("Invalid resource inventory")
    active_cpu, idle_cpu, idle_pss = [], [], []
    previous_end = 0

    def inside(start, end, span):
        return span["start_ns"] <= start < end <= span["end_ns"]

    for row in records:
        start, end = row.get("sample_start_ns"), row.get("sample_end_ns")
        if type(start) is not int or type(end) is not int or not previous_end <= start < end:
            raise ValueError("Invalid sample bounds")
        previous_end = end
        count = row.get("process_count")
        if row.get("inventory_stable") is not True or type(count) is not int or not 1 <= count <= 16:
            continue
        pss = row.get("pss_kib")
        if active_only and pss is not None:
            raise ValueError("Unexpected memory observation in active-only sampling")
        if pss is not None:
            if type(pss) is not int or pss <= 0:
                raise ValueError("Invalid PSS sample")
            if inside(start, end, idle):
                idle_pss.append(pss)
        cpu = row.get("cpu_percent")
        if cpu is None:
            continue
        a, b = row.get("cpu_start_ns"), row.get("cpu_end_ns")
        if (type(a) is not int or type(b) is not int or not start <= a < b <= end
                or not 1900000000 <= b-a <= 10000000000
                or type(cpu) not in (int, float) or not math.isfinite(cpu) or cpu < 0):
            raise ValueError("Invalid CPU window")
        if any(inside(a, b, span) for span in tunnel):
            active_cpu.append(cpu)
        if inside(a, b, idle):
            idle_cpu.append(cpu)

    def summary(values):
        return {"samples": len(values), "values": values,
                "median": statistics.median(values) if len(values) >= 3 else None}

    return {"active_cpu_percent_one_core": summary(active_cpu),
            "idle_cpu_percent_one_core": summary(idle_cpu), "idle_pss_kib": summary(idle_pss),
            "scope": "stable visible app UID inventory; 2s CPU windows fully enclosed by verified spans",
            "minimum_samples": 3, "sampling_profile": "active-cpu-only" if active_only else "resources"}
