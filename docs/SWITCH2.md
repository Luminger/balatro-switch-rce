# Switch 2 portability boundary

This launcher is written for the **Switch 1 Balatro title image**. The same
Lua/save-shadowing flow is intended to run when that title is launched in
Switch 2 compatibility mode; a separately released *native Switch 2 Balatro*
is a different binary and is not covered by these offsets.

Resolution does not hardcode an ASLR base, screen dimensions or `getOS()`
string. It accepts different title version metadata only when the actual
`love.graphics.present` code bytes match the known Switch 1 main image; it
also checks the **valid GOT memcpy target code pointer** before deriving
an SDK base (compatibility interposition then fails closed), and confirms main
and nnSdk MOD0 before any native call. Identity is the single gate: the
native-call gadgets are taken as profile RVAs, not re-verified byte-for-byte
at boot (that replay is an offline test). Unknown images fail closed without
performing a guessed SDK call. UI layout uses the live window dimensions,
with offline tests at 1280x720 and 1920x1080.

**The Switch 1 Balatro edition has been verified on Switch 2 in
compatibility mode**, using an officially transferred save; see the README.
That observation applies to its tested patch images, not every future
compatibility update. [Switchbrew compatibility analysis](https://switchbrew.org/wiki/Switch_2:_Compatibility_Mode)
notes that additional modules, SDK interposition and title patches can
change behavior. A separately released *native* Switch 2 title requires its
own recovered image and profile; do not reuse Switch 1 offsets for it.

For a new patch, confirm its exact executable image and repeat UI boot,
RPC evaluation and FTP round-trip checks. A host emulator run alone does
not substitute for this hardware observation.
