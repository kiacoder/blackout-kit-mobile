import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tool.mihomo_direct_provenance import MANIFEST, record, verify_overlay
from tool.prepare_mihomo_direct_overlay import FILES


class DirectProvenanceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.source = self.root / "source"
        self.build = self.root / "build"
        self.overlay = self.build / "overlay"
        self.source.mkdir()
        self.prepare(self.source, self.overlay)

    @staticmethod
    def prepare(source, directory):
        for name in FILES:
            path = directory / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(name.encode())
        (directory / "overlay.json").write_text(json.dumps({
            "Replace": {str(source / name): str(directory / name) for name in FILES}
        }), encoding="utf-8")

    def record(self):
        with patch("tool.mihomo_direct_provenance.prepare", self.prepare), patch(
            "tool.mihomo_direct_provenance.inspect_candidates", return_value=[{"fixture": True}]
        ):
            return record(self.build, self.source)

    def test_records_complete_inventory_and_refuses_overwrite(self):
        result = self.record()
        self.assertEqual(result["mode"], "direct-tun")
        self.assertEqual(set(result["overlayFiles"]), set(FILES))
        self.assertEqual(json.loads((self.build / MANIFEST).read_text()), result)
        verify_overlay(self.overlay, result["overlayFiles"])
        with self.assertRaisesRegex(ValueError, "overwrite"):
            self.record()

    def test_altered_overlay_cannot_be_recorded(self):
        (self.overlay / "main.go").write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "contents differ"):
            self.record()
        self.assertFalse((self.build / MANIFEST).exists())

    def test_replacement_map_cannot_point_elsewhere(self):
        (self.overlay / "overlay.json").write_text('{"Replace":{}}')
        with self.assertRaisesRegex(ValueError, "replacement map"):
            self.record()
        self.assertFalse((self.build / MANIFEST).exists())

    def test_verifier_rejects_changed_or_missing_overlay(self):
        result = self.record()
        (self.overlay / "main.go").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "contents differ"):
            verify_overlay(self.overlay, result["overlayFiles"])
        (self.overlay / "main.go").unlink()
        with self.assertRaises(FileNotFoundError):
            verify_overlay(self.overlay, result["overlayFiles"])

    def test_verifier_refuses_incomplete_inventory(self):
        with self.assertRaisesRegex(ValueError, "inventory"):
            verify_overlay(self.overlay, {"main.go": "a" * 64})
