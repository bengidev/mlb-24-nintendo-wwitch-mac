# NBA 2K26 (`0100CBF022E18000`)

Visual Concepts' engine, NVN, NintendoSDK 19.3.11. Modules `main`, `subsdk1` (GLSLC) and `sdk`; `main` imports only `glslcSetAllocator`, so the shaders the game runs are compiled at build time and shipped in its RomFS.

This note covers the shader pipeline: what the RomFS is, how the shaders were reached, and what is still open. The Mac bring-up's own notes go here too, beside these.

## The RomFS is 33 chunk packs

`RomFS.img` is a `DMROMFS1` image with 93 root entries and no directories:

- 33 chunk files, `0A`, `0C`, `0E`, `0I`, `0K`, `0M`, `0O` … `2O`: 72,982,672 bytes (`0A`) to 4,125,151,420 bytes (`0C`), 7.7 GB in all. `/chunkinfo.bin` (1,624 bytes) lists their names and sizes, not their contents.
- 60 placeholders of four `00 00 00 00` bytes: `0B`, `0D`, `0F` … `2P` and `2Q` … `3N`.

A chunk is a **run of the game's zip archives written back to back**: the retail image holds 90,970 archives with 714,829 members. The archives record their central directory's offsets against a base they do not keep — `0` for an archive at its container's start, `1,522,208` for those of `0A`, whose file begins with a `bf b3 00 aa` table — and 29 chunks carry data of their own after their last archive, up to 46 MB, so their end record is not at the end of the file.

Members are stored (145,861), Deflate (10,162), or Oodle with method 27 (535,331) and method 32 (23,475). `zipfile` reads a chunk's last archive and none of the Oodle members.

## The shaders

152,224 members are `.shader` files named `<stage>.<16 hex>.shader` (`VS`, `PS`, `CS`, `GS`), all method 27, 2,281 to 46,057 bytes each (395 MB compressed, 1.15 GB decoded). Their payload starts `8c 05` — an Oodle compressor before Kraken — and the game's own decoder in `main` is what decodes them. The name's stage agrees with the one the decoded sections give, in all 20,472 keys whose first appearance is such a member.

A decoded member is one shader asset:

```
e8 1c 9e c6 | stage (0 vertex, 4 pixel) | control length | code length | 0 | 0 | control section | code area
```

so `len == 0x18 + control length + code length`, the control section starts `34 12 76 98` and the code area `78 56 34 12` (`79 56 34 12` for compute). Each member holds one stage: 63,278 vertex, 88,895 pixel, 50 compute and one geometry. `shader_split.py` reads the chunks through `rompack_jobs` / `rompack_shaders` and rebuilds those keys, so the `.shader` member's key is the same as the key of the program the game submits — the 8 programs dumped at run time with `DM_NVN_SHDUMP` are among the 20,481.

`/0A` has no `.shader` member (localized text, layouts, models); the other 32 chunks do, `/0C` 65,367 of them and the rest 1,255 to 3,734.

## Running the split and the build

The split takes the image itself (the chunks are read as its `0A`, `0C` … files):

```sh
DM_GAME=0100CBF022E18000 J=8 python3 dm/gfx/tools/shader_split.py <build>/extract/v0/RomFS.img <build>/extract/v0/ExeFS/main <build>/shader/pkg <tables>/shader_map.tsv <tables>/shader_facts.tsv <tables>/shader_pairs.tsv <tables>/pso_pairs.tsv
```

`shaders: 20481 (compute 50, geometry 1, pixel 18659, vertex 1771); sources romfs 20481; compute shader answers 50 rows; variation pairs 0` in 18 s, writing 196,267,393 bytes of `{cs,gs,ps,vs}_romfs.bin` (`ps_romfs.bin` alone 187,767,735).

`dmsh_build.py` reads `shader_map.tsv` from **this profile directory**, not from the tables the split wrote, so copy the three tables here before building:

```sh
cp <tables>/shader_map.tsv <tables>/shader_facts.tsv <tables>/shader_pairs.tsv dm/games/0100CBF022E18000/
DM_GAME=0100CBF022E18000 J=8 python3 dm/gfx/tools/dmsh_build.py <build>/shader/pkg <build>/shader/cache
```

## Shaders the map has no row for

A run that reports `[RED] shader <key> is not in the shader map` met a program the RomFS does not hold: it was compiled at run time (GLSLC, in `main`). Every one of the 152,224 `.shader` members is already in the map (20,481 keys, sources `romfs`), so a missing key has to be captured from a run:

```sh
DM_NVN_SHDUMP=<dump dir> ./run/boot.sh <log> <secs> ...
```

