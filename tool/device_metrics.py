#!/usr/bin/env python3
"""Read-only, opt-in Android measurement sampler. No traffic or device data export."""
import argparse
import json
import shlex
import re
import statistics
import subprocess
import time

PACKAGE = "com.blackoutkit.vpn"
CPU_WINDOW_SECONDS = 2
CPU_METHODS = ("dumpsys", "top-window")


def parse_memory(raw):
    # Per-process meminfo may contain both the detailed TOTAL table and
    # App Summary TOTAL PSS. Prefer the summaries, never count both.
    values = re.findall(r"(?m)^\s*TOTAL PSS:\s*(\d+)", raw)
    if not values:
        values = re.findall(r"(?m)^\s*TOTAL\s+(\d+)\s+", raw)
    return sum(map(int, values)) if values else None


def parse_single_process_memory(raw):
    """Reject ambiguous per-PID dumps instead of summing several processes."""
    summaries = re.findall(r"(?m)^\s*TOTAL PSS:\s*(\d+)", raw)
    totals = re.findall(r"(?m)^\s*TOTAL\s+(\d+)\s+", raw)
    if len(summaries) > 1 or len(totals) > 1:
        return None
    if summaries and totals and summaries[0] != totals[0]:
        return None
    values = summaries or totals
    return int(values[0]) if values else None


def parse_cpu(raw, package=PACKAGE):
    # Sum named app processes only, not standalone native children.
    # Never emit other process names or raw dumps.
    # Android prefixes newly observed processes with '+', and exited
    # processes with '-'. Include the former, omit the latter.
    pattern = rf"(?m)^\s*\+?([\d.]+)%\s+\d+/{re.escape(package)}(?::[\w.-]+)?:"
    values = [float(item) for item in re.findall(pattern, raw)]
    return sum(values) if values else None


def parse_package_uid(raw, package):
    matches = re.findall(rf"(?m)^package:{re.escape(package)}\s+uid:(\d+)\s*$", raw)
    if len(matches) != 1:
        raise ValueError("Selected package UID unavailable or ambiguous")
    uid = int(matches[0])
    if not 10000 <= uid < 20000:
        raise ValueError("Expected a user-0 application UID")
    owners = re.findall(r"(?m)^package:([^\s]+)\s+uid:" + str(uid) + r"\s*$", raw)
    if owners != [package]:
        raise ValueError("Selected application UID is shared or ambiguous")
    return uid


def verify_package_uid(adb, serial, package):
    # A package-name-filtered listing cannot detect unrelated shared UID owners.
    return parse_package_uid(
        read(adb, serial, "shell", "pm", "list", "packages", "--user", "0", "-U"),
        package,
    )


def parse_uid_processes(raw, uid):
    """Return only exact numeric UID process identities; never export names."""
    lines = raw.strip().splitlines()
    if not lines or lines[0].split() != ["UID", "PID", "NAME"]:
        raise ValueError("Unsupported Android process inventory format")
    processes = {}
    for line in lines[1:]:
        fields = line.split(None, 2)
        if len(fields) != 3 or not fields[0].isdigit():
            raise ValueError("Malformed numeric UID inventory")
        if int(fields[0]) != uid:
            continue
        if not fields[1].isdigit() or int(fields[1]) <= 0:
            raise ValueError("Malformed process identity")
        pid = int(fields[1])
        if pid in processes:
            raise ValueError("Duplicate process identity")
        processes[pid] = fields[2]
    return processes


def parse_pid_cpu(raw, pids):
    # A missing PID is unknown, not zero; dumpsys may omit idle processes.
    values = {}
    for value, pid in re.findall(r"(?m)^\s*\+?([\d.]+)%\s+(\d+)/[^\r\n]+?:", raw):
        pid = int(pid)
        if pid in pids:
            if pid in values:
                return None
            values[pid] = float(value)
    return sum(values.values()) if pids and values.keys() == set(pids) else None


def parse_top_cpu(raw, pids):
    """Use only the second targeted top frame, never infer an absent PID as zero."""
    expected = set(pids)
    if not expected or any(type(pid) is not int or pid <= 0 for pid in expected):
        return None
    frames = []
    for line in raw.splitlines():
        fields = line.split()
        # Toybox Android API 37 renders the compact sort marker as PID[%CPU.
        if fields in (["PID", "%CPU"], ["PID[%CPU"]):
            frames.append({})
        elif frames and fields and fields[0].isdigit():
            if len(fields) != 2 or not re.fullmatch(r"[0-9]{1,6}(?:[.][0-9]{1,6})?", fields[1]):
                return None
            pid = int(fields[0])
            if pid not in expected or pid in frames[-1]:
                return None
            frames[-1][pid] = float(fields[1])
    if len(frames) != 2 or any(frame.keys() != expected for frame in frames):
        return None
    return sum(frames[1].values())


