import hashlib
import tempfile
import unittest
import zipfile
from pathlib import Path

from tool.prepare_mihomo_direct_overlay import FILES
from tool.stage_mihomo import ABIS, PIN, VERSION, GO
from tool.stage_openvpn_candidate import LIB
from tool.verify_dual_engine_apk import DIRECT_PACKAGE, verify


class DualSplitApkTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.apk = Path(temp.name) / "split.apk"
        self.openvpn = {f"lib/{abi}/{LIB}": hashlib.sha256(
            f"openvpn-{abi}".encode()).hexdigest() for abi in ABIS}
        self.mihomo = {
            "mode": "direct-tun",
            "overlayFiles": {name: "a" * 64 for name in FILES},
            "artifacts": [
                {"abi": abi, "sourceCommit": PIN, "version": VERSION, "go": GO,
                 "sha256": hashlib.sha256(f"mihomo-{abi}".encode()).hexdigest()}
                for abi in ABIS
            ],
        }

    def files(self, abi):
        return {
            f"lib/{abi}/{LIB}": f"openvpn-{abi}".encode(),
            f"lib/{abi}/libmihomo.so": f"mihomo-{abi}".encode(),
            f"lib/{abi}/libtun2socks.so": b"fixture",
            f"lib/{abi}/libfdlauncher.so": b"fixture",
        }

    def write(self, files):
        with zipfile.ZipFile(self.apk, "w") as archive:
            for name, data in files.items():
                archive.writestr(name, data)

    def verify_split(self, abi, *, badging_abi=None, openvpn=None, mihomo=None):
        badging = (f"package: name='{DIRECT_PACKAGE}' versionCode='1'\n"
                   f"application-debuggable\nnative-code: '{badging_abi or abi}'\n")
        return verify(self.apk, self.openvpn if openvpn is None else openvpn,
                      self.mihomo if mihomo is None else mihomo, badging,
                      direct=True, abi=abi)

    def test_both_architecture_splits_preserve_pinned_engines(self):
        for abi in ABIS:
            with self.subTest(abi=abi):
                self.write(self.files(abi))
                report = self.verify_split(abi)
                self.assertEqual(set(report["openvpn"]), {f"lib/{abi}/{LIB}"})
                self.assertEqual(set(report["mihomo"]), {f"lib/{abi}/libmihomo.so"})

    def test_wrong_badging_or_foreign_native_library_rejected(self):
        abi, other = ABIS
        self.write(self.files(abi))
        with self.assertRaises(ValueError):
            self.verify_split(abi, badging_abi=other)
        self.write({**self.files(abi), f"lib/{other}/libunreviewed.so": b"extra"})
        with self.assertRaises(ValueError):
            self.verify_split(abi)

    def test_split_still_requires_full_pinned_provenance(self):
        abi, other = ABIS
        self.write(self.files(abi))
        with self.assertRaises(ValueError):
            self.verify_split(abi, openvpn={f"lib/{abi}/{LIB}":
                                            self.openvpn[f"lib/{abi}/{LIB}"]})
        with self.assertRaises(ValueError):
            self.verify_split(abi, mihomo={**self.mihomo, "artifacts": [
                item for item in self.mihomo["artifacts"] if item["abi"] == abi]})

    def test_missing_or_changed_engine_rejected(self):
        abi = next(iter(ABIS))
        for name in (LIB, "libmihomo.so", "libfdlauncher.so", "libtun2socks.so"):
            with self.subTest(name=name):
                files = self.files(abi)
                del files[f"lib/{abi}/{name}"]
                self.write(files)
                with self.assertRaises(ValueError):
                    self.verify_split(abi)
        self.write({**self.files(abi), f"lib/{abi}/{LIB}": b"modified"})
        with self.assertRaises(ValueError):
            self.verify_split(abi)
