'''Validate the fixed 8 MiB OpenVPN direct/tunnel synthetic benchmark.'''
import re
import statistics

SAMPLE = re.compile(
    r"OPENVPN_BULK_SAMPLE mode=(direct|tunnel) bytes=8388608"
    r" connect_ns=([1-9][0-9]{0,13}) echo_ns=([1-9][0-9]{0,13})"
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
        connect, echo = map(int, match.groups()[1:])
        if not 0 < connect <= 10000000000 or not 0 < echo < 45000000000:
            raise ValueError("OpenVPN bulk timing outside bounds")
        rows.append({"mode": match[1], "bytes": 8388608, "connect_ns": connect, "echo_ns": echo})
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
    return {"samples": rows, "summary": result, "window_bytes": 131072,
            "instrumentation_evidence": [line for line in lines if line.startswith("OPENVPN_BULK_SAMPLE")
                                         or line == "OPENVPN_BULK_PASS" or line == codes[0]],
            "fixture_evidence": markers,
            "scope": "synthetic 8 MiB per-direction echo; OpenVPN own UID certificate IPv4 TCP fixture",
            "limitations": "Direct first, fixed order; connection and echo paths differ. Not saturated link capacity or physical-device performance."}
