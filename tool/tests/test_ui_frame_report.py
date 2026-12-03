import copy
import unittest

from tool.ui_frame_report import validate


def fixture():
    row = {"frames": 100, "median_us": 8000, "p95_nearest_rank_us": 16000,
           "max_us": 20000, "over_60hz_reference_budget": 4}
    return {"blackout_library_frames": {
        "scope": "profile-mode synthetic library; no VPN or production data",
        "profiles": 2000, "search_changes": 20, "scroll_drags": 12,
        "budget_reference_us": 16667, "profile_mode": True,
        "build": row.copy(), "raster": row.copy(), "total_span": row.copy(),
    }}


class UiFrameReportTests(unittest.TestCase):
    def test_exact_profile_inventory(self):
        data = fixture()
        self.assertEqual(validate(data)["build"]["frames"], 100)

    def test_refuses_skipped_or_incomplete_test(self):
        for bad in (None, {}, {"blackout_library_frames": None}):
            with self.assertRaises(ValueError):
                validate(bad)
        data = fixture()
        for key in ("build", "profiles", "scroll_drags", "profile_mode"):
            bad = copy.deepcopy(data)
            bad["blackout_library_frames"].pop(key)
            with self.assertRaises(ValueError):
                validate(bad)

    def test_invalid_distributions(self):
        for key, value in (("frames", 19), ("frames", 99), ("frames", True),
                           ("median_us", float("nan")), ("median_us", 19000),
                           ("max_us", 15000), ("over_60hz_reference_budget", 6),
                           ("over_60hz_reference_budget", 0), ("p95_nearest_rank_us", 17000)):
            data = fixture()
            data["blackout_library_frames"]["build"][key] = value
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                validate(data)

    def test_rejects_unexpected_report_fields(self):
        for level in ("outer", "report", "distribution"):
            data = fixture()
            target = data if level == "outer" else data["blackout_library_frames"]
            if level == "distribution":
                target = target["build"]
            target["unexpected"] = "private content"
            with self.assertRaises(ValueError):
                validate(data)
