# Switch 2 portability boundary

This launcher is written for the **Switch 1 Balatro title image**. The same
Lua/save-shadowing flow is intended to run when that title is launched in
Switch 2 compatibility mode; a separately released *native Switch 2 Balatro*
is a different binary and is not covered by these offsets.

Resolution does not hardcode an ASLR base, screen dimensions or `getOS()`
string. It accepts different title version metadata only when the actual
`love.graphics.present` code bytes match the known Switch 1 main image; it
also checks the **valid GOT memcpy target code pointer** before deriving
an SDK base (compatibility interposition then fails closed), confirms main
and nnSdk MOD0 and checks the complete native-call instruction ranges
before entering them. Unknown images fail closed without
performing a guessed SDK call. UI layout uses the live window dimensions,
with offline tests at 1280x720 and 1920x1080.

**Switch 2 success is not yet verified.** [Switchbrew compatibility analysis](https://switchbrew.org/wiki/Switch_2:_Compatibility_Mode)
says original modules are not directly modified, but additional modules,
SDK symbol interposition and game-specific patches can change runtime
behavior. Its [mitigation notes](https://switchbrew.org/wiki/Security_Mitigations)
report PAC enabled for Switch 1 compatibility processes; they do not prove
our GCfunc/fiber transitions work or fail. Nintendo [also limits its
backward-compatibility claims](https://www.nintendo.com/us/gaming-systems/switch-2/transfer-guide/compatible-games/).

To establish “as-is” on Switch 2: confirm this is the Switch **1** title and
its exact ExeFS build; observe an initial UI frame and image byte checks;
then verify SDK service setup and actual RPC `return 2+2`, FTP log download,
Lua upload/readback and RPC `require` of that file. A native Switch 2 port
needs its own recovered image/profile; do not reuse this profile on it.
