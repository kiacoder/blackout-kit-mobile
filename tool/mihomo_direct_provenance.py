"""Record and verify reviewed direct-TUN build inputs (not a signed attestation)."""
import argparse
import json
from pathlib import Path
import tempfile

from tool.prepare_mihomo_direct_overlay import FILES, prepare
from tool.stage_mihomo import inspect_candidates, sha

MANIFEST = "DIRECT_BUILD_PROVENANCE.json"


def overlay_digests(directory):
    return {name: sha(directory / name) for name in FILES}


def verify_overlay(directory, expected):
    if not isinstance(expected, dict) or set(expected) != set(FILES):
        raise ValueError("Incomplete direct overlay inventory")
    if overlay_digests(directory) != expected:
        raise ValueError("Direct overlay contents differ from recorded digests")


def record(build, source):
    build, source = build.resolve(), source.resolve()
    output = build / MANIFEST
    if output.exists():
        raise ValueError("Refusing to overwrite direct build provenance")
    overlay = build / "overlay"
    replacements = json.loads((overlay / "overlay.json").read_text(encoding="utf-8"))
    expected_map = {str(source / name): str(overlay / name) for name in FILES}
    if replacements != {"Replace": expected_map}:
        raise ValueError("Unexpected direct overlay replacement map")
    # Independently regenerate from pinned inputs. The record must not
    # legitimize altered overlay files simply by hashing them after the build.
    with tempfile.TemporaryDirectory(prefix="mihomo-overlay-review-") as temp:
        reference = Path(temp)
        prepare(source, reference)
        digests = overlay_digests(reference)
        verify_overlay(overlay, digests)
    artifacts = inspect_candidates(build, source)
    result = {
        "scope": "private direct-TUN ARM build only; no packaging or device acceptance",
        "mode": "direct-tun",
        "artifacts": artifacts,
        "overlayFiles": digests,
    }
    # Exclusive creation: no accidental overwrite of an earlier review.
    with output.open("x", encoding="utf-8") as stream:
        json.dump(result, stream, indent=2)
        stream.write("\n")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--source", type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(record(args.build, args.source), indent=2))


if __name__ == "__main__":
    main()
