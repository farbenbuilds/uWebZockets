# zig-0-17 project note

This repository's active Zig floor is **0.17.1** (toolchain at
`/home/noah/.local/zig/zig-x86_64-linux-0.17.1/zig`; the system `zig` is 0.16.0
and must not be used).

The vendored `SKILL.md` is pinned to zigcc/skills commit
`2f9bf9d609be85bb2d171e6977a3bbad0badb83c` and is kept **byte-identical** to
upstream. Its title and `metadata.version` say `0.17.0`; that label covers the
whole 0.17.x API family (`@backingInt`/`@fromBackingInt`, `SafeAllocator`,
SoA type reflection, build-system configurer/maker separation), so the file is
intentionally **not hand-edited** to say 0.17.1. Read the version in this note
as the repository toolchain, and the version in the skill as the API family it
documents.

`scripts/check-zig-version.sh` already accepts any `0.17.x` release.

Refresh with the pinned upstream source; never patch the vendored file:

```sh
npx skills add zigcc/skills --skill zig-0-17
```
