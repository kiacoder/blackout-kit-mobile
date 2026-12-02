#!/usr/bin/env python3
"""Read-only, opt-in Android measurement sampler. No traffic or device data export."""
import argparse
import json
import re
import statistics
import subprocess
import time

PACKAGE = "com.blackoutkit.vpn"


def parse_memory(raw):
    # Per-process meminfo may contain both the detailed TOTAL table and
    # App Summary TOTAL PSS. Prefer the summaries, never count both.
    values = re.findall(r"(?m)^\s*TOTAL PSS:\s*(\d+)", raw)
    if not values:
        values = re.findall(r"(?m)^\s*TOTAL\s+(\d+)\s+", raw)
    return sum(map(int, values)) if values else None


def parse_cpu(raw, package=PACKAGE):
    # Sum named app processes only, not standalone native children.
    # Never emit other process names or raw dumps.
    # Android prefixes newly observed processes with '+', and exited
    # processes with '-'. Include the former, omit the latter.
    pattern = rf"(?m)^\s*\+?([\d.]+)%\s+\d+/{re.escape(package)}(?::[\w.-]+)?:"
    values = [float(item) for item in re.findall(pattern, raw)]
    return sum(values) if values else None


def parse_battery(raw):
    result = {}
    for name in ("level", "temperature", "voltage", "status"):
        match = re.search(rf"(?m)^\s*{name}:\s*(-?\d+)\s*$", raw)
        result[name] = int(match[1]) if match else None
    return result


def read(adb, serial, *command):
    return subprocess.run(
        [adb, "-s", serial, *command], check=True, text=True,
        capture_output=True, timeout=30,
    ).stdout


def sample(adb, serial, package=PACKAGE):
    return {
        "elapsed_monotonic_s": time.monotonic(),
        "pss_kib": parse_memory(read(adb, serial, "shell", "dumpsys", "meminfo", package)),
        "cpu_percent": parse_cpu(read(adb, serial, "shell", "dumpsys", "cpuinfo"), package),
        "battery": parse_battery(read(adb, serial, "shell", "dumpsys", "battery")),
    }


def summarize(samples, field):
    values = [item[field] for item in samples if item[field] is not None]
    return None if not values else {
        "count": len(values), "min": min(values), "max": max(values),
        "median": statistics.median(values),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial", required=True, help="Explicitly authorized test device")
    parser.add_argument("--scenario", choices=("idle", "connected", "recovery"), required=True)
    parser.add_argument("--package", choices=(
        PACKAGE, PACKAGE + ".openvpntest", PACKAGE + ".mihomotest",
        PACKAGE + ".dualdirecttest"), default=PACKAGE)
    parser.add_argument("--disposable-emulator", action="store_true",
                        help="Require a booted x86-64 emulator for private candidates")
    parser.add_argument("--samples", type=int, default=12)
    parser.add_argument("--interval", type=int, default=5)
    args = parser.parse_args()
    if not 1 <= args.samples <= 120 or not 5 <= args.interval <= 60:
        parser.error("Use 1–120 samples and a 5–60 second interval")
    if read(args.adb, args.serial, "get-state").strip() != "device":
        parser.error("Selected device is not authorized")
    if args.package != PACKAGE and not args.disposable_emulator:
        parser.error("Private candidate sampling requires disposable emulator confirmation")
    if args.disposable_emulator:
        if (not re.fullmatch(r"emulator-\d+", args.serial)
                or read(args.adb, args.serial, "shell", "getprop", "ro.kernel.qemu").strip() != "1"
                or read(args.adb, args.serial, "shell", "getprop", "ro.product.cpu.abi").strip() != "x86_64"):
            parser.error("Expected a disposable x86-64 emulator")
    readings = []
    start = time.monotonic()
    for index in range(args.samples):
        record = sample(args.adb, args.serial, args.package)
        record["elapsed_monotonic_s"] = round(record["elapsed_monotonic_s"] - start, 3)
        readings.append(record)
        if index + 1 < args.samples:
            time.sleep(args.interval)
    print(json.dumps({
        "scenario": args.scenario, "package": args.package,
        "scope": "named app processes; standalone native children not included",
        "api": read(args.adb, args.serial, "shell", "getprop", "ro.build.version.sdk").strip(),
        "samples": readings, "pss_kib": summarize(readings, "pss_kib"),
        "cpu_percent": summarize(readings, "cpu_percent"),
        "limitations": "Scenario is caller-labelled, CPU is the dumpsys reporting window, and battery is coarse whole-device data. No power or throughput claim.",
    }, indent=2))


if __name__ == "__main__":
    main()
