"""Host-only process termination at four synthetic vault write boundaries."""
import argparse
from pathlib import Path
import queue
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
CASES = {
    "recordsFlushed": "RECOVERY locked locked",
    "manifestFlushed": "RECOVERY staged locked",
    "readbackVerified": "RECOVERY staged locked",
    "commitFlushed": "RECOVERY committed committed",
}


def run(dart):
    command = [str(dart), "--packages=.dart_tool/package_config.json",
               "tool/vault_crash_fixture.dart"]
    for boundary, expected in CASES.items():
        with tempfile.TemporaryDirectory(prefix="bk_vault_crash_fixture_") as folder:
            root = Path(folder)
            (root / "synthetic-fixture.marker").touch()
            (root / "target").mkdir()
            legacy = root / "legacy-fixture.bin"
            legacy.write_bytes(b"synthetic immutable legacy fixture")
            child = subprocess.Popen(
                [*command, "write", str(root), boundary], cwd=ROOT,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, text=True,
            )
            lines = queue.Queue()

            def read_lines():
                for line in child.stdout:
                    lines.put(line.strip())
                lines.put(None)

            reader = threading.Thread(target=read_lines, daemon=True)
            reader.start()
            try:
                line = lines.get(timeout=60)
                if line != f"BOUNDARY {boundary}" or child.poll() is not None:
                    raise RuntimeError(f"Child did not reach {boundary}: {line}")
                child.kill()
                child.wait(timeout=10)
                if child.returncode == 0:
                    raise RuntimeError("Expected abnormal child termination")
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=10)
                child.stdin.close()
                reader.join(timeout=10)
                child.stdout.close()
            result = subprocess.run(
                [*command, "inspect", str(root), boundary], cwd=ROOT,
                capture_output=True, text=True, timeout=60, check=True,
            )
            if result.stdout.strip() != expected:
                raise RuntimeError(f"{boundary}: expected {expected}, got {result.stdout}")
            if legacy.read_bytes() != b"synthetic immutable legacy fixture":
                raise RuntimeError("Legacy fixture changed")
            print(f"PASS {boundary}: {expected}", flush=True)
    print("VAULT_PROCESS_CRASH_PASS 4/4", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dart", required=True, type=Path)
    run(parser.parse_args().dart.resolve(strict=True))
