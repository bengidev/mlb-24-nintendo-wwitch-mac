# NBA 2K26: two shader gaps, and why only one of them could be closed in the tools

**Game:** NBA 2K26 (`0100CBF022E18000`), Metal host, macOS/Apple Silicon.
**State:** read offline plus the 15:00 run's log; the decode fix is verified against the whole current shader cache, the missing programs are not on this machine yet.

## Summary

A run reports two families of shader trouble: 17 programs that are not in the shader map (`[RED] shader <key> is not in the shader map`) and 6 compute shaders whose reflection conversion fails (`[RED] shader <key> reflection conversion failed: B binding cp_i2d_cb0_40000000_ has no resolved slot number`). They have different root causes.

The 17 are **programs the game compiles at run time**, so no offline step can produce them: all 152,224 `.shader` members of the RomFS are already decoded into the map (20,481 programs), and a fresh split reproduces the profile's `shader_map.tsv` key for key. They have to be captured from a run with `DM_NVN_SHDUMP`.

The 6 are **Ryujinx's bindless fallback**, which the build recognises for textures and samplers but not for storage images. That one is a decode defect and is fixed in `nvn_refl.m`.

## Gap 1: 17 programs that are not in the map

`shader_map.tsv` holds 20,483 rows for 20,481 programs; the 8 programs an earlier run captured are among those 20,481 (the RomFS carries them too) and their rows name the dump as the source, because the dump is read before the packs. The split reads the RomFS's 4 package containers and rebuilds 20,481 programs in 18 s; re-running it with the 8-program dump directory reproduces the profile's table byte for byte (`cmp`):

```sh
DM_OODLE_HOST=<build>/chunkwork/dmhost_fz0 DM_OODLE_MODULES=<build>/patched_v0 DM_GAME=0100CBF022E18000 \
DM_NVN_DUMP=<dump dir> python3 dm/gfx/tools/shader_split.py <build>/extract/v0/RomFS.img \
  <build>/extract/v0/ExeFS/main <pkg dir> <tables>/shader_map.tsv <tables>/shader_facts.tsv <tables>/shader_pairs.tsv <tables>/pso_pairs.tsv
# shaders: 20481 (compute 50, geometry 1, pixel 18659, vertex 1771); sources romfs 20481
```

(`dmhost_fz0` is a host built with Oodle fuzz safety off: the packs' streams start `8c 05`, a compressor before Kraken, which the current host refuses — `dm/host/hle_oodle.c:143`.)

So the path from a captured program to a map row is already proven, end to end, for this game: `shader_split.py:2546` reads `DM_NVN_DUMP` or a `shader_dump` directory beside the image, takes the stage from the control section (`glslc_stage`), checks the key (`skey`) and appends a `shader_dump/<key>` row. The 8 rows in the profile's table are those rows: 4 vertex (`40bb7990302c448c`, `b804963f62d69768`, `ecfe5066fd80015b`, `f3fc17069722bc1b`), 4 pixel (`1daf210299653475`, `4dd21f4dfb67b3a5`, `4f766d31c4dc91f9`, `f328255713eb0218`) — the same 8 keys the RomFS has, which is why a capture adds rows for programs the packs do not carry, not new copies of ones they do.

What is missing is one run that reaches the draws using the 17 programs the map has no row for. The host writes them out beside the line that reports them:

```sh
DM_NVN_SHDUMP=<dump dir> ./run/boot.sh <log> <secs> ...     # the host writes <key>.ctl + <key>.code per map miss
```

Two environment names share one directory, which is worth knowing before looking for the wrong one: the host writes `DM_NVN_SHDUMP` (`dm/gfx/nvn/nvn_mtl.m`), the split reads `DM_NVN_DUMP`.

The 17 keys (`01330b9505baee86`, `031c04931d80e0ad`, `31277c5de7cbd567`, `55adcfed9eb540d8`, `5cbe0d939e004598`, `671fe12599021812`, `6892732878ef8be2`, `6c86b6f630980e7b`, `715c1e1dd88558ea`, `7a9282b13b41f168`, `a1d317b3c54cae24`, `d642dc8a58a7498c`, `e46f481cb10c1449`, `e6c4ff516af82c6a`, `e9b3f41b44f92ffa`, `f1d5fd653c65ef0f`, `f56a1301ead7f101`) are in no `.shader` member, no cache and no dump on this machine: after them, one capture run, the split again, and the tables copied into the profile directory.

## Gap 2: an image pool in the bindless fallback family

The 6 keys are all compute shaders whose reflection names a 32-entry handle array:

| key | pools | bindings |
|---|---|---|
| `0522b1c4b71fbfe8` | `cp_t2dms_cb0_40000000`, `cp_s_cb0_40000000`, `cp_i2d_cb0_40000000_` | 4 |
| `4d6bd8315f62c46d` | `cp_t2da_…`, `cp_s_…`, `cp_i2da_…_` | 4 |
| `810206713adc179e` | `cp_t2d_…`, `cp_s_…`, `cp_i2da_…_` | 4 |
| `6ef81447e3c90695` | as above | 5 |
| `d42a3793d0b14bf7` | as above | 4 |
| `c91178ba45f53847` | `cp_i2d_cb0_40000000_` alone | 2 |

These are `BindlessElimination.cs`'s `GenerateBindlessAccess` output (Ryujinx's fallback for a handle it cannot trace to one slot): an MSL array indexed by a pool ID, declared `[[id(K)]]`, so it occupies argument entries K … K + 31. The shader picks with `min(handle & 0xfffff, 31)`.

