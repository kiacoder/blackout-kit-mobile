"""Verify the private ARM dual-engine APK, never the production package."""
import argparse
import json
from pathlib import Path
import subprocess
from tool.prepare_mihomo_direct_overlay import FILES
from tool.mihomo_direct_provenance import verify_overlay
from tool.stage_openvpn_candidate import verify as verify_openvpn
from tool.verify_mihomo_apk import verify as verify_mihomo

PACKAGE = "com.blackoutkit.vpn.dualenginetest"
DIRECT_PACKAGE = "com.blackoutkit.vpn.dualdirecttest"


def verify(apk, openvpn, mihomo, badging, *, direct=False):
    package = DIRECT_PACKAGE if direct else PACKAGE
    if (mihomo.get("mode") == "direct-tun") != direct:
        raise ValueError("Mihomo candidate mode mismatch")
    if direct:
        overlays = mihomo.get("overlayFiles", {})
        if (not isinstance(overlays, dict) or set(overlays) != set(FILES)
                or any(not isinstance(digest, str) or len(digest) != 64
                       or any(c not in "0123456789abcdef" for c in digest)
                       for digest in overlays.values())):
            raise ValueError("Invalid direct overlay provenance")
    first = verify_openvpn(apk, openvpn, badging, package=package)
    second = verify_mihomo(apk, mihomo, badging, package=package)
    if first["apkSha256"] != second["apkSha256"]:
        raise ValueError("APK changed during verification")
    return {"package": package, "apkSha256": first["apkSha256"],
            "openvpn": first["sha256"], "mihomo": second["sha256"],
            "scope": "private dual engine packaging, not physical device acceptance"}

if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--apk", type=Path, required=True)
    p.add_argument("--aapt", required=True)
    p.add_argument("--direct", action="store_true")
    args = p.parse_args()
    root = Path(__file__).resolve().parents[1]
    manifest = (".cache/mihomo-direct-arm-build/DIRECT_BUILD_PROVENANCE.json"
                if args.direct else ".cache/mihomo-jni/PROVENANCE.json")
    badging = subprocess.check_output([args.aapt, "dump", "badging", str(args.apk)], text=True, encoding="utf-8")
    mihomo = json.loads((root / manifest).read_text(encoding="utf-8"))
    if args.direct:
        verify_overlay((root / manifest).parent / "overlay", mihomo.get("overlayFiles"))
    print(json.dumps(verify(args.apk,
        json.loads((root / ".cache/openvpn3-jni/SHA256.json").read_text(encoding="utf-8")),
        mihomo, badging, direct=args.direct), indent=2))
