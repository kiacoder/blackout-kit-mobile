'''Run a pinned synthetic profile APK on an explicitly owned emulator.

No build, pub resolution, real profiles or existing lab installation allowed.
A failed attempt never produces an accepted frame report.
'''
import argparse
import hashlib
import json
import os
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path

from tool.device_metrics import read, verify_installed_apk, verify_package_uid
from tool.lifecycle_performance import command, publish_report, failure_path
from tool.ui_frame_report import validate

PACKAGE = "com.blackoutkit.vpn.uiperflab"
ROOT = Path(__file__).resolve().parents[1]
TARGET = ROOT / "integration_test/library_frame_performance_test.dart"
DRIVER = ROOT / "test_driver/library_performance_driver.dart"


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def validate_apk(apk, expected, badging):
    if not re.fullmatch(r"[a-f0-9]{64}", expected) or sha(apk) != expected:
        raise ValueError("Profile APK identity mismatch")
    packages = [line for line in badging.splitlines() if line.startswith("package:")]
    if (len(packages) != 1
            or not re.match(r"package: name='" + re.escape(PACKAGE) + r"' ", packages[0])
            or not re.search(r" versionName='[^']+-ui-perf-lab'(?: |$)", packages[0])):
        raise ValueError("Expected private UI lab package and version suffix")
    abis = [line.strip() for line in badging.splitlines() if line.startswith("native-code:")]
    if abis != ["native-code: 'x86_64'"]:
        raise ValueError("Expected x86-64-only APK")
    with zipfile.ZipFile(apk) as archive:
        names = archive.namelist()
        if len(set(names)) != len(names):
            raise ValueError("Duplicate APK entries")
        if not {"lib/x86_64/libapp.so", "lib/x86_64/libflutter.so"}.issubset(names):
            raise ValueError("Missing AOT or Flutter engine binary")
        if any(name.startswith("lib/") and name.endswith(".so")
               and not name.startswith("lib/x86_64/") for name in names):
            raise ValueError("Unexpected native ABI")


def package_present(adb, serial):
    # A full user-0 listing is required; command failure is not absence.
    lines = read(adb, serial, "shell", "pm", "list", "packages", "--user", "0").splitlines()
    if not lines or any(not re.fullmatch(r"package:[A-Za-z0-9_.]+", line) for line in lines):
        raise ValueError("Package inventory unavailable")
    if len(set(lines)) != len(lines):
        raise ValueError("Ambiguous package inventory")
    return "package:" + PACKAGE in lines


def run_driver(flutter_root, sdk, serial, apk, response_path):
    # Use the already-installed SDK tool snapshot directly, not a shell
    # command or a Gradle rebuild. Windows batch argument expansion is avoided.
    cache = flutter_root / "bin/cache"
    dart = cache / "dart-sdk/bin" / ("dart.exe" if os.name == "nt" else "dart")
    snapshot = cache / "flutter_tools.snapshot"
    packages = flutter_root / "packages/flutter_tools/.dart_tool/package_config.json"
    if not all(path.is_file() for path in (dart, snapshot, packages, TARGET, DRIVER)):
        raise ValueError("Flutter driver tooling unavailable")
    env = os.environ.copy()
    env.update(FLUTTER_ROOT=str(flutter_root), ANDROID_HOME=str(sdk),
               ANDROID_SDK_ROOT=str(sdk), BLACKOUT_UI_FRAME_OUTPUT=str(response_path))
    argv = [str(dart), "--disable-dart-dev", "--packages=" + str(packages), str(snapshot),
            "--no-version-check", "drive", "--profile", "--no-pub", "--no-build",
            "--device-id=" + serial, "--use-application-binary=" + str(apk),
            # Flutter drive normally stops AND uninstalls its application.
            # Keep ownership with this runner until the APK/UID recheck and
            # explicit verified cleanup, including on failed driver runs.
            "--target=" + str(TARGET), "--driver=" + str(DRIVER), "--keep-app-running"]
    try:
        # Never retain raw driver output or a VM-service authentication URI.
        result = subprocess.run(argv, cwd=ROOT, env=env, capture_output=True,
                                text=True, timeout=420)
    except (OSError, subprocess.SubprocessError):
        raise RuntimeError("UI driver unavailable or exceeded its deadline") from None
    if result.returncode:
        raise RuntimeError("UI driver failed")


