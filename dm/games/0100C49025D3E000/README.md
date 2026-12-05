# EA SPORTS FC 27 (`0100C49025D3E000`)

The base game, 1.0.0 (v0). Frostbite (EA's engine, string family `Frostbite*`), EASTL, NintendoSDK **22.2.0**, NVN. Modules `main`, `sdk` and `rtld`; `Engine.Render.Core2.PlatformNvn.nro` is a 971 KB NRO the game loads at run time through `nn::ro`, beside a 12 MB aarch64 ELF `.nrs` of the same renderer.

**It does not play yet.** The pipeline runs up to `nninitStartup`, where the game's own start-up asks for its heap and then aborts inside the SDK's TLS heap mutex. What is below is what has been established, so the next session starts from the boot instead of from the extraction.

## What it needs

The profile is the survey's guess, with one value lowered so the game's own heap request fits.

| Setting | Where | Why |
|---|---|---|
| `mem_reserve 0x140000000`, `mem_alias 0x60000000`, `mem_stack 0x10000000` | [`game.tsv`](game.tsv) | virtual address memory: `main`'s exported `nninitStartup` sets a 1.216 GB heap **and** the SDK maps 1 GB of virtual address memory into the alias region during start-up. The survey's 4.4 GB alias left a 128 MB heap region and the game failed with `SetHeapSize OOM: req 0x4c000000 > cap 0x8000000`. With `0x60000000` the boot reports `[mem] heap 1.19 GB (heap region 3.00 GB)` and the request succeeds |
| `mem_used 0x10000000` | `game.tsv` | `main` is a 185.5 MB text with 10.5 MB ro, 14.9 MB data and 11.7 MB bss; `sdk` adds 11.8 MB loaded. The 64 MB default is below the loaded modules |
| `app_pool 0xCD500000` | `game.tsv` | the survey's value, held through `nninitStartup` |
| `sys_resource 0x600000` | `game.tsv` | the NPDM's 6 MB system resource |

## The text is longer than the rewriter's reach

`main` is 185.5 MB of text (`TEXT_END 0xb9780f0`, 48.6 M instructions, 56 undecodable words, no unwind entries over 184.98 MB), well past the 128 MB reach of the `B` a patch site uses. The rewriter died in `site_window` with an `AssertionError`, and its single-area fallback assumed `text_end + FRONT ≤ 0x8000000`. It now places two areas, split where both halves' worst distance is smallest, which this title needs: `PATCH_OFF -0x800000`, `SPLIT 0x6b48000`, `PATCH_OFF_HI 0xde90000`, 7.04 MB of patch code in all, 176,711 slot references and 3,270 gates. Measured reach is 115.3 MB for the low half and 118.4 MB for the high one, both under the limit. See [Two patch areas for a text longer than the reach](../../../docs/reference/rewriter.md#two-patch-areas-for-a-text-longer-than-the-reach).

## Files and shaders

- RomFS: 116 files, 12.98 GB. 104 of them (12.96 GB) are under `Data/NX`, which is Frostbite's superbundle layout: 39 `.cas` files (0.5 to 1.07 GB each) under `Data/NX/superbundlelayout/<installpackage_*|commentarylaunch_*>/`, plus `fcgame.toc` (1.27 MB), `contentlaunchsb.toc` and `globals.toc`. The rest is `Scripts/BootIni/MemoryInit.ini` (49 KB) and `MemoryInit_pipeline.ini`, `Runtime_Nx_retail.BuildSettings`, `oo2tex.key` and the two renderer files.
- **No shader reader.** 39 of the containers carry the 13.5 GB that holds the shaders, and `shader_split.py` has no Frostbite CAS reader, so the split finds 0 shaders and `--platform mac` stops at `[4/6] shader split` with `[RED] the shader split found no shaders in main or the RomFS: the game keeps them in a form shader_split.py does not read`. There is no BNSH, BAHS or GLSL anywhere at the top level. The documented way forward is a CAS reader, or `DM_NVN_SHDUMP=<dir>` to dump the program binaries the game submits once the boot reaches NVN.
- `MemoryInit.ini` names the arenas the game reserves: the `nx` core sizes sum to 2,651 MB (AntGlobalPP 460 MB, RainyDayPP 169 MB, LevelPP 120 MB, StateStreamManagerPP 120 MB, FECorePP 90 MB, AntLevelPP 82 MB, ClientPP 62 MB, GlobalPP 50 MB, …), a 524288-byte scratch pad with 12 pre-allocated blocks, and a 1024 MB core reservation.
- The game language is `en-GB` (there is no `en-US`); the run sets `DM_LANG=en-GB`.

## The boot

`main`'s exported `nninitStartup` is where Frostbite sets its heap: it calls `svcSetHeapSize(0x4c000000)`, then maps physical memory, then the SDK copies the game into it. The host reaches `>>> nnosInitialize`, `>>> nninitInitializeSdkModule`, `>>> nninitStartup`, `main: DT_INIT +0x20 (init_array 3325 entries)` with `sdk: NintendoSDK nnSdk-22_2_0-Relea (major 22)`, 379 forced take-overs hit, `stubs=14`, and the two-area `main` accepted (`main: gates 3270 patch_off 0xffffffffff800000 keys 264/265/266/267`).

Then the first `main` constructor aborts:

```
[mem] heap 1.19 GB (heap region 3.00 GB)
main: DT_INIT +0x20 (init_array 3325 entries)
[dm] game called nn::diag abort: Result 0, call site sdk+0x153c34
[dm] bt: … sdk+0x153c34 sdk+0x137eb4 sdk+0x13de38 sdk+0x13facc main+0x7ccc4 …
```

The chain is `nn::mem::StandardAllocator::Allocate` (`sdk+0x13facc`) → `nlibsdk::heap::CentralHeap::Alloc` (`sdk+0x13de38`) → `nlibsdk::heap::TlsHeapCentral::LockMutexSlow_` (`sdk+0x137eb4`), whose 600-try spin never sees the mutex free and whose slow path ends in `pthread_mutex_lock`'s `AbortImpl` (`sdk+0x153c34`, no message). No `svc` runs between `SetHeapSize` and the abort (`DM_SVC=1 DM_THR=1`), so the trap is guest code inside the SDK's allocator, not a host call. The Tls heap's fast and slow paths both read a state the SDK did not set up in this host's start-up sequence — the per-thread heap and its mutex, which on hardware `nninitStartup` and the SDK's own module init establish before any constructor runs.

## Frame rate

Nothing has been measured: the boot stops before the first frame, so there is no frame time to pace. The game's own pacing is what decides 60 fps here, and the profile keys that would carry it are `fps_target` (30 or 60, capped in `hle_nvn.c`'s `fstep_tick`) and `present_interval` (`game` follows the interval the game asks for, `display` gives one frame per display tick); neither is set, so the host defaults apply. FC 27 has no `fps_hold` in `MemoryInit.ini` and no engine frame lock has been identified, so no key is guessed here ahead of a running frame loop.