def measure_uid_cpu(adb, serial, pids, method):
    if method == "top-window":
        selected = ",".join(str(pid) for pid in sorted(pids))
        raw = read(adb, serial, "shell", "top", "-b", "-n", "2",
                   "-d", str(CPU_WINDOW_SECONDS), "-p", selected, "-o", "PID,%CPU")
        return parse_top_cpu(raw, pids)
    if method == "dumpsys":
        return parse_pid_cpu(read(adb, serial, "shell", "dumpsys", "cpuinfo"), pids)
    raise ValueError("Unsupported CPU method")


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


def verify_installed_apk(adb, serial, package, expected):
    paths = read(adb, serial, "shell", "pm", "path", package).strip().splitlines()
    if len(paths) != 1 or not re.fullmatch(r"package:/data/app/[A-Za-z0-9._~+=/\-]+/base\.apk", paths[0]):
        raise ValueError("Expected a single installed private APK")
    path = paths[0].removeprefix("package:")
    raw = read(adb, serial, "shell", "sha256sum", shlex.quote(path))
    fields = raw.split()
    if not fields or fields[0].lower() != expected:
        raise ValueError("Installed APK hash mismatch")


def device_uptime_ns(adb, serial):
    # Linux uptime and Android elapsedRealtimeNanos share the boot-time clock.
    # Uptime is printed to centiseconds; callers use conservative bounds.
    raw = read(adb, serial, "shell", "cat", "/proc/uptime").split()
    if len(raw) != 2 or not re.fullmatch(r"[0-9]{1,9}[.][0-9]{2}", raw[0]):
        raise ValueError("Unsupported device uptime")
    seconds, fraction = raw[0].split(".")
    return int(seconds) * 1000000000 + int(fraction) * 10000000


