import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path

from tool.apk_size_report import compare, inspect


class ApkSizeReportTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def build(self, name, extra=b"", abi="arm64-v8a"):
        path = self.root / name
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr(f"lib/{abi}/libfixture.so", b"fixture")
            archive.writestr("classes.dex", b"dex")
            archive.writestr("assets/sample", extra)
        return path

    def test_exact_accounting(self):
        report = inspect(self.build("a.apk"))
        self.assertEqual(report["downloadBytes"],
                         sum(report["compressedGroups"].values()) +
                         report["zipAndSignatureOverheadBytes"])
        self.assertEqual(len(report["sha256"]), 64)

    def test_budget_boundary(self):
        baseline = inspect(self.build("a.apk"))
        candidate = inspect(self.build("b.apk", b"x" * 100))
        self.assertTrue(compare(baseline, candidate, max_growth_bytes=100)["withinBudget"])
        self.assertFalse(compare(baseline, candidate, max_growth_bytes=99)["withinBudget"])

    def test_different_abi_not_comparable(self):
        baseline = inspect(self.build("a.apk"))
        candidate = inspect(self.build("b.apk", abi="armeabi-v7a"))
        with self.assertRaises(ValueError):
            compare(baseline, candidate, max_growth_bytes=0)
        with self.assertRaises(ValueError):
            compare(baseline, baseline, max_growth_bytes=0, abi="armeabi-v7a")

    def test_duplicate_entries_rejected(self):
        path = self.build("a.apk")
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", UserWarning)
            with zipfile.ZipFile(path, "a") as archive:
                archive.writestr("classes.dex", b"second")
        with self.assertRaises(ValueError):
            inspect(path)

    def test_unsafe_path_rejected(self):
        path = self.build("a.apk")
        with zipfile.ZipFile(path, "a") as archive:
            archive.writestr("../outside", b"bad")
        with self.assertRaises(ValueError):
            inspect(path)

    def test_removed_library_not_a_valid_saving(self):
        baseline = inspect(self.build("a.apk"))
        path = self.root / "b.apk"
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("classes.dex", b"dex")
        with self.assertRaises(ValueError):
            compare(baseline, inspect(path), max_growth_bytes=0)

    def test_negative_budget_rejected(self):
        baseline = inspect(self.build("a.apk"))
        with self.assertRaises(ValueError):
            compare(baseline, baseline, max_growth_bytes=-1)
