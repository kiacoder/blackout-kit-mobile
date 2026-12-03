import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path

from tool.mihomo_readiness_comparison import ENGINE_ENTRY, compare


class ReadinessComparisonTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.old = self.root / "old.apk"
        self.new = self.root / "new.apk"
        self.test = self.root / "test.apk"
        self.test.write_bytes(b"identical instrumentation")
        self.apk(self.old, b"old")

    @staticmethod
    def apk(path, native, dex=b"same dex", extra=False, duplicate=False):
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr(ENGINE_ENTRY, native)
            archive.writestr("classes.dex", dex)
            if extra:
                archive.writestr("extra", b"extra")
            if duplicate:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", UserWarning)
                    archive.writestr("classes.dex", dex)

    def test_exact_native_only_change(self):
        self.apk(self.new, b"new")
        result = compare(self.old, self.new, self.test, self.test)
        self.assertEqual(result["changed_entries"], [ENGINE_ENTRY])
        self.assertEqual(result["unchanged_entry_count"], 1)
        self.assertNotEqual(result["baseline_native_sha256"], result["candidate_native_sha256"])

    def test_rejects_non_native_changes_or_no_change(self):
        for native, dex, extra, duplicate in (
            (b"old", b"same dex", False, False),
            (b"new", b"different", False, False),
            (b"new", b"same dex", True, False),
            (b"new", b"same dex", False, True),
        ):
            self.apk(self.new, native, dex, extra, duplicate)
            with self.assertRaises(ValueError):
                compare(self.old, self.new, self.test, self.test)

    def test_rejects_different_instrumentation(self):
        self.apk(self.new, b"new")
        changed = self.root / "test2.apk"
        changed.write_bytes(b"other instrumentation")
        with self.assertRaisesRegex(ValueError, "Instrumentation"):
            compare(self.old, self.new, self.test, changed)