def execute(args):
    expected = args.expected_apk_sha256.lower()
    if (not args.disposable_emulator or not re.fullmatch(r"emulator-[0-9]+", args.serial)
            or not re.fullmatch(r"[a-f0-9]{64}", expected)
            or args.output.exists() or failure_path(args.output).exists()
            or not args.output.parent.is_dir()):
        raise ValueError("Require owned emulator, pinned APK and new report path")
    sdk = args.sdk.resolve()
    flutter_root = args.flutter_root.resolve()
    apk = args.apk.resolve()
    adb = str(sdk / "platform-tools" / ("adb.exe" if os.name == "nt" else "adb"))
    aapt = str(args.aapt.resolve())
    serial = args.serial
    driver_hash = sha(DRIVER)
    validate_apk(apk, expected, command(aapt, "dump", "badging", str(apk)))
    if (read(adb, serial, "get-state").strip() != "device"
            or read(adb, serial, "shell", "getprop", "ro.kernel.qemu").strip() != "1"
            or read(adb, serial, "shell", "getprop", "ro.product.cpu.abi").strip() != "x86_64"):
        raise ValueError("Expected disposable x86-64 emulator")
    api = read(adb, serial, "shell", "getprop", "ro.build.version.sdk").strip()
    if not re.fullmatch(r"[0-9]{1,3}", api):
        raise ValueError("Invalid Android API identity")
    if package_present(adb, serial):
        raise ValueError("Existing UI lab package must not be overwritten")
    stage = "install"
    failed = True
    cleanup_ok = True
    with tempfile.TemporaryDirectory(prefix="bk-ui-frames-") as directory:
        response = Path(directory) / "response.json"
        try:
            if command(adb, "-s", serial, "install", "--no-streaming", str(apk),
                       timeout=240).splitlines().count("Success") != 1:
                raise ValueError("Profile installation not confirmed")
            verify_installed_apk(adb, serial, PACKAGE, expected)
            uid = verify_package_uid(adb, serial, PACKAGE)
            stage = "driver"
            run_driver(flutter_root, sdk, serial, apk, response)
            stage = "validate"
            if not response.is_file() or not 0 < response.stat().st_size <= 65536:
                raise ValueError("Missing or oversized driver report")
            raw = response.read_bytes()
            timings = validate(json.loads(raw))
            stage = "identity-recheck"
            verify_installed_apk(adb, serial, PACKAGE, expected)
            if (verify_package_uid(adb, serial, PACKAGE) != uid or sha(apk) != expected
                    or sha(DRIVER) != driver_hash):
                raise ValueError("Profile APK or driver identity changed")
            stage = "cleanup"
            failed = False
        finally:
            try:
                # A timed-out install may still have installed the package.
                # Remove only the new exact package with the expected hash.
                if package_present(adb, serial):
                    verify_installed_apk(adb, serial, PACKAGE, expected)
                    command(adb, "-s", serial, "shell", "am", "force-stop", PACKAGE)
                    if command(adb, "-s", serial, "uninstall", PACKAGE).splitlines().count("Success") != 1:
                        raise ValueError("Profile uninstall not confirmed")
                if package_present(adb, serial):
                    raise ValueError("Profile package remains installed")
            except (ValueError, RuntimeError, OSError, subprocess.SubprocessError):
                cleanup_ok = False
            if failed or not cleanup_ok:
                try:
                    publish_report(failure_path(args.output), {
                        "status": "failed", "stage": stage, "cleanup_ok": cleanup_ok,
                        "apk_sha256": expected,
                    })
                except (ValueError, OSError):
                    print("UI_FRAME_FAILURE_REPORT_UNAVAILABLE", flush=True)
        if not cleanup_ok:
            raise ValueError("UI lab cleanup incomplete")
        publish_report(args.output, {
            "status": "accepted-synthetic-profile-workload", "apk_sha256": expected,
            "driver_sha256": driver_hash, "response_sha256": hashlib.sha256(raw).hexdigest(),
            "device_abi": "x86_64", "api": api, "frame_timings": timings,
            "cleanup_ok": True,
            "limitations": "Profile mode and workload inventory checked by test and report; emulator timing only. "
                           "60 Hz budget is a reference. No device battery, VPN throughput or release claim.",
        })
        print("UI_FRAME_ACCEPTANCE_PASS", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("sdk", "flutter-root", "aapt", "apk", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--expected-apk-sha256", required=True)
    parser.add_argument("--serial", required=True)
    parser.add_argument("--disposable-emulator", action="store_true")
    execute(parser.parse_args())


if __name__ == "__main__":
    main()
