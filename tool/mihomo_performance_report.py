"""Summarize an accepted synthetic Mihomo run; never promote partial logs."""
import argparse
import codecs
import hashlib
import json
import math
import re
import statistics
from pathlib import Path

SAMPLE = re.compile(
    r"MIHOMO_(PERF|PIPE)_SAMPLE mode=(direct|tunnel) bytes=1048576 "
    r"connect_ns=([1-9][0-9]{0,14}) echo_ns=([1-9][0-9]{0,14})"
)
PROTOCOLS = ("TCP", "UDP", "DNS", "AAAA", "TCP6", "UDP6", "DNS6", "AAAA6")


def summarize_run(log, resources, expected_hash, workload="sequential"):
    if workload not in ("sequential", "pipelined"):
        raise ValueError("Unsupported workload")
    sample_kind = "PIPE" if workload == "pipelined" else "PERF"
    pass_marker = f"MIHOMO_{sample_kind}_PASS"
    other_marker = "MIHOMO_PERF_PASS" if workload == "pipelined" else "MIHOMO_PIPE_PASS"
    lines = [line.strip() for line in log.splitlines()]
    required = ("MIHOMO_ANDROID_PROBE_PASS", "MIHOMO_ANDROID_SERVICE_PASS",
                "MIHOMO_CONNECTED_PSS_PASS", "MIHOMO_ANDROID_ACCEPTANCE_PASS")
    if any(lines.count(marker) != 1 for marker in required):
        raise ValueError("Acceptance or cleanup marker inventory invalid")
    if [lines.index(marker) for marker in required] != sorted(
            lines.index(marker) for marker in required):
        raise ValueError("Acceptance markers out of order")
    codes = [line for line in lines if line.startswith("INSTRUMENTATION_CODE:")]
    if codes != ["INSTRUMENTATION_CODE: -1"] * 4:
        raise ValueError("Instrumentation result inventory invalid")
    if max(i for i, line in enumerate(lines) if line.startswith("INSTRUMENTATION_CODE:")) >= lines.index("MIHOMO_CONNECTED_PSS_PASS"):
        raise ValueError("Resource acceptance precedes final instrumentation result")
    if any("shortMsg=" in line or "INSTRUMENTATION_FAILED" in line
           or "INSTRUMENTATION_ABORTED" in line or "Cleanup incomplete:" in line
           or line.startswith(("MIHOMO_ANDROID_SERVICE_FAIL", "OPENVPN_CANDIDATE_FAIL"))
           for line in lines):
        raise ValueError("Failed instrumentation or cleanup")
    if (lines.count(pass_marker) != 2 or other_marker in lines or lines.count("BULK_FIXTURE_PASS") != 6
            or "BULK_FIXTURE_MISMATCH" in lines):
        raise ValueError("Matched workload markers invalid")
    if any(lines.count(f"{protocol}_FIXTURE_PASS") < 2 for protocol in PROTOCOLS):
        raise ValueError("Incomplete upstream protocol inventory")
    samples = {"direct": [], "tunnel": []}
    modes = []
    for line in lines:
        if not line.startswith(("MIHOMO_PERF_SAMPLE", "MIHOMO_PIPE_SAMPLE")):
            continue
        match = SAMPLE.fullmatch(line)
        if not match:
            raise ValueError("Malformed workload sample")
        kind, mode, connect, echo = match.groups()
        if kind != sample_kind:
            raise ValueError("Mixed workload sample")
        modes.append(mode)
        samples[mode].append({"connect_ns": int(connect), "echo_ns": int(echo)})
    if modes != ["direct"] * 3 + ["tunnel"] * 3:
        raise ValueError("Matched sample inventory invalid")
    expected_blocks = [
        [pass_marker],
        ["MIHOMO_ANDROID_PROBE_PASS"],
        [pass_marker],
        ["MIHOMO_ANDROID_SERVICE_PASS"],
    ]
    blocks, block = [], []
    for line in lines:
        if line.startswith(("MIHOMO_PERF_SAMPLE", "MIHOMO_PIPE_SAMPLE")):
            block.append(SAMPLE.fullmatch(line).group(2))
        elif line in (pass_marker, "MIHOMO_ANDROID_PROBE_PASS", "MIHOMO_ANDROID_SERVICE_PASS"):
            block.append(line)
        elif line.startswith("INSTRUMENTATION_CODE:"):
            blocks.append(block)
            block = []
    expected_blocks[0] = ["direct"] * 3 + expected_blocks[0]
    expected_blocks[2] = ["tunnel"] * 3 + expected_blocks[2]
    if blocks != expected_blocks or block:
        raise ValueError("Instrumentation blocks do not match workloads")
    if not re.fullmatch(r"[a-f0-9]{64}", expected_hash):
        raise ValueError("Invalid expected APK identity")
    if (resources.get("installed_apk_sha256") != expected_hash
            or resources.get("scenario") != "connected"
            or resources.get("package") != "com.blackoutkit.vpn.mihomotest"
            or resources.get("device_abi") != "x86_64"
            or resources.get("scope") != "visible user-0 app UID processes; stable inventory required"):
        raise ValueError("Resource report identity mismatch")
    cpu_method = resources.get("cpu_method", "dumpsys")
    cpu_window = resources.get("cpu_window_seconds")
    if ((cpu_method == "top-window" and (type(cpu_window) is not int or cpu_window != 2))
            or (cpu_method == "dumpsys" and cpu_window is not None)
            or cpu_method not in ("top-window", "dumpsys")):
        raise ValueError("Invalid CPU measurement method")
    readings = resources.get("samples", [])
    if not isinstance(readings, list) or len(readings) != 3:
        raise ValueError("Resource sample inventory invalid")
    pss, cpu = [], []
    for row in readings:
        count = row.get("process_count")
        memory = row.get("pss_kib")
        if (row.get("inventory_stable") is not True
                or type(count) is not int or count < 2 or count > 16
                or type(memory) is not int or memory <= 0):
            raise ValueError("Incomplete UID memory sample")
        pss.append(memory)
        value = row.get("cpu_percent")
        if value is not None:
            if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
                raise ValueError("Invalid CPU sample")
            cpu.append(value)
    measurements = {}
    for mode, rows in samples.items():
        median_echo = statistics.median(row["echo_ns"] for row in rows)
        measurements[mode] = {
            "samples": rows,
            "median_connect_ms": statistics.median(row["connect_ns"] for row in rows) / 1e6,
            "median_echo_ms": median_echo / 1e6,
            "median_echo_payload_mbps": 1048576 * 8 * 1000 / median_echo,
        }
    return {
        "scope": "accepted synthetic x86-64 emulator fixture; not a physical-device benchmark",
        "engine_apk_sha256": expected_hash,
        "workload": workload,
        "window_bytes": 131072 if workload == "pipelined" else 16384,
        "workload_bytes_per_direction": 1048576,
        "measurements": measurements,
        "connected_pss_kib": {"samples": pss, "median": statistics.median(pss)},
        "connected_cpu_percent": {"samples": len(cpu),
                                  "median": statistics.median(cpu) if len(cpu) == 3 else None,
                                  "method": cpu_method, "window_seconds": cpu_window},
        "limitations": "Bounded request/echo payload goodput, not link capacity. "
                       "Direct setup includes SOCKS negotiation. CPU uses the recorded measurement method; "
                       "battery consumption is not measured. Inputs must belong to the same owned run; "
                       "outer emulator exit and cleanup must be verified separately.",
    }


def decode_log(data):
    """Decode PowerShell 5.1 and modern shell logs without ignoring errors."""
    encoding = "utf-16" if data.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)) else "utf-8-sig"
    return data.decode(encoding)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log", required=True, type=Path)
    parser.add_argument("--resources", required=True, type=Path)
    parser.add_argument("--engine-apk-sha256", required=True)
    parser.add_argument("--workload", choices=("sequential", "pipelined"), default="sequential")
    args = parser.parse_args()
    # Windows PowerShell Tee-Object commonly emits UTF-16LE with BOM.
    log_bytes = args.log.read_bytes()
    resource_bytes = args.resources.read_bytes()
    report = summarize_run(decode_log(log_bytes), json.loads(resource_bytes),
                           args.engine_apk_sha256.lower(), args.workload)
    report["input_sha256"] = {"log": hashlib.sha256(log_bytes).hexdigest(),
                              "resources": hashlib.sha256(resource_bytes).hexdigest()}
    print(json.dumps(report, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
