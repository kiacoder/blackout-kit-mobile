'''Check that a readiness A/B pair changes only the intended native binary.

APK signing containers may differ. ZIP entry bytes, names and the test APK
must match exactly apart from libmihomo.so. This is local comparison evidence,
not a signed provenance attestation or runtime acceptance.
'''
import argparse
import hashlib
import json
import zipfile
from pathlib import Path

from tool.lifecycle_performance import publish_report

ENGINE_ENTRY = "lib/x86_64/libmihomo.so"


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def inventory(path):
    with zipfile.ZipFile(path) as archive:
        entries = archive.namelist()
        if len(entries) != len(set(entries)):
            raise ValueError("Duplicate APK entries")
        if ENGINE_ENTRY not in entries:
            raise ValueError("Missing x86-64 Mihomo binary")
        result = {}
        for name in entries:
            with archive.open(name) as stream:
                result[name] = hashlib.file_digest(stream, "sha256").hexdigest()
        return result


def compare(baseline, candidate, baseline_test, candidate_test):
    hashes = {
        "baseline_apk_sha256": sha(baseline),
        "candidate_apk_sha256": sha(candidate),
        "baseline_test_apk_sha256": sha(baseline_test),
        "candidate_test_apk_sha256": sha(candidate_test),
    }
    if hashes["baseline_test_apk_sha256"] != hashes["candidate_test_apk_sha256"]:
        raise ValueError("Instrumentation APKs differ")
    old, new = inventory(baseline), inventory(candidate)
    if old.keys() != new.keys():
        raise ValueError("APK entry inventory differs")
    changed = [name for name in old if old[name] != new[name]]
    if changed != [ENGINE_ENTRY]:
        raise ValueError("Expected only Mihomo binary to change")
    return {
        **hashes,
        "changed_entries": changed,
        "unchanged_entry_count": len(old) - 1,
        "baseline_native_sha256": old[ENGINE_ENTRY],
        "candidate_native_sha256": new[ENGINE_ENTRY],
        "scope": "exact decompressed ZIP entry content comparison, identical test APK",
        "limitations": "Signing container and ZIP metadata not compared; source change and runtime evidence separately required.",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "baseline-test", "candidate-test", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    report = compare(args.baseline, args.candidate, args.baseline_test, args.candidate_test)
    publish_report(args.output, report)
    print(json.dumps(report))


if __name__ == "__main__":
    main()
