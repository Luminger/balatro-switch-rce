#!/usr/bin/env python3
"""Bind the generic Balatro FS save to an existing user's JKSV backup.

The resulting archive contains a private AccountUid. Keep it out of a public PR.
It remains dormant until the launcher is explicitly started and BL.fs.run() is
called; this script never contacts the console.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import struct
import zipfile

META = ".nx_save_meta.bin"
CONFIG = ".lovegame/bl_fs_user.hex"
FORMAT = "<4sBQ16sQBBHQQIqqQB"
APP_ID = 0x0100CD801CE5E000
SAVE_SIZE = 16 * 1024 * 1024


def members(path: Path) -> dict[str, bytes]:
    with zipfile.ZipFile(path) as archive:
        if archive.testzip() is not None:
            raise ValueError(f"ZIP CRC failed: {path}")
        output: dict[str, bytes] = {}
        for info in archive.infolist():
            if info.is_dir():
                continue
            name = info.filename
            if (name.startswith("/") or "\\" in name or
                    any(piece in ("", ".", "..") for piece in name.split("/")) or
                    name in output or info.file_size > 1024 * 1024):
                raise ValueError(f"unsafe ZIP member: {name!r}")
            output[name] = archive.read(info)
        return output


def selected_uid(backup: Path) -> bytes:
    # Only this 86-byte record is needed. A valid save can have large game
    # files, so do not apply generic-payload member caps or unpack the backup.
    with zipfile.ZipFile(backup) as archive:
        matches = [info for info in archive.infolist()
                   if info.filename == META and not info.is_dir()]
        if len(matches) != 1 or matches[0].file_size != struct.calcsize(FORMAT):
            raise ValueError("backup lacks one expected 86-byte JKSV metadata record")
        meta = archive.read(matches[0])  # ZIP checks this member's CRC.
    (magic, revision, app, uid, _system, save_type, _rank, _index, owner,
     _stamp, _flags, size, journal, _commit, space) = struct.unpack(FORMAT, meta)
    if (magic != b"JKSV" or revision != 1 or app != APP_ID or
            owner != APP_ID or save_type != 1 or space != 1 or
            size != SAVE_SIZE or journal != SAVE_SIZE or not any(uid)):
        raise ValueError("backup is not the selected Balatro Account save")
    return uid


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--generic", type=Path, required=True)
    parser.add_argument("--existing-backup", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.output.exists():
        parser.error("output already exists; choose a fresh path")
    files = members(args.generic)
    if META not in files or CONFIG in files or "bl_fs_auto" in files:
        raise ValueError("generic ZIP metadata/config is not in expected state")
    uid = selected_uid(args.existing_backup)
    files[CONFIG] = uid.hex().encode("ascii") + b"\n"
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(args.output, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as out:
        for name, data in sorted(files.items()):
            entry = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = 0o600 << 16
            out.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED,
                         compresslevel=9)
    args.output.chmod(0o600)
    if members(args.output) != files:
        raise ValueError("private ZIP readback differs from prepared files")
    print(f"prepared private save: {args.output.name}, {len(files)} files")


if __name__ == "__main__":
    main()
