# MLB® The Show™ 24 (`0100E2E01C32E000`)

Update 1.0.21 (`v1310720`) over the base game (`0100E2E01C32E000`, licence-only DLC `0100E2E01C32F...`), SDK 17.5.0. San Diego Studio's engine on NVN. Code modules: `main` (build `e6b38d0aebf5f76cfe510f7b7e10f7de`: 25.0 MB text / 4.8 MB ro / 7.3 MB data / 36.0 MB bss) and `sdk` (`nnSdk`, build `849bbf194a39b4092420bfebf4e97323`: 5.9 MB text / 4.8 MB ro / 0.4 MB data / 0.8 MB bss). Renders internally at `1440x810` (`MainRenderFrameBuffer` `R8G8B8A8_UNORM`, `mip0size` `4665600` bytes; `MainRenderDepthBuffer` `DEPTH`, swap chain 3 textures at interval 1) presented to `1920x1080` docked and 60 fps.

## What it needs

| Setting | Where | Why |
|---|---|---|
| `fps_target 60` | [`game.tsv`](game.tsv), `hle_nvn.c` (`fps_present_cap`) | exposes the 30/60 fps toggle (`DM_FPS_TARGET`) in `launcher.json`; the game natively requests present interval 1 |
| `depth_mode zero` | [`game.tsv`](game.tsv) | matches `nvnDeviceSetDepthMode(near=0)` at boot |
| `shader_alpha_test on` | [`game.tsv`](game.tsv) | enables fixed-function alpha testing (fixes black bleachers, e.g. `CROWDSHADER 2a6e165f18afe061_b` with `SetAlphaRef 0.502`) |
| `pad_layout full` | [`game.tsv`](game.tsv) | dual-stick + D-pad controller layout |
| `mem_reserve 0x100000000`, `mem_alias 0x10000000`, `mem_stack 0x10000000`, `app_pool 0xCD500000`, `sys_resource 0x0`, `mem_used 0x5c00000` | [`game.tsv`](game.tsv) | 4 GB address block with `IsVirtualAddressMemoryEnabled` false (`sys_resource 0x0`) and rewritten-module floor |
| `romfs_marker PS4/ANIMATION/MLBSCENECORE.XBN`, `zip_store` | [`game.tsv`](game.tsv) | `DMROMFS1` archive (`75,375` files, `34.59 GB`) and uncompressed media/shader asset suffixes |

## Frame rate

- Native 60 fps: `main+0x4f5f9c` calls `nvnWindowBuilderSetPresentInterval(window, 1)`.
- `fps_target 60` in [`game.tsv`](game.tsv) surfaces `DM_FPS_TARGET` (`30=30 fps,60=60 fps`) in `launcher.json` via `fps_present_cap()` in `dm/gfx/nvn/hle_nvn.c`.
- Verified 1.0x real-time simulation speed at both 60 fps (`58.1–59.6 fps`) and `DM_FPS_TARGET=30` (`29.3–29.9 fps`).

## Rendering, shaders, and media

