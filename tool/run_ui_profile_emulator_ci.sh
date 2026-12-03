#!/usr/bin/env bash
# Synthetic profile-only runtime on a fresh hosted CI guest.
set -euo pipefail
if [[ "${GITHUB_ACTIONS:-}" != true || "${RUNNER_ENVIRONMENT:-}" != github-hosted || "$(uname -s)" != Linux ]]; then
  echo 'GitHub-hosted disposable Linux runner required' >&2
  exit 2
fi
: "${ANDROID_HOME:?Android SDK required}"
: "${RUNNER_TEMP:?Runner temp required}"
: "${FLUTTER_ROOT:?Flutter SDK required}"
artifact="$PWD/ui-profile-evidence"
output="$PWD/ui-frame-result.json"
sdk="$ANDROID_HOME/cmdline-tools/latest/bin"
tools="$ANDROID_HOME/build-tools/34.0.0"
adb="$ANDROID_HOME/platform-tools/adb"
emulator="$ANDROID_HOME/emulator/emulator"
serial=emulator-5554
image='system-images;android-34;google_apis;x86_64'
test ! -e "$output"
test ! -e "$output.failed.json"
test ! -e "$output.wrapper.json"
expected=$(python3 - <<'PY2'
import json
from pathlib import Path
from tool.ui_frame_performance import sha, validate_apk
p = Path("ui-profile-evidence")
d = json.loads((p / "build-evidence.json").read_bytes())
apk = p / "app-profile.apk"
assert d["status"] == "verified-profile-build-only" and apk.stat().st_size == d["bytes"]
validate_apk(apk, d["apk_sha256"], (p / "badging.txt").read_text())
assert sha(p / "pubspec.lock") == sha(Path("pubspec.lock"))
print(d["apk_sha256"])
PY2
)
# Same system image family and host prerequisites as the existing storage lab.
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends libpulse0
"$sdk/sdkmanager" "platform-tools" "build-tools;34.0.0" "emulator" "$image"
test -c /dev/kvm
sudo chmod a+rw /dev/kvm
"$emulator" -accel-check
"$tools/apksigner" verify "$artifact/app-profile.apk"
"$adb" start-server
inventory=$("$adb" devices)
if [[ "$(printf '%s\n' "$inventory" | sed '/^[[:space:]]*$/d')" != 'List of devices attached' ]]; then
  echo 'Existing or ambiguous ADB inventory' >&2
  exit 1
fi
export ANDROID_USER_HOME="$RUNNER_TEMP/ui-profile-android-home"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
test ! -e "$ANDROID_USER_HOME"
mkdir -p "$ANDROID_AVD_HOME"
echo no | "$sdk/avdmanager" create avd --name ui-profile-fixture --package "$image" --device pixel_2 --path "$ANDROID_AVD_HOME/ui-profile-fixture.avd"
"$emulator" -list-avds | grep -Fx ui-profile-fixture
# The separate UI-only CI workload uses 3 GiB; the Windows native VPN
# endurance lab's existing 12 GiB admission gate is unchanged.
free=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
[[ "$free" =~ ^[0-9]+$ ]]
(( free >= 5 * 1024 * 1024 ))
"$emulator" -avd ui-profile-fixture -port 5554 -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader -feature -Vulkan -accel on -memory 3072 -cores 2 > "$RUNNER_TEMP/ui-profile-emulator.log" 2>&1 &
emulator_pid=$!
cleanup() {
  local code=$? cleaned=false remaining=''
  trap - EXIT
  set +e
  if kill -0 "$emulator_pid" 2>/dev/null; then
    timeout 10 "$adb" -s "$serial" emu kill >/dev/null 2>&1
    for _ in {1..15}; do
      kill -0 "$emulator_pid" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$emulator_pid" 2>/dev/null; then
      kill -TERM "$emulator_pid" 2>/dev/null
      for _ in {1..5}; do
        kill -0 "$emulator_pid" 2>/dev/null || break
        sleep 1
      done
      if kill -0 "$emulator_pid" 2>/dev/null; then
        kill -KILL "$emulator_pid" 2>/dev/null
      fi
    fi
  fi
  wait "$emulator_pid" 2>/dev/null
  for _ in {1..8}; do
    if remaining=$(timeout 5 "$adb" devices 2>/dev/null) &&
       [[ "$(printf '%s\n' "$remaining" | sed '/^[[:space:]]*$/d')" == 'List of devices attached' ]] &&
       ! kill -0 "$emulator_pid" 2>/dev/null; then
      cleaned=true
      break
    fi
    sleep 1
  done
  python3 - "$output" "$expected" "$code" "$cleaned" <<'PY2'
import hashlib
import json
import sys
from pathlib import Path
from tool.lifecycle_performance import publish_report
out = Path(sys.argv[1])
passed = False
digest = None
if out.is_file() and 0 < out.stat().st_size <= 2_000_000:
    raw = out.read_bytes()
    data = json.loads(raw)
    digest = hashlib.sha256(raw).hexdigest()
    passed = (data.get("status") == "accepted-synthetic-profile-workload"
              and data.get("apk_sha256") == sys.argv[2] and data.get("cleanup_ok") is True
              and not out.with_name(out.name + ".failed.json").exists())
accepted = sys.argv[3] == "0" and sys.argv[4] == "true" and passed
publish_report(out.with_name(out.name + ".wrapper.json"), {
    "status": "accepted" if accepted else "incomplete",
    "inner_report_sha256": digest,
    "apk_sha256": sys.argv[2],
    "owned_guest_cleanup_confirmed": sys.argv[4] == "true",
    "scope": "hosted synthetic profile emulator; no physical-device claim",
})
sys.exit(0 if accepted else 1)
PY2
  local report_code=$?
  if (( code != 0 )); then exit "$code"; fi
  exit "$report_code"
}
trap cleanup EXIT
deadline=$((SECONDS + 240))
while (( SECONDS < deadline )); do
  kill -0 "$emulator_pid" 2>/dev/null || exit 1
  if [[ "$(timeout 5 "$adb" -s "$serial" get-state 2>/dev/null || true)" == device ]] &&
     [[ "$(timeout 5 "$adb" -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)" == 1 ]]; then
    break
  fi
  sleep 2
done
(( SECONDS < deadline ))
"$adb" -s "$serial" shell input keyevent 82
deadline=$((SECONDS + 90))
while (( SECONDS < deadline )); do
  if [[ "$(timeout 5 "$adb" -s "$serial" shell getprop sys.user.0.ce_available 2>/dev/null | tr -d '\r' || true)" == true ]] &&
     [[ "$(timeout 5 "$adb" -s "$serial" shell pm path android 2>/dev/null || true)" == package:* ]]; then
    break
  fi
  sleep 2
done
(( SECONDS < deadline ))
python3 -m tool.ui_frame_performance --sdk "$ANDROID_HOME" --flutter-root "$FLUTTER_ROOT" --aapt "$tools/aapt" --apk "$artifact/app-profile.apk" --expected-apk-sha256 "$expected" --serial "$serial" --disposable-emulator --output "$output"
