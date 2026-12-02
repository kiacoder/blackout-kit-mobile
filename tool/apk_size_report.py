"""Read-only APK download-size regression report; not installed RAM or disk usage."""
import argparse
import hashlib
import json
from pathlib import Path
import zipfile


def inspect(path):
    before = path.stat()
    with path.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    groups = {}
    native = {}
    seen = set()
    with zipfile.ZipFile(path) as archive:
        for entry in archive.infolist():
            name = entry.filename
            if name in seen:
                raise ValueError("Duplicate APK member")
            seen.add(name)
            if entry.is_dir():
                continue
            parts = name.split("/")
            if any(part in ("", ".", "..") for part in parts) or "\\" in name:
                raise ValueError("Invalid APK member path")
            if parts[0] == "lib" and len(parts) == 3 and name.endswith(".so"):
                group = "/".join(parts[:2])
                native.setdefault(parts[1], []).append(name)
            elif parts[0] == "assets":
                group = "assets"
            elif name.startswith("classes") and name.endswith(".dex"):
                group = "dex"
            else:
                group = "other"
            groups[group] = groups.get(group, 0) + entry.compress_size
    after = path.stat()
    if (before.st_size, before.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
        raise ValueError("APK changed during inspection")
    overhead = after.st_size - sum(groups.values())
    if overhead < 0:
        raise ValueError("Invalid APK size accounting")
    return {"sha256": digest, "downloadBytes": after.st_size,
            "compressedGroups": dict(sorted(groups.items())),
            "zipAndSignatureOverheadBytes": overhead,
            "nativeLibraries": {k: sorted(v) for k, v in sorted(native.items())}}


def compare(baseline, candidate, *, max_growth_bytes, abi=None):
    if max_growth_bytes < 0:
        raise ValueError("Negative growth allowance")
    if baseline["nativeLibraries"] != candidate["nativeLibraries"]:
        raise ValueError("Native inventory changed; review a new baseline explicitly")
    if abi and set(candidate["nativeLibraries"]) != {abi}:
        raise ValueError("Unexpected candidate ABI")
    delta = candidate["downloadBytes"] - baseline["downloadBytes"]
    return {"baseline": baseline, "candidate": candidate,
            "deltaBytes": delta, "maxGrowthBytes": max_growth_bytes,
            "withinBudget": delta <= max_growth_bytes,
            "scope": "compressed APK bytes only; not runtime performance"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--max-growth-bytes", type=int, default=0)
    parser.add_argument("--abi", choices=["arm64-v8a", "armeabi-v7a"])
    args = parser.parse_args()
    result = compare(inspect(args.baseline), inspect(args.candidate),
                     max_growth_bytes=args.max_growth_bytes, abi=args.abi)
    print(json.dumps(result, indent=2))
    raise SystemExit(0 if result["withinBudget"] else 1)


if __name__ == "__main__":
    main()
