"""Stage an ARM64 isolated Shift JNI probe, never the app's real library.

Only ELF64/AArch64 shared objects exporting the three private probe JNI
symbols are admitted. No build, installation or device use here.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
DEST = ROOT / ".cache" / "shift-binding-probe-jni" / "arm64-v8a" / "libblackout_shift_probe.so"
PREFIX = "Java_com_blackoutkit_vpn_ShiftRouteNative_"
REQUIRED = {PREFIX + name for name in ("registerRoute", "revokeRoute", "probeBinding")}


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def check_elf(header):
    # ELF magic, 64-bit LE object, e_type=ET_DYN, machine=EM_AARCH64.
    if (len(header) < 64 or header[:6] != b"\x7fELF\x02\x01"
            or int.from_bytes(header[16:18], "little") != 3
            or int.from_bytes(header[18:20], "little") != 183):
        raise ValueError("Expected an ELF64 AArch64 shared object")


def check_symbols(output):
    present = {line.split()[-1] for line in output.splitlines() if line.split()}
    exported = {symbol for symbol in present if symbol.startswith(PREFIX)}
    if exported != REQUIRED:
        raise ValueError(f"Expected exactly the isolated Shift probe JNI exports, got {sorted(exported)}")


def stage(source, nm):
    source = source.resolve(strict=True)
    with source.open("rb") as stream:
        check_elf(stream.read(64))
    output = subprocess.check_output(
        [str(nm), "-D", "--defined-only", str(source)], text=True, timeout=30,
    )
    check_symbols(output)
    checksum = digest(source)
    DEST.parent.mkdir(parents=True, exist_ok=True)
    temporary = DEST.with_suffix(".so.part")
    # Atomic copy into the explicit ignored debug-only location; never
    # modify android/app/src/main/jniLibs or the input build artifact.
    shutil.copyfile(source, temporary)
    if digest(temporary) != checksum:
        raise ValueError("Staged library hash differs from source")
    os.replace(temporary, DEST)
    provenance = {
        "abi": "arm64-v8a",
        "feature": "shift-private-probe",
        "sha256": checksum,
        "bytes": DEST.stat().st_size,
        "jni_symbols": sorted(REQUIRED),
        "source": str(source.relative_to(ROOT)) if source.is_relative_to(ROOT) else source.name,
    }
    manifest = DEST.parent.parent / "SHIFT_PROBE_PROVENANCE.json"
    manifest.write_text(json.dumps(provenance, indent=2) + "\n", encoding="utf-8")
    print(f"Staged isolated probe: {provenance['bytes']} bytes SHA256 {checksum}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", type=Path, required=True)
    parser.add_argument("--llvm-nm", type=Path, required=True)
    args = parser.parse_args()
    stage(args.library, args.llvm_nm)


if __name__ == "__main__":
    main()
