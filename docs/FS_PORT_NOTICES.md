# FS port source provenance

The acquisition implementation is adapted from the `src/core/` tree of
[s8n/CivSwitchFS-kaiHEN](https://github.com/s8n/CivSwitchFS-kaiHEN/tree/slop/src/core),
a fork of [ItsNerisma/CivSwitchFS](https://github.com/ItsNerisma/CivSwitchFS).
The three files in `test/fs_port/ref/` are byte-for-byte copies of that fork's
`src/core/analysis/{bytes,cache-plan,root-layout}.js` files. The fork's README
identifies CivSwitchFS as MIT licensed, and its third-party notices describe
`src/core/` as the author's independent adaptation of the FS acquisition
technique. The MIT copyright and permission notice is preserved in
[`licenses/CivSwitchFS-MIT.txt`](../licenses/CivSwitchFS-MIT.txt).

The fork also contains GPL-2.0 ns2jb/kaiHEN-derived components. This port
does not include its `src/kaihen/`, `persist/`, or follow-on kaiHEN chain.
The Balatro module runs only the FS acquisition path. This notice records the
source boundary and does not claim hardware validation for the port.

The existing Balatro launcher and the proposed Lua module are otherwise
under this repository's GPL-3.0 terms. The private user-bound save archive
is not part of the public source tree.
