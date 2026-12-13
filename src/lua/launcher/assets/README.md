# Launcher font asset

`mono.ttf` is the launcher console's typeface: a subset of **JetBrains
Mono NL** (no-ligatures) 2.304, Regular, cut down to printable ASCII
(U+0020-U+007E) plus the six diaeresis letters the console needs to
spell LÖVE, 9260 bytes.

## What this is

The status console needs a fixed-pitch face. LÖVE ships no monospace
font, and the host titles' own fonts are not fixed pitch. This subset
provides one in 9260 bytes that loads from savedata.

Every glyph reachable through the subset's cmap has the same 600-unit
advance, including the added Ä/Ö/Ü/ä/ö/ü, so the console's one-cell-per-
character grid stays exact. The console measures and slices text by
character rather than by byte for the same reason: see `display_len` and
`safe_cut` in `console.lua`.

## How it was created

```
pyftsubset JetBrainsMonoNL-Regular.ttf \
    --unicodes='U+0020-007E,U+00C4,U+00D6,U+00DC,U+00E4,U+00F6,U+00FC' \
    --layout-features='' --no-hinting \
    --desubroutinize --output-file=src/lua/launcher/assets/mono.ttf
```

The source is `JetBrainsMonoNL-Regular.ttf` from JetBrains Mono 2.304
(`nixpkgs#jetbrains-mono`). Re-running the previous ASCII-only command
against that file reproduces the former 8828-byte asset byte for byte, so
the only difference in this one is the six added glyphs.

The file is covered by the runtime fingerprint (see `TRACKED` in
`src/lua/launcher/fingerprint.lua`), so a replaced font changes the reported build
identity.

## License

SIL Open Font License, Version 1.1. Copyright 2020 The JetBrains Mono
Project Authors (https://github.com/JetBrains/JetBrainsMono). The full
license text is in `OFL.txt` next to this file, and ships inside every
built save archive.

The subset is a Modified Version under the OFL: it is shipped as
`mono.ttf`, not under the Reserved Font Name, per condition 3. The OFL
permits redistribution, modification (including subsetting) and
bundling, provided the copyright notice and license are retained and the
font is not sold by itself.