- **Shaders:** `1,869/1,869` shaders build with 0 failures on shader chain `29c0be4722e0` across shader groups `/NSW/=nsw /AND/=and /CROSS/=cross /PS4/=ps4 /FLUX/=flux /FRONTEND/=frontend /BOOT/=boot` (`.fxbnvn`).
- **Prewarm:** [`pso_manifest.tsv`](pso_manifest.tsv) ships `848` prewarm entries (`378` shaders, `430` render pipelines, `40` compute pipelines) recorded across title menus and multi-stadium gameplay (~0.05 s before frame 1).
- **Host/shader runtime:** Requires residency, aliasing, and fixed-function alpha-test (`shader_alpha_test on`) support in `dm/gfx/nvn/nvn_mtl.m`, `dm/gfx/nvn/nvn_obj.h`, `dm/gfx/nvn/hle_nvn.c`, `dm/gfx/nvn/nvn_capture.c`, `dm/gfx/nvn/nvn_capture.inc`, `dm/gfx/nvn/nvn_pso_skey.h`, `dm/gfx/tools/dmsh_build.py`, `dm/gfx/tools/dmsh_fetch.py`, and `dm/gfx/tools/dmsh_chain.h`.
- **Crowd pop-in fix:** Adapts 2D mip image views bound to compute `texture2d_array<float, access::write>` slots via `img_fit_type` / `img_binding` (`dm/gfx/nvn/nvn_mtl.m`, verified by `t_image_type`).
- **Player silhouette / cubemap storage fix:** Canonicalizes `CUBEMAP` to `(2D_ARRAY, depth=6)` and `CUBEMAP_ARRAY` to `2D_ARRAY` in `alias_key_for` (`dm/gfx/nvn/nvn_mtl.m`, `dm/gfx/nvn/nvn_capture.inc`, verified by `t_cube_alias`) so compute-written `128x128x6` `RG11B10F` IBL cubemaps share storage with sampled cubemaps across Globe Life Field (`ARI @ TEX`) and Citi Field.
- **RTTS CreatePlayer preview & face/head skin fix:** Syncs compute raw-block (`RG32UI`/`RGBA32UI`) writes into aliased `BC1`–`BC7` textures across dispatches and late-created BC aliases (`dm/gfx/nvn/nvn_mtl.m`, verified by `t_bc_img_alias`), and deswizzles initial-content textures directly from guest storage in `mtl_read_texels` when no host GPU texture exists yet so off-submit-thread CPU readbacks cannot poison `g_alias` with an all-zero texture (verified by `t_readback`).
- **Long-session in-game `SIGABRT` crash fix:** Deduplicates transient unfinalized `NVN_TEXTURE_TARGET_BUFFER` descriptors and `tbuf_as_2d` views in bounded LRU caches (`TBUF_CACHE_MAX=4096`, `TB2_CACHE_MAX=2048`), skips `g_tex_live` for buffer textures, and reports `0` residency bytes for buffer-backed views (`dm/gfx/nvn/nvn_mtl.m`, verified by `t_tbuf_cache`) so Metal's `IOGPUMetalResidencySet` does not overflow during extended gameplay.
- **Gamepad layout (`DM_PAD_LAYOUT`):** Defaults connected controllers to Xbox face-button labels (`A↔B`, `X↔Y`) via `dm/host/pad_layout.h` (`DM_PAD_LAYOUT=xbox|nintendo`, optional `DM_PAD_MAP=...`, verified by `t_pad_layout`).
- **Audio & cutscenes:** `.bik`/`.bk2` Bink movies (`CROSS/MOVIES`, 257 files; `.bik` 208, `.bk2` 529 total) and `.xvag`/`.bnk` audio (`NSW/AUDIO`, 880 files) using `nn::audio` and `nn::codec` (`HardwareOpusDecoder`). Unmuted CoreAudio verified on MacBook Pro Speakers at 48 kHz / 240 frames (`audio #0` 6-channel downmixed to stereo and `audio #1` `AudioRenderer` 2-channel, 0 underruns; secondary `audio #2` stays idle).
- **Smoke route:** [`smoke.tsv`](smoke.tsv) boots from the post-setup `run` save into Globe Life Field (`ARI @ TEX`).

## Stadium Creator (Switch build limitation)

Forensic analysis of Switch retail `main` (`e6b38d0aebf5f76cfe510f7b7e10f7de`) and `RomFS.img` shows Stadium Creator was stripped at build time on Nintendo Switch:

1. `FRONTEND.NSW` hides the `Stadium Creator` entry via `BranchOnPlatform` (`main+0x449c44`, returning `3` for Switch). Patching it to PS5 (`0`) exposes the button, which pushes UIScreen `0x9c5d7078` (`"CRAS"`).
2. UIScreen `0x9c5d7078` is absent from `FRONTEND.NSW` (253 screens), `FRONTEND.PS4` (253 screens), and `GAME.NSW` (64 screens), so `PushScreen` finds `NULL` (`0x77be34`) and falls back immediately to `[TitleLoadingScreen->GameModesMain (0)]`. (`GAME.NSW` retains only editor overlay stubs `[17] SC_StadiumProperties` and `[18] sc_Inventory`.)
3. `main` contains zero calls to `SetGameOption(0, 9)` (`0x15d43dc`), `ViewCreateAStadium` allocation (`[x19, #0x3a8]`) is omitted from `GameUI::Init()` (`0xd758c8..0xd75940`), and Switch RomFS omits `Audio/CRAS_EDITOR_PROPS_BIOMES.bnk`, `Audio/CRAS_PROPS_BIOMES.bnk`, `Audio/GameMenu_CRAS.bnk`, and `PS5/STADIUMS/CRAS/MSDFs/ifMSDF_*.dds`.
4. `StadiumSelect` (`0xb0fa18`) also gates Created Stadiums behind an active online UGC session (`[x0, #0x201] & 8`).

The official profile therefore keeps `main` free of binary cuts (`patches.py` is omitted).

## Building on Mac

```sh
python3 scripts/build_ipa_from_nsp.py "/path/to/MLB 2024" \
  -k "/path/to/prod.keys" --platform mac-app --show-fps --progress lines --allow-other-metal
```

Set `DM_FPS_TARGET=30` (or pick `30 fps` in the launcher) to cap at 30 fps while keeping 1.0x speed.
