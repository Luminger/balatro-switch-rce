"""Synthetic-only negative controls for publishing emulator screenshots."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
SPEC = importlib.util.spec_from_file_location("live_screenshot", ROOT / "tools/screenshot.py")
assert SPEC and SPEC.loader
screenshot = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(screenshot)


class ScreenshotTests(unittest.TestCase):
    @staticmethod
    def launcher_frame() -> Image.Image:
        image = Image.new("RGB", (1280, 720), (5, 5, 10))
        draw = ImageDraw.Draw(image)
        draw.rectangle((0, 0, 1279, 34), fill=(35, 35, 35))
        draw.line((14, 66, 1265, 66), fill=(255, 0, 220))
        return image

    def test_guest_crop_removes_emulator_chrome(self):
        result = screenshot.guest_frame(self.launcher_frame())
        self.assertEqual(result.size, (1252, 686))
        self.assertEqual(result.getpixel((0, 32)), (255, 0, 220))

    def test_blank_or_wrong_window_cannot_be_published(self):
        with self.assertRaises(screenshot.TestFailure):
            screenshot.guest_frame(Image.new("RGB", (1280, 720)))

    def test_promotion_requires_manual_review_and_passed_capture(self):
        with tempfile.TemporaryDirectory() as temp:
            run = Path(temp) / "run"
            run.mkdir()
            output = Path(temp) / "public.png"
            (run / "verdict.json").write_text(json.dumps({"status": "failed", "checks": []}))
            self.launcher_frame().save(run / "launcher-screen-private.png")
            with self.assertRaises(screenshot.TestFailure):
                screenshot.promote(run, output, reviewed=False, replace=False)
            with self.assertRaises(screenshot.TestFailure):
                screenshot.promote(run, output, reviewed=True, replace=False)
            (run / "verdict.json").write_text(json.dumps({"status": "passed", "checks": [
                "private emulator framebuffer captured for manual review"]}))
            screenshot.promote(run, output, reviewed=True, replace=False)
            with Image.open(output) as image:
                self.assertEqual(image.size, (1252, 686))
            with self.assertRaises(screenshot.TestFailure):
                screenshot.promote(run, output, reviewed=True, replace=False)


if __name__ == "__main__":
    unittest.main()