def sample_uid(adb, serial, uid, cpu_method="dumpsys", capture_cpu_window=False,
               active_cpu_only=False):
    """Measure all visible processes sharing the selected UID, including children."""
    record = {"elapsed_monotonic_s": time.monotonic(),
              "pss_kib": None, "cpu_percent": None, "process_count": None,
              "inventory_stable": False}
    try:
        def inventory():
            return parse_uid_processes(read(adb, serial, "shell", "ps", "-A", "-o",
                                            "UID,PID,NAME"), uid)
        before = inventory()
        if not before or len(before) > 16:
            raise ValueError("Missing or excessive process inventory")
        record["process_count"] = len(before)
        values = [] if active_cpu_only else [
            parse_single_process_memory(read(adb, serial, "shell", "dumpsys", "meminfo", str(pid)))
            for pid in before
        ]
        try:
            start = device_uptime_ns(adb, serial) if capture_cpu_window else None
            cpu = measure_uid_cpu(adb, serial, before, cpu_method)
            if capture_cpu_window:
                end = device_uptime_ns(adb, serial) + 10000000
                if end - start < 1900000000:
                    raise ValueError("CPU window too short")
                record["cpu_start_ns"] = start
                record["cpu_end_ns"] = end
        except (ValueError, subprocess.SubprocessError, OSError):
            # An unsupported CPU source does not erase a valid PSS measurement.
            cpu = None
        if inventory() == before:
            record["inventory_stable"] = True
            if values and all(value is not None for value in values):
                record["pss_kib"] = sum(values)
            record["cpu_percent"] = cpu
    except (ValueError, subprocess.SubprocessError, OSError):
        # Never publish partial totals or raw process data.
        pass
    record["battery"] = (None if active_cpu_only
                         else parse_battery(read(adb, serial, "shell", "dumpsys", "battery")))
    return record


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
    parser.add_argument("--uid-processes", action="store_true",
                        help="Measure the exact private app UID, including native children")
    parser.add_argument("--expected-apk-sha256",
                        help="Expected single installed APK hash for UID mode")
    parser.add_argument("--cpu-method", choices=CPU_METHODS, default="dumpsys",
                        help="Use two targeted top frames for an explicit private UID CPU window")
    parser.add_argument("--capture-cpu-window", action="store_true",
                        help="Record conservative device boot-time bounds around targeted CPU sampling")
    parser.add_argument("--active-cpu-only", action="store_true",
                        help="Private targeted CPU windows without memory or battery queries")
    parser.add_argument("--samples", type=int, default=12)
    parser.add_argument("--interval", type=int, default=5)
    args = parser.parse_args()
    if args.active_cpu_only:
        if (not args.uid_processes or not args.capture_cpu_window or args.cpu_method != "top-window"
                or args.scenario != "connected" or not 1 <= args.samples <= 12 or args.interval != 0):
            parser.error("Active CPU mode requires targeted clock bounds, 1-12 windows and interval zero")
    elif not 1 <= args.samples <= 120 or not 5 <= args.interval <= 60:
        parser.error("Use 1-120 samples and a 5-60 second interval")
    if args.capture_cpu_window and (not args.uid_processes or args.cpu_method != "top-window"):
        parser.error("CPU clock bounds require private targeted CPU windows")
    if args.cpu_method != "dumpsys" and not args.uid_processes:
        parser.error("Targeted CPU windows require private UID mode")
    if read(args.adb, args.serial, "get-state").strip() != "device":
        parser.error("Selected device is not authorized")
    if args.package != PACKAGE and not args.disposable_emulator:
        parser.error("Private candidate sampling requires disposable emulator confirmation")
    if args.disposable_emulator:
        if (not re.fullmatch(r"emulator-\d+", args.serial)
                or read(args.adb, args.serial, "shell", "getprop", "ro.kernel.qemu").strip() != "1"
                or read(args.adb, args.serial, "shell", "getprop", "ro.product.cpu.abi").strip() != "x86_64"):
            parser.error("Expected a disposable x86-64 emulator")
    uid = None
    expected = args.expected_apk_sha256
    if args.uid_processes:
        if (not args.disposable_emulator or args.package == PACKAGE
                or not expected or not re.fullmatch(r"[a-fA-F0-9]{64}", expected)):
            parser.error("UID mode requires a private disposable emulator and exact APK SHA-256")
        expected = expected.lower()
        verify_installed_apk(args.adb, args.serial, args.package, expected)
        uid = verify_package_uid(args.adb, args.serial, args.package)
    elif expected:
        parser.error("Expected APK hash is used only with UID mode")
    readings = []
    start = time.monotonic()
    for index in range(args.samples):
        record = (sample_uid(args.adb, args.serial, uid, cpu_method=args.cpu_method,
                             capture_cpu_window=args.capture_cpu_window,
                             active_cpu_only=args.active_cpu_only) if uid is not None
                  else sample(args.adb, args.serial, args.package))
        record["elapsed_monotonic_s"] = round(record["elapsed_monotonic_s"] - start, 3)
        readings.append(record)
        if index + 1 < args.samples and args.interval:
            time.sleep(args.interval)
    if uid is not None:
        verify_installed_apk(args.adb, args.serial, args.package, expected)
        if verify_package_uid(args.adb, args.serial, args.package) != uid:
            raise ValueError("Selected application UID changed during measurement")
    print(json.dumps({
        "scenario": args.scenario, "package": args.package,
        "scope": ("visible user-0 app UID processes; stable inventory required"
                  if uid is not None else "named app processes; standalone native children not included"),
        "installed_apk_sha256": expected,
        "device_abi": read(args.adb, args.serial, "shell", "getprop", "ro.product.cpu.abi").strip(),
        "api": read(args.adb, args.serial, "shell", "getprop", "ro.build.version.sdk").strip(),
        "cpu_clock": "device-boottime-conservative" if args.capture_cpu_window else None,
        "sampling_profile": "active-cpu-only" if args.active_cpu_only else "resources",
        "cpu_method": args.cpu_method,
        "cpu_window_seconds": CPU_WINDOW_SECONDS if args.cpu_method == "top-window" else None,
        "samples": readings, "pss_kib": summarize(readings, "pss_kib"),
        "cpu_percent": summarize(readings, "cpu_percent"),
        "limitations": ("Scenario is caller-labelled. CPU is the selected reporting window "
                        "(top percentages can exceed 100% across cores); battery is coarse "
                        "whole-device data. No power or throughput claim."),
    }, indent=2))


if __name__ == "__main__":
    main()
