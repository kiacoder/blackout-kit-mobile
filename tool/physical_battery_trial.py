'''Opt-in, read-only 30-minute physical Android battery/thermal observation.

The operator controls the workload. This does not start a VPN, change settings,
reset battery statistics, or establish that a tunnel actually carries traffic.
'''
import argparse
import re
import statistics
import subprocess
import time
from pathlib import Path

from tool.device_metrics import verify_installed_apk, verify_package_uid, device_uptime_ns
from tool.lifecycle_performance import command, publish_report, failure_path

PACKAGES = ("com.blackoutkit.vpn", "com.blackoutkit.vpn.dualdirecttest")
SCENARIOS = ("disconnected-idle", "connected-idle", "connected-load")
INTERVAL_SECONDS = 60
SAMPLES = 31


def field(raw, key, pattern, required=True):
    matches = re.findall(r"(?m)^[ \t]*" + re.escape(key) + r":[ \t]*([^\r\n]+)$", raw)
    if not matches and not required:
        return None
    if len(matches) != 1 or not re.fullmatch(pattern, matches[0].strip()):
        raise ValueError("Missing or ambiguous battery field")
    return matches[0].strip()


def parse_battery_trial(raw):
    if "UPDATES STOPPED" in raw.upper():
        raise ValueError("Simulated battery updates are not accepted")
    for key in ("AC powered", "USB powered", "Wireless powered"):
        if field(raw, key, "true|false") != "false":
            raise ValueError("External power detected")
    dock = field(raw, "Dock powered", "true|false", required=False)
    if dock == "true" or field(raw, "present", "true|false") != "true":
        raise ValueError("External power or absent battery")
    if field(raw, "status", "[0-9]") != "3":
        raise ValueError("Battery must report discharging")
    level = int(field(raw, "level", "[0-9]{1,3}"))
    scale = int(field(raw, "scale", "[0-9]{1,3}"))
    temperature = int(field(raw, "temperature", "-?[0-9]{1,4}"))
    charge = field(raw, "Charge counter", "-?[0-9]{1,10}", required=False)
    charge = int(charge) if charge is not None else None
    if scale != 100 or not 0 <= level <= 100 or not -100 <= temperature <= 800:
        raise ValueError("Invalid battery observation")
    # Unsupported charge counters are often zero or negative. Do not infer
    # consumption from a missing gauge or multiply by instantaneous voltage.
    if charge is not None and not 0 < charge <= 100_000_000:
        charge = None
    return {"level_percent": level, "battery_temperature_deci_c": temperature,
            "charge_counter_uah": charge}


def parse_thermal_status(raw):
    if re.search(r"(?mi)^[ \t]*IsStatusOverride:[ \t]*true[ \t]*$", raw):
        raise ValueError("Simulated thermal status is not accepted")
    matches = re.findall(r"(?m)^\s*Thermal Status:\s*([^\r\n]+)$", raw)
    if len(matches) != 1 or not re.fullmatch(r"[0-6]", matches[0].strip()):
        return None
    return int(matches[0].strip())


def observation(adb, serial):
    start = device_uptime_ns(adb, serial)
    row = parse_battery_trial(command(adb, "-s", serial, "shell", "dumpsys", "battery"))
    try:
        thermal = parse_thermal_status(command(adb, "-s", serial, "shell", "dumpsys", "thermalservice"))
    except RuntimeError:
        thermal = None
    end = device_uptime_ns(adb, serial) + 10_000_000
    if not 0 < end - start <= 20_000_000_000:
        raise ValueError("Unreliable observation timing")
    return row | {"start_ns": start, "end_ns": end, "thermal_status": thermal}