## Reproducing

```
scripts/build_ipa_from_nsp.py "<NSP folder>" -k <prod.keys> --platform mac
```

gets through the extraction and the rewrite (14 minutes for `main`, `sdk` and the NRO) and stops at the shader split. Past that point the by-hand loop is the documented one, with `boot.sh` written from `mac_run()`'s arguments:

```
DM_ROOT=<…>_build DM_ROMFS=<…>_build/extract/v0/RomFS.img DM_SAVE=run/save DM_TEMP=run/temp \
DM_MSL_DIR=run/msl DM_NVN_SHMAP=run/shader_map.tsv DM_NVN_SHDUMP=run/shdump DM_LANG=en-GB \
dm/host/dmhost <…>_build/patched_v0
```

`make -C dm/host GAME=0100C49025D3E000 dmhost` must be run first: a binary built for another game boots with that game's generated profile and stops on `FATAL open …/patched_v0/subsdk1.fixups.tsv` (`dm/host/gen/game.stamp` names the game it was built for).

## Found on this game

- [Modules compressed with zstd / ZBIC](../../../docs/reference/packing.md#nso-segments-compressed-with-zstd-or-zbic): this is the first title in this repo whose NSO segments use flag bit 7. `main` is ZBIC (Nintendo's zstd variant), `sdk` and `rtld` are LZ4 as usual.
- [Two patch areas for a text longer than the reach](../../../docs/reference/rewriter.md#two-patch-areas-for-a-text-longer-than-the-reach): the first game over the 128 MB reach.

## Open

- The SDK 22 start-up gap above: whether the SDK's own module init (or an SDK-internal call the host's take-over list replaces) is what initialises the Tls heap before the constructors run.
- A Frostbite CAS reader for `shader_split.py` (or a CAS-format note in [shaders.md](../../../docs/reference/shaders.md)), without which no pipeline can be built.
- The NVN API version: `nvn_api()` reports 55.15 for every SDK above 10, and SDK 22's NVN version is untested here (`DM_NVN_API` overrides).
- iOS: no IPA built, untested.
