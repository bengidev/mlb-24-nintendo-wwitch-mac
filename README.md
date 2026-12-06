# MLB® The Show™ 24 on Apple Silicon

Plays the Nintendo Switch release of **MLB® The Show™ 24** (title ID `0100E2E01C32E000`, update `1.0.21` / `v1310720`, NintendoSDK `17.5.0`) natively on a Mac with an Apple chip at **60 fps** with full sound, from your own legally obtained Switch files.

It is not an emulator. The game's own ARM64 code runs directly on Apple Silicon, its NVN graphics calls are translated offline and replayed on **Metal** (`1,869/1,869` shaders), and the Horizon OS services it asks for are answered by a lightweight native host. **Nothing from the game is in this repository**: no NSP, no encryption keys, no RomFS, no shaders, no audio, and no screenshots. You bring your own game files and keys.

This repository is [nxnative](https://github.com/seedds/nxnative) (MIT, commit `a1c8efd`) plus the game profile ([`dm/games/0100E2E01C32E000/`](dm/games/0100E2E01C32E000/README.md)) and runtime fixes required by MLB® The Show™ 24.

## Status

| | |
|---|---|
| Title / Update | `0100E2E01C32E000` · Base + Update `1.0.21` (`v1310720`), NintendoSDK `17.5.0` |
| Resolution & FPS | `1440x810` internal render target (`MainRenderFrameBuffer`) presented to `1920x1080` at **60 fps** (`p50 ~16.67 ms`) |
| Shaders & Prewarm | `1,869/1,869` shaders on chain `29c0be4722e0`; [`pso_manifest.tsv`](dm/games/0100E2E01C32E000/pso_manifest.tsv) ships `848` prewarm entries (`378` shaders, `430` render PSOs, `40` compute PSOs) |
| Graphics | Full 3D stadiums, lighting, cutscenes (`.bik`/`.bk2`), uniforms/skin, and crowds verified across Globe Life Field (`ARI @ TEX`) and Citi Field (`ATL @ NYM`) |
| Audio | CoreAudio at 48 kHz / 240 frames (`audio #0` 6-ch downmixed to stereo + `audio #1` `AudioRenderer` 2-ch, `0` underruns) |
| Input | Keyboard or connected game controller (`pad_layout full`, Xbox face-button layout by default via `DM_PAD_LAYOUT=xbox`) |

## Key Porting Fixes

- **Fixed-function alpha test (`shader_alpha_test on`):** Translates a `main0_a` fragment entry point reading `CommandBufferSetAlphaRef` (`buffer(30)`) in [`dm/gfx/tools/dmsh_build.py`](dm/gfx/tools/dmsh_build.py), [`dm/gfx/nvn/nvn_pso_skey.h`](dm/gfx/nvn/nvn_pso_skey.h), and [`dm/gfx/nvn/nvn_mtl.m`](dm/gfx/nvn/nvn_mtl.m).
- **Stadium crowd pop-in fix:** Adapts single-slice 2D mip image views bound to compute `texture2d_array<float, access::write>` slots via `img_fit_type` / `img_binding` in [`dm/gfx/nvn/nvn_mtl.m`](dm/gfx/nvn/nvn_mtl.m) (covered by [`dm/gfx/tests/t_image_type.m`](dm/gfx/tests/t_image_type.m)).
- **Player silhouette / IBL cubemap storage fix:** Canonicalizes `CUBEMAP` to `(2D_ARRAY, depth=6)` and `CUBEMAP_ARRAY` to `2D_ARRAY` in `alias_key_for` ([`dm/gfx/nvn/nvn_mtl.m`](dm/gfx/nvn/nvn_mtl.m), [`dm/gfx/nvn/nvn_capture.inc`](dm/gfx/nvn/nvn_capture.inc), covered by [`dm/gfx/tests/t_cube_alias.m`](dm/gfx/tests/t_cube_alias.m)) so compute-written `128x128x6` `RG11B10F` IBL cubemaps share backing Metal storage with sampled cubemaps.
- **RTTS `CreatePlayer` preview box fix:** Syncs compute raw-block (`RG32UI`/`RGBA32UI`) writes into aliased `BC1`–`BC7` textures across dispatches and late-created BC aliases in [`dm/gfx/nvn/nvn_mtl.m`](dm/gfx/nvn/nvn_mtl.m) (covered by [`dm/gfx/tests/t_bc_img_alias.m`](dm/gfx/tests/t_bc_img_alias.m)).
- **RTTS `CreatePlayer` black face/head skin fix:** Deswizzles unallocated initial-content textures directly from guest storage in `mtl_read_texels` ([`dm/gfx/nvn/nvn_mtl.m`](dm/gfx/nvn/nvn_mtl.m)) so off-submit-thread CPU readbacks cannot cache an all-zero host texture in `g_alias` (covered by [`dm/gfx/tests/t_readback.m`](dm/gfx/tests/t_readback.m)).
- **Long-session in-game force-close (`SIGABRT`) fix:** Bounds unfinalized `NVN_TEXTURE_TARGET_BUFFER` descriptors and `tbuf_as_2d` views in LRU caches (`TBUF_CACHE_MAX=4096`, `TB2_CACHE_MAX=2048`), skips `g_tex_live` for buffer textures, and avoids duplicating pool-buffer residency bytes in [`dm/gfx/nvn/nvn_mtl.m`](dm/gfx/nvn/nvn_mtl.m) (covered by [`dm/gfx/tests/t_tbuf_cache.m`](dm/gfx/tests/t_tbuf_cache.m)) so `IOGPUMetalResidencySet` stays bounded across extended gameplay.
- **Xbox controller remapping by default:** Remaps connected gamepads to Xbox button labels (`A↔B`, `X↔Y`) via [`dm/host/pad_layout.h`](dm/host/pad_layout.h) and [`dm/host/front_mac.m`](dm/host/front_mac.m), configurable via `DM_PAD_LAYOUT=xbox|nintendo` or custom `DM_PAD_MAP=...` (covered by [`dm/host/tests/t_pad_layout.c`](dm/host/tests/t_pad_layout.c)).
- **Documentation & smoke route:** Full bring-up details in [`dm/games/0100E2E01C32E000/README.md`](dm/games/0100E2E01C32E000/README.md), regression smoke route in [`dm/games/0100E2E01C32E000/smoke.tsv`](dm/games/0100E2E01C32E000/smoke.tsv), and general findings in [`docs/reference/`](docs/reference/README.md).

## How to play

### Build

You need:

- a Mac with an Apple Silicon chip (tested on Apple M1 Max, macOS 27.2.1), Xcode with the Metal toolchain (`xcodebuild -downloadComponent MetalToolchain` on first use);
- `python3` with `lz4`, `capstone`, `fonttools`, `nsz`;
- .NET SDK (`dotnet`) and `glslang`;
- **your own** Switch files for MLB® The Show™ 24:
  - Base NSP (`0100E2E01C32E000` `v0`)
  - Update `1.0.21` NSP (`0100E2E01C32E800` `v1310720`)
  - Optional licence-only DLC NSP
  - **your own** `prod.keys`

```sh
git clone git@github.com:bengidev/mlb-24-nintendo-wwitch-mac.git
cd mlb-24-nintendo-wwitch-mac
python3 scripts/build_ipa_from_nsp.py ~/Games/MLB24 -k ~/keys/prod.keys --platform mac-app --show-fps --allow-other-metal
```

The standalone bundle appears as `~/Games/MLB24/MLB® The Show™ 24.app`. Open it directly from Finder. Saves live in `~/Library/Application Support/nxnative/0100E2E01C32E000/` and logs in `~/Library/Logs/nxnative/0100E2E01C32E000.log`.

> Pass `--allow-other-metal` if your installed Xcode Metal compiler differs from the pinned `dm/gfx/tools/dmsh_chain.lock` version.

## RecompLauncher

This repository ships a [`recomplauncher.json`](recomplauncher.json) manifest and helper scripts ([`scripts/recomplauncher_prepare.sh`](scripts/recomplauncher_prepare.sh) and [`scripts/recomplauncher_start.sh`](scripts/recomplauncher_start.sh)) compatible with [RecompLauncher](https://recomplauncher.com/).

## Controls

The Mac front end reads both keyboard and any connected controller.

> Connected controllers default to **Xbox** face-button labels (`DM_PAD_LAYOUT=xbox`: Xbox `A/B/X/Y` act as Switch `A/B/X/Y`, swapping `A↔B` and `X↔Y`). Set `DM_PAD_LAYOUT=nintendo` to restore Switch positional labels, or override individual buttons with `DM_PAD_MAP` (see [`docs/env_switches.tsv`](docs/env_switches.tsv)).

| Switch | Keyboard | | Switch | Keyboard |
|---|---|---|---|---|
| D-Pad Up / Down / Left / Right | `I` / `K` / `J` / `L` | | Button A / B / X / Y | `Z` / `X` / `C` / `V` |
| Left Stick Up / Down / Left / Right | `↑` / `↓` / `←` / `→` | | Right Stick Up / Down / Left / Right | `I` / `K` / `J` / `L` |
| Left Stick Press | `Left Shift` | | Right Stick Press | `Right Shift` |
| L / ZL / Minus | `Q` / `1` / `-` | | R / ZR / Plus | `E` / `3` / `+` |
| Shake | `Space` | | | |

## Copyright

Read this before you clone, fork, or share anything.

- **This repository contains no game data and no keys.** Only source code, host/shader tooling, per-game metadata (`dm/games/0100E2E01C32E000/`), and documentation are included. No NSPs, keys, RomFS extracts, compiled shaders, `.app` bundles, or third-party game screenshots are stored here.
- **You must own the game.** Dump your own NSP files and `prod.keys` from your own console in accordance with local law, and never commit or upload them anywhere.
- **Do not redistribute build outputs.** The generated `.app` contains extracted, rewritten code and assets from your own copy of the game; keep it strictly for personal use.
- **No affiliation.** "MLB® The Show™", "Nintendo Switch", "San Diego Studio", and all related trademarks belong to their respective owners. Nothing here is affiliated with, endorsed by, or licensed by them or Nintendo.

## Credits and License

- **[nxnative](https://github.com/seedds/nxnative)** (MIT, © 2026 seedds): NSO rewriter, Horizon HLE host, NVN→Metal renderer, shader translation pipeline, and macOS app packer.
- **[d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile)** (MIT): native-execution design that nxnative builds on.
- **[Ryujinx](https://github.com/Ryujinx/Ryujinx)** (MIT), **[LibHac](https://github.com/Thealexbarney/LibHac)**, **[SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross)**, **[Atmosphère](https://github.com/Atmosphere-NX/Atmosphere)**, and **[MacNativeGames](https://github.com/ly05010419/MacNativeGames)** (MIT).
- Third-party components in [`dm/third_party`](dm/third_party/README.md) keep their own licenses; all nxnative and port changes are MIT ([`LICENSE`](LICENSE)).
