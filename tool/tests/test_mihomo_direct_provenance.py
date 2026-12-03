import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tool.mihomo_direct_provenance import MANIFEST, record, verify_overlay
from tool.prepare_mihomo_direct_overlay import FILES, move_readiness_after_config, prepare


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

    def test_candidate_moves_marker_out_of_listener_start(self):
        main = ('package main\nimport (\n\t"github.com/metacubex/mihomo/log"\n)\n'
                'func main() {\n\tif err := hub.Parse(configBytes, options...); err != nil {\n'
                '\t\tlog.Fatalln("Parse config error: %s", err.Error())\n\t}\n}\n')
        listener = ('package listener\nimport (\n\t"net"\n\t"os"\n)\n'
                    'func ReCreateTun() {\n\ttunLister = lister\n'
                    '\tif tunConf.FileDescriptor > 0 {\n'
                    '        // The parent owns a unique private config path for this session.\n'
                    '        marker := ".tun-ready"\n    }\n'
                    '\n\tlog.Infoln("[TUN] Tun adapter listening at: %s", tunLister.Address())\n}\n')
        corrected, changed_listener = move_readiness_after_config(main, listener)
        self.assertLess(corrected.index("hub.Parse"), corrected.index("tunnel.Status()"))
        self.assertLess(corrected.index("tunnel.Status()"), corrected.index("listener.BlackoutPublishInheritedTunReady()"))
        start, helper = changed_listener.split("func BlackoutPublishInheritedTunReady()", 1)
        self.assertNotIn(".tun-ready", start)
        self.assertEqual(changed_listener.count(".tun-ready"), 1)
        self.assertIn("tunMux.Lock()", helper)
        self.assertIn("tunLister == nil || !LastTunConf.Enable || LastTunConf.FileDescriptor <= 0", helper)
        self.assertIn("os.O_EXCL, 0600", helper)
        for bad_main, bad_listener in ((main.replace("hub.Parse", "hub.Other"), listener),
                                       (main, listener.replace("The parent owns", "Unexpected"))):
            with self.assertRaises(ValueError):
                move_readiness_after_config(bad_main, bad_listener)

    def test_readiness_candidate_still_requires_pinned_inputs(self):
        target = self.root / "uncreated"
        (self.source / "main.go").write_text("unreviewed")
        with self.assertRaisesRegex(ValueError, "Unreviewed Mihomo input"):
            prepare(self.source, target, ready_after_config=True)
        self.assertFalse(target.exists())
