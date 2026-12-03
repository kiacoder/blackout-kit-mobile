#!/usr/bin/env bash
# Private fixture wrapper; host runner publishes both ports on loopback only.
set -euo pipefail
umask 077
[[ "$(cat /proc/sys/net/ipv4/ip_forward)" == 0 ]] || exit 2
[[ "$(cat /proc/sys/net/ipv6/conf/all/forwarding)" == 0 ]] || exit 2
base_pid=
bulk_pid=
cleanup() {
  if [[ -n "$bulk_pid" ]]; then kill "$bulk_pid" 2>/dev/null || true; wait "$bulk_pid" 2>/dev/null || true; fi
  if [[ -n "$base_pid" ]]; then kill "$base_pid" 2>/dev/null || true; wait "$base_pid" 2>/dev/null || true; fi
}
trap cleanup EXIT
trap 'exit 143' TERM INT
[[ ! -e /fixture/profile.ovpn ]] || exit 2
bash /repo/tool/test_openvpn_android_fixture.sh cert tcp 600 &
base_pid=$!
for i in $(seq 1 200); do
  kill -0 "$base_pid" || exit 1
  [[ -s /fixture/profile.ovpn ]] && break
  sleep .1
done
[[ -s /fixture/profile.ovpn ]]
python3 /repo/tool/openvpn_bulk_fixture.py &
bulk_pid=$!
while kill -0 "$base_pid" 2>/dev/null && kill -0 "$bulk_pid" 2>/dev/null; do sleep 1; done
exit 1