The decode had two defects in front of it, both in `nvn_refl.m`:

- The pool branch tested `[name hasSuffix:@"_cb0_40000000"]`, and an image's name carries the translator's format suffix (`cp_i2d_cb0_40000000_`), so an image pool fell through to the single-slot image kinds with no slot and was refused with `has no resolved slot number`.
- Even matched, an image pool had no path: `NVN_RB_IMG` binds one NVN image slot and the replay reads the slot number from `reg`, so there is no array kind to write to (a texture or sampler pool has `TEXD` / `SAMPD`).

The fix looks for `_cb0_40000000` anywhere in the member name and turns an access-qualified element (`access::read` / `write` / `read_write`) into n single-slot `NVN_RB_IMG` bindings, element k = the image bound in slot k, with the element type's texture type and pixel class, the write flag and the build's atomic flag. One argument entry per element is exactly the range the declared array already occupies, so the argument buffer layout the host checks (`shader_load`: the encoded length is the highest entry + 1) is unchanged, and every other binding is untouched. Texture and sampler pools keep their `TEXD` / `SAMPD` path, so their profile requirement stands.

Measured over the whole cache (`shader/cache/b-8e52e2292032`, 20,481 reflections), by building the decode before and after the change and converting every file:

```
before: ok=20433 fail=48    27 × cp_i2d_cb0_40000000_ has no resolved slot number
                            17 × cp_i2da_cb0_40000000_ has no resolved slot number
                             4 × cp_i3d_cb0_40000000_ has no resolved slot number
after:  ok=20481 fail=0
```

`dm/gfx/tests/t_refl.m` gained the pool cases (32 elements → 32 image bindings at entries 65–96, slot numbers 0–31, write and atomic flags, read-only elements not written, an image pool alone not setting `dyn`, and a pool of a non-handle type still refused): 45 checks, 0 failed.

## What the decode alone does not fix

Of the 48 shaders in this family, 8 have image pools only and are released by the decode; the other 40 also have texture and sampler pools, which replay through `TEXD` / `SAMPD`. Those read c2's tables, which hold slot indices only for a shader whose profile key says so, so the host still refuses them:

```
a texture handle the translator could not trace to one slot (profile key tex_dyn_slots off)
```

`dm/games/0100CBF022E18000/game.tsv` does not set `tex_dyn_slots` (the generated `game_profile.h` has `#define DM_GAME_TEX_DYN_SLOTS 0`), and this change does not set it: the key belongs to the profile, and turning it on for the 40 shaders of a bindless game is a separate decision, though the evidence is the same kind the key was made for (Octopath Traveler 0: 61 shaders, Paper Mario: The Thousand-Year Door: 2,386 — [Texture slots picked at run time](../reference/shaders.md#texture-slots-picked-at-run-time)). With the key on, those 40 convert, keep their pools and fill their arrays from the bound slots.

## Why the fix is not in dmsh_build.py

The reflection is written by `dmsh_build.py`, and its `reflect()` is where the pool's kind is decided — but the pool is already described correctly there (`kind: img` with the element type, `arg_id`, and no slot), and a build change is far more expensive than a decode change:

- `CODE_FP` (`dmsh_build.py:600`) hashes the code form of the tool and its modules, and the chain version in `dmsh_chain.h` follows it, so any edit that survives `code_form` — even a new log line — invalidates all 20,481 cached translations (2 hours of translation, and the player's first-launch build too).
- The reflection JSON stays valid: `nvn_refl.m` is not hashed, so the shaders already in the cache decode with the fix and nothing has to be rebuilt. What does have to be rebuilt is the host that contains `nvn_refl.m` (`make -C dm/host GAME=0100CBF022E18000 dmhost`), and the Mac app's copy of it.

The two 12-binding shaders `0952746ffb40537b` and `2a45981bf386fd4a` reach argument entry 228 with their seven pools, over `NVN_REFL_MAXARG` (192); the host's `shader_load` does not admit them (`maxAid >= NVN_REFL_MAXARG` → `MDIE`). They were never dispatched in any run seen. Raising the limit is more than the constant: `slots[NVN_REFL_MAXARG]` is the replay's per-bind array.

## Evidence

- `shader_map.tsv`: 20,483 rows, 8 of them `shader_dump`; a fresh split with the dump reproduces the file byte for byte.
- The 17 keys: not in the map, not in `shader/cache/b-8e52e2292032`, not in `shader_dump`, not among the 152,224 `.shader` member names.
- The 6 keys: `compute`, sources `/0C/CS.<hash>.shader#GLSLC`, in `shader/cache/b-8e52e2292032`.
- The user's session screenshot scopes the visible damage: every 3D character, the instanced crowd and the floor's contact shadows are black silhouettes while the floor, lines, logos, LED boards, shot clock and HUD draw correctly — a vertex/pixel program family, which points at the 17 missing keys rather than at the compute family, and makes the shadow pass a requirement too.
