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
sys.path.insert(0, str(ROOT / "build"))
SPEC = importlib.util.spec_from_file_location("live_screenshot", ROOT / "build/screenshot.py")
assert SPEC and SPEC.loader
screenshot = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(screenshot)


class ScreenshotTests(unittest.TestCase):
    @staticmethod
    def launcher_frame() -> Image.Image:
        """A 720p guest framebuffer as the emulator saves it."""
        image = Image.new("RGB", (1280, 720), (6, 4, 11))
        draw = ImageDraw.Draw(image)
        draw.rectangle((0, 0, 1279, 30), fill=(28, 11, 48))        # status bar
        draw.rectangle((0, 29, 1279, 30), fill=(237, 51, 173))     # separator
        draw.rectangle((0, 698, 1279, 719), fill=(17, 8, 31))      # credit footer
        return image

    def test_guest_framebuffer_is_published_uncropped(self):
        frame = self.launcher_frame()
        result = screenshot.guest_frame(frame)
        self.assertEqual(result.size, (1280, 720))
        self.assertEqual(result.tobytes(), frame.tobytes())

    def test_window_grab_cannot_be_published(self):
        # A grab of the emulator window: menus around a letterboxed frame.
        grab = Image.new("RGB", (1332, 791), (32, 32, 32))
        grab.paste(self.launcher_frame().resize((1304, 734)), (14, 35))
        with self.assertRaisesRegex(screenshot.TestFailure, "not a 16:9 guest framebuffer"):
            screenshot.guest_frame(grab)
        # Right shape, but the frame inside it is still letterboxed.
        padded = Image.new("RGB", (1280, 720), (0, 0, 0))
        padded.paste(self.launcher_frame().resize((1200, 675)), (40, 22))
        with self.assertRaisesRegex(screenshot.TestFailure, "separator absent"):
            screenshot.guest_frame(padded)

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
                self.assertEqual(image.size, (1280, 720))
            with self.assertRaises(screenshot.TestFailure):
                screenshot.promote(run, output, reviewed=True, replace=False)


if __name__ == "__main__":
    unittest.main()
