#!/usr/bin/env python3
"""Capture the real launcher in an emulator, then manually review/promote it.

The first command has the emulator save its own screenshot of the guest
framebuffer into an ignored disposable run. Only a separately approved
command copies it over public documentation. Never publish an unreviewed title or account screen.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys

from PIL import Image

from emulator_test import TestFailure, load_profile, run_case

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = ROOT / "docs" / "screenshot.png"


def guest_frame(image: Image.Image) -> Image.Image:
    """Refuse anything that is not the emulator's own launcher framebuffer.

    The capture is the guest frame as the emulator saved it, so nothing is
    cropped. This is the negative control: a blank frame, an original game's
    UI or a grab of the emulator window (menus, letterboxing) cannot be
    promoted just because some image was captured.
    """
    image = image.convert("RGB")
    width, height = image.size
    if width < 1280 or width * 9 != height * 16:
        raise TestFailure(f"{width}x{height} is not a 16:9 guest framebuffer")
    # The launcher's magenta separator closes its status bar across the
    # whole frame, near the top.
    for y in range(8, height // 6):
        magenta = sum(1 for x in range(width)
                      if (lambda p: p[0] > 170 and p[1] < 90 and p[2] > 80)(image.getpixel((x, y))))
        if magenta >= width * 0.98:
            return image
    raise TestFailure("launcher status separator absent; refuse to publish unknown pixels")


def promote(run: Path, output: Path, reviewed: bool, replace: bool) -> Path:
    if not reviewed:
        raise TestFailure("inspect the private capture, then pass --reviewed explicitly")
    run = run.expanduser().resolve()
    if not run.is_dir() or not (run / "verdict.json").is_file():
        raise TestFailure("private integration run with verdict is required")
    verdict = json.loads((run / "verdict.json").read_text())
    if verdict.get("status") != "passed" or not any(
            "private emulator framebuffer captured" in check for check in verdict.get("checks", [])):
        raise TestFailure("only a passed run with an emulator capture can be promoted")
    source = run / "launcher-screen-private.png"
    if not source.is_file():
        raise TestFailure("passed run has no private framebuffer capture")
    output = output.expanduser().resolve()
    if output.exists() and not replace:
        raise TestFailure("output exists; pass --replace to overwrite deliberately")
    with Image.open(source) as raw:
        frame = guest_frame(raw)
        output.parent.mkdir(parents=True, exist_ok=True)
        frame.save(output)
    return output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    capture = sub.add_parser("capture", help="run integration and save private screenshot")
    capture.add_argument("--profile", required=True, type=Path)
    capture.add_argument("--case", required=True)
    capture.add_argument("--timeout", type=int, default=120)
    publish = sub.add_parser("promote", help="publish a reviewed, passed private run")
    publish.add_argument("run", type=Path)
    publish.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    publish.add_argument("--reviewed", action="store_true")
    publish.add_argument("--replace", action="store_true")
    args = parser.parse_args()
    if args.command == "capture":
        profile = load_profile(args.profile)
        if args.case not in profile["cases"]:
            parser.error("unknown case in private profile")
        run = run_case(profile, args.case, timeout=args.timeout, screenshot=True)
        print(f"private capture: {run / 'launcher-screen-private.png'}")
        print("Review for title imagery and private information before promotion.")
    else:
        print(f"reviewed emulator frame: {promote(args.run, args.output, args.reviewed, args.replace)}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (TestFailure, ValueError, OSError) as exc:
        print(f"screenshot: {exc}", file=sys.stderr)
        raise SystemExit(1)