def summarize(rows):
    if len(rows) != SAMPLES:
        raise ValueError("Incomplete battery trial")
    starts = [row["start_ns"] for row in rows]
    if (any(not 0 < row["end_ns"] - row["start_ns"] <= 20_000_000_000 for row in rows)
            or any(not 45_000_000_000 <= b-a <= 75_000_000_000 for a, b in zip(starts, starts[1:]))
            or any(a["end_ns"] > b["start_ns"] for a, b in zip(rows, rows[1:]))):
        raise ValueError("Inconsistent sampling intervals")
    seconds = (starts[-1]-starts[0])/1e9
    if not 1795 <= seconds <= 1825:
        raise ValueError("Incomplete 30-minute observation")
    levels = [row["level_percent"] for row in rows]
    temperatures = [row["battery_temperature_deci_c"] for row in rows]
    charge = [row["charge_counter_uah"] for row in rows]
    thermals = [row["thermal_status"] for row in rows if row["thermal_status"] is not None]
    # Require complete monotonic charge-counter observations for a delta;
    # counter recalibration or missing values withhold the quantitative result.
    delta = None
    if all(value is not None for value in charge) and all(a >= b for a, b in zip(charge, charge[1:])):
        delta = charge[0] - charge[-1]
    return {"elapsed_seconds": seconds, "battery_level_start_percent": levels[0],
            "battery_level_end_percent": levels[-1],
            "battery_temperature_median_c": statistics.median(temperatures)/10,
            "battery_temperature_max_c": max(temperatures)/10,
            "charge_counter_delta_uah": delta,
            "thermal_status_max": max(thermals) if len(thermals) == SAMPLES else None,
            "thermal_status_observations": len(thermals)}


def execute(args):
    expected = args.expected_apk_sha256.lower()
    if (not args.authorized_physical_device or not args.serial
            or args.serial.startswith("emulator-") or args.package not in PACKAGES
            or args.scenario not in SCENARIOS
            or not re.fullmatch(r"[a-f0-9]{64}", expected)
            or args.output.exists() or failure_path(args.output).exists()
            or not args.output.parent.is_dir()):
        raise ValueError("Require explicitly authorized physical device, pinned APK and new report")
    adb, serial = args.adb, args.serial
    if command(adb, "-s", serial, "get-state").strip() != "device":
        raise ValueError("Device not authorized")
    def prop(name):
        return command(adb, "-s", serial, "shell", "getprop", name).strip()
    if prop("ro.kernel.qemu") not in ("0", "") or prop("ro.boot.qemu") not in ("0", ""):
        raise ValueError("Emulator is not a physical battery observation")
    abi, api = prop("ro.product.cpu.abi"), prop("ro.build.version.sdk")
    if abi not in ("arm64-v8a", "armeabi-v7a") or not re.fullmatch(r"[0-9]{1,3}", api):
        raise ValueError("Expected physical ARM Android device")
    try:
        verify_installed_apk(adb, serial, args.package, expected)
        uid = verify_package_uid(adb, serial, args.package)
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError):
        raise ValueError("Physical battery APK or UID admission failed") from None
    rows = []
    stage = "sampling"
    try:
        start = time.monotonic()
        for index in range(SAMPLES):
            remaining = start + index*INTERVAL_SECONDS - time.monotonic()
            if remaining > 0:
                time.sleep(remaining)
            row = observation(adb, serial)
            rows.append(row)
            # Conservative lab abort thresholds, not medical or hardware limits.
            if (row["battery_temperature_deci_c"] >= 450
                    or (row["thermal_status"] is not None and row["thermal_status"] >= 3)
                    or row["level_percent"] <= 15):
                stage = "safety-stop"
                raise ValueError("Battery trial safety stop")
            print(f"PHYSICAL_BATTERY_PROGRESS {index+1}/{SAMPLES}", flush=True)
        stage = "identity-recheck"
        verify_installed_apk(adb, serial, args.package, expected)
        if verify_package_uid(adb, serial, args.package) != uid:
            raise ValueError("Installed UID changed")
        stage = "validate"
        result = summarize(rows)
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError, KeyboardInterrupt):
        publish_report(failure_path(args.output), {"status": "incomplete", "stage": stage,
                       "completed_observations": len(rows), "observations": rows,
                       "apk_sha256": expected, "scenario": args.scenario})
        raise RuntimeError("Physical battery observation incomplete") from None
    publish_report(args.output, {"status": "completed-operator-labelled-observation",
                   "scenario": args.scenario, "apk_sha256": expected, "package": args.package,
                   "device_abi": abi, "api": api, "observations": rows, "summary": result,
                   "limitations": "Whole-device gauge observations; workload, radio, screen, "
                                  "background activity and ambient conditions are operator controlled. "
                                  "No tunnel verification, app energy attribution or comparative acceptance."})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial", required=True)
    parser.add_argument("--authorized-physical-device", action="store_true")
    parser.add_argument("--package", choices=PACKAGES, default=PACKAGES[0])
    parser.add_argument("--expected-apk-sha256", required=True)
    parser.add_argument("--scenario", choices=SCENARIOS, required=True)
    parser.add_argument("--output", type=Path, required=True)
    execute(parser.parse_args())


if __name__ == "__main__":
    main()
