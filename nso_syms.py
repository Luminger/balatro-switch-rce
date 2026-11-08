#!/usr/bin/env python3
"""Dump an NSO's dynamic symbols / imports / GOT layout from a flat image.

Why this exists: `ffi.C` on the console resolved 0/12 symbols, so there is no
dlsym to ask. Symbols therefore have to be located by offline measurement and
addressed at runtime as `module_base + offset`. The runtime base of `main` is
already solved (anchor minus an offline-measured offset, CONFIRMED on
hardware); this tool provides the rest:

  * what each module EXPORTS (name -> offset), so a function can be called as
    base + offset once that module's base is known;
  * what `main` IMPORTS and through which GOT slot, because reading a
    resolved GOT slot at runtime yields an address inside the *providing*
    module - and `sdk_base = got_value - export_offset` gives us that
    module's base without walking rtld's structures at all.

Input is a flat image from tools/nsoflat.py (file offset == vaddr), so every
offset printed is directly usable as `base + offset`.

Usage:
  nso_syms.py <flat.bin> [--filter sock,nifm,ssl] [--imports] [--limit N]
"""
from __future__ import annotations

import argparse
import struct
from pathlib import Path

DT_HASH, DT_STRTAB, DT_SYMTAB, DT_RELA, DT_RELASZ = 4, 5, 6, 7, 8
DT_SYMENT, DT_PLTGOT, DT_JMPREL, DT_PLTRELSZ = 11, 3, 23, 2

R_AARCH64_GLOB_DAT = 1025
R_AARCH64_JUMP_SLOT = 1026
R_AARCH64_RELATIVE = 1027


def mod0(img: bytes) -> dict:
    off = struct.unpack_from("<I", img, 4)[0]
    if img[off:off + 4] != b"MOD0":
        raise SystemExit(f"no MOD0 at +{off:#x} (got {img[off:off+4]!r})")
    f = lambda i: off + struct.unpack_from("<i", img, off + i)[0]
    return {"mod0": off, "dynamic": f(4), "bss": f(8), "module_object": f(24)}


def dynamic(img: bytes, at: int) -> dict:
    out = {}
    while True:
        tag, val = struct.unpack_from("<qQ", img, at)
        at += 16
        if tag == 0:
            break
        out.setdefault(tag, val)
    return out


def symbols(img: bytes, dyn: dict):
    symtab, strtab = dyn.get(DT_SYMTAB), dyn.get(DT_STRTAB)
    if not symtab or not strtab:
        return []
    # DT_HASH: nbucket, nchain  -> nchain is the symbol count
    n = 0
    if DT_HASH in dyn:
        nbucket, nchain = struct.unpack_from("<II", img, dyn[DT_HASH])
        n = nchain
    out = []
    for i in range(n):
        st = symtab + i * 24
        if st + 24 > len(img):
            break
        name_off, info, other, shndx, value, size = struct.unpack_from("<IBBHQQ", img, st)
        end = img.find(b"\0", strtab + name_off)
        name = img[strtab + name_off:end].decode("utf-8", "replace")
        out.append({
            "i": i, "name": name, "value": value, "size": size,
            "type": info & 0xF, "bind": info >> 4, "shndx": shndx,
            "defined": shndx != 0,
        })
    return out


def got_slots(img: bytes, dyn: dict, syms):
    """Map GOT address -> symbol name via RELA/JMPREL entries."""
    slots = {}
    for tag, szt in ((DT_RELA, DT_RELASZ), (DT_JMPREL, DT_PLTRELSZ)):
        at, sz = dyn.get(tag), dyn.get(szt)
        if not at or not sz:
            continue
        for off in range(at, at + sz, 24):
            r_offset, r_info, r_addend = struct.unpack_from("<QQq", img, off)
            rtype, rsym = r_info & 0xFFFFFFFF, r_info >> 32
            if rtype in (R_AARCH64_GLOB_DAT, R_AARCH64_JUMP_SLOT) and rsym < len(syms):
                slots[r_offset] = syms[rsym]["name"]
    return slots


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("image", type=Path)
    ap.add_argument("--filter", default="")
    ap.add_argument("--imports", action="store_true", help="list undefined syms + their GOT slot")
    ap.add_argument("--limit", type=int, default=40)
    args = ap.parse_args()

    img = args.image.read_bytes()
    m = mod0(img)
    dyn = dynamic(img, m["dynamic"])
    syms = symbols(img, dyn)
    defined = [s for s in syms if s["defined"]]
    undef = [s for s in syms if not s["defined"]]

    print(f"{args.image}  {len(img)/1e6:.2f} MB")
    print(f"  mod0 +{m['mod0']:#x}  dynamic +{m['dynamic']:#x}  module_object +{m['module_object']:#x}")
    print(f"  symbols {len(syms)}  exported {len(defined)}  imported {len(undef)}"
          f"  got +{dyn.get(DT_PLTGOT, 0):#x}")

    needles = [n.strip().lower() for n in args.filter.split(",") if n.strip()]

    def match(s):
        return not needles or any(n in s["name"].lower() for n in needles)

    hits = [s for s in defined if match(s)]
    print(f"  --- exported matches ({len(hits)}) ---")
    for s in hits[:args.limit]:
        print(f"    +{s['value']:#010x}  {s['name'][:96]}")

    if args.imports:
        slots = got_slots(img, dyn, syms)
        by_name = {v: k for k, v in slots.items()}
        ihits = [s for s in undef if match(s)]
        print(f"  --- imported matches ({len(ihits)}) ---")
        for s in ihits[:args.limit]:
            g = by_name.get(s["name"])
            print(f"    got{'+%#010x' % g if g else ' -         '}  {s['name'][:88]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