Every map miss writes `<dump dir>/<key>.ctl` (control section) and `<key>.code` (code area) there (`dm/gfx/nvn/nvn_mtl.m`, beside the `is not in the shader map` line). `shader_split.py` reads such a directory back — `DM_NVN_DUMP=<dump dir>`, or a `shader_dump` directory beside the image — and appends a `shader_dump/<key>` row per program, with the stage taken from the control section (`glslc_stage`). Two names for one directory: the host writes `DM_NVN_SHDUMP`, the split reads `DM_NVN_DUMP`.

The 8 rows of that kind already in `shader_map.tsv` (4 vertex, 4 pixel, keyed like any other program) came from the run that wrote `extract/v0/shader_dump`, so the path is verified end to end: dump → split → map row → build. The 17 keys the 15:00 run reported (`01330b9505baee86`, `031c04931d80e0ad`, `31277c5de7cbd567`, `55adcfed9eb540d8`, `5cbe0d939e004598`, `671fe12599021812`, `6892732878ef8be2`, `6c86b6f630980e7b`, `715c1e1dd88558ea`, `7a9282b13b41f168`, `a1d317b3c54cae24`, `d642dc8a58a7498c`, `e46f481cb10c1449`, `e6c4ff516af82c6a`, `e9b3f41b44f92ffa`, `f1d5fd653c65ef0f`, `f56a1301ead7f101`) are in no cache, no dump and no `.shader` member on this machine, so they need one more run that reaches the draws that use them.

## Still open

- **The host's Oodle tool mode refuses these streams.** `dm/host/hle_oodle.c:143` passes `1` for fuzz safety, and the game's decoder answers a stream of a compressor before Kraken with `OODLE ERROR : Requested Fuzz Safety, saw a compressor that can't decode Safe`, then `nn::diag abort`. Every one of the 152,224 `.shader` members is such a stream, so an unpatched host's split reports 8 shaders (the dumped ones) and says so once per pool worker: `[RED] the game's Oodle refused a stream of a compressor before Kraken (8C 05): Oodle decodes those only with fuzz safety off …`. Passing `0` there decodes all of them: the argument is the fifth of `OodleLZ_Decompress`'s fourteen, so it is one word in `dec_run`.
- **The 29 chunks' trailing data is not enumerated.** It holds Oodle streams but no local header, central directory or member name (no `PK\x03\x04`, `PK\x01\x02` or `PK\x05\x06` in it), so nothing there can be named or keyed yet; the shaders behind it would need the container's own index (`/chunkinfo.bin` does not reach that far).
- **The bindless compute family does not load, in two parts.** 48 compute shaders of the library are Ryujinx's bindless fallback (a 32-entry array of handles, `<stage>_<t|tb|s|i>_cb0_40000000`): 27 `cp_i2d_cb0_40000000_`, 17 `cp_i2da_cb0_40000000_`, 4 `cp_i3d_cb0_40000000_`, 40 of them beside `cp_t2d*` / `cp_t2da*` / `cp_t2dms` / `cp_t3d` / `cp_tcube*` texture pools and a `cp_s` sampler pool. (1) The image pool could not be decoded at all — its name carries the translator's format suffix, so the reflection reader's name test missed it, and an image has no array kind — and it is fixed in `nvn_refl.m`: the pool becomes n single-slot image bindings, element k = the image bound in slot k, one argument entry each. Offline, over the whole current cache: 20,481 of 20,481 reflections convert, where 48 failed before, all of them this family. (2) The 40 with texture and sampler pools need the profile key `tex_dyn_slots on`, which `game.tsv` does not set: the host refuses them with `a texture handle the translator could not trace to one slot (profile key tex_dyn_slots off)` even when the conversion succeeds, since `NVN_RB_TEXD` / `NVN_RB_SAMPD` replay through c2's slot-index tables ([Texture slots picked at run time](../../../docs/reference/shaders.md#texture-slots-picked-at-run-time)). The 6 keys the 15:00 run named (`0522b1c4b71fbfe8`, `4d6bd8315f62c46d`, `810206713adc179e`, `6ef81447e3c90695`, `d42a3793d0b14bf7`, `c91178ba45f53847`) are 5 of the 40 plus one image-only shader; the image-only 8 are the ones the decode alone releases.
- **Two 12-binding shaders would exceed the argument buffer limit.** `0952746ffb40537b` and `2a45981bf386fd4a` declare 7 pools and reach argument entry 228, over `NVN_REFL_MAXARG` (192); the host's `shader_load` (`maxAid >= NVN_REFL_MAXARG` → `MDIE`) does not admit them. They were never dispatched in any run seen so far. Raising the limit means more than the array: `slots[NVN_REFL_MAXARG]` is the replay's per-bind array.
- **No pairing.** There is no PC version of this title, so `shader_pairs.tsv` is empty and `shader_facts.tsv` carries only what the control sections say (thread group and shared memory of the 50 compute shaders).
