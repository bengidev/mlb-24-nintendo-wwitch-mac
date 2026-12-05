# A Mac app that builds its shader library on the first launch

`dm/mac/pack_app.py` has two ways to give a Mac app its shaders. The old way, `--msl <library>`, packs every library file: for NBA 2K26 (`0100CBF022E18000`) that is 43,236 files and 494 MB of `.metallib`, `.json` and `.tsv`. The new way, `--shader-pkg <package>`, packs the shader split's own output instead (the `*_romfs.bin` files `dm/gfx/tools/shader_split.py` writes, 187 MB for NBA 2K26) plus the tools that translate them (14 MB), and the app builds the library on the player's Mac the first time it starts: into `~/Library/Caches/nxnative/<title ID>/`, once per game version, with a progress window, and it never builds it again on that machine.

The difference matters because a game's whole shader library is far larger than the code that makes it, the build has to happen per chain version anyway, and the player's Mac is the machine that will run the Metal compiler in the end ([A Mac app](../development.md#a-mac-app)).

## What the app carries

```
Contents/Resources/
  dm/shader/pkg/          the split's package: <stage>_romfs.bin for every stage the profile's shader_map.tsv names
  dm/shader/tree/dm/      a partial checkout: what dmsh_chain.version() hashes, so the app's build is the chain the app was packed with
    gfx/tools/            dmsh_build.py and its modules, dmsh_xlate_bin/ (the translator), spirv_cross_bin/, dmsh_chain.lock
    gfx/nvn/dmsh_abi.h, gfx/nvn/dmsh_chain.h
    ios/tools/ios_metal.py
    games/game.py         the profile reader (DM_GAMES_DIR finds the cache's copy of the profile)
    games/<title ID>/     the profile's tables, byte for byte
```

`Resources/msl/` is absent in this mode, so the host has no library to read until the preparation has run. `pack_app.py` copies the tree from its own checkout rather than from a list of names: `dmsh_chain.FILES` is the chain that must match at run time, and `verify_shader_tree()` runs the bundled copy's `dmsh_chain.version()` and stops the pack when it differs from the checkout's `dm/gfx/nvn/dmsh_chain.h`.

## The cache

```
~/Library/Caches/nxnative/<title ID>/
  complete.tsv            the stamp: chain, game, keys, inputs, profile digest, time; written last (tmp + rename)
  b-<chain>/              the library: <key>_b.metallib, <key>_b.json, <key>_b.metal, _b_build.json, inputs.tsv
  games/<title ID>/       the profile's tables, copied from the bundle; c1_full.tsv and cb_extent.tsv are written here, beside the shader_map.tsv
  cas/                    dmsh_build.py's compile cache (DMSH_CAS default): a Metal library per (MSL, compiler) pair
  build.log               the build's own output, kept for the failure window and for a bug report
```

`dm/host/front_mac.m` (`sp_prepare`) points the host at this folder: `DM_MSL_DIR` is the cache root (the host appends `/b-<chain>`, as `nvn_mtl.m` documents) and `DM_NVN_SHMAP` is `<cache>/games/<title ID>/shader_map.tsv`, so the host reads the `c1_full.tsv` and `cb_extent.tsv` the build just wrote and not the bundle's copies, which may name another chain.

A launch that finds a stamp the cache deserves does nothing: no window, the game starts as before. `sp_cache_ok` requires all of

- `complete.tsv` with this chain, this game and this profile digest (a repack with other tables prepares again);
- `b-<chain>/inputs.tsv` with the profile's inputs digest (`dmsh_chain.inputs`);
- `<cache>/games/<title ID>/c1_full.tsv` naming the same stamp, when it exists;
- at least as many `<key>_b.metallib` files as the map has keys (`<key>_bp.metallib` does not count).

Otherwise `complete.tsv` is removed before anything is built, so a half-written library is never trusted: an interrupted preparation (a cancel, a crash, a power loss) leaves libraries but no stamp, and the next launch prepares again — the library files make that run cheap, but it runs.

## The window

A 560-point window titled `Preparing <game>`, with a headline, a phase line, a bar, `N of M libraries`, and `elapsed … · about … left`. The build prints nothing until it ends, so the progress comes from the files it writes: `b-<chain>` is rescanned every 0.75 s while the child runs (`_b.metallib` count against the key count), which is why the phase text names compiling rather than guessing a finer step.

`Cancel` sends SIGTERM to the build's process group (the translator and Metal compiler are its children, so they stop too), waits up to five seconds, then sends SIGKILL, and shows a summary that says the library was not written. `Quit` and `Continue` appear on the summary: Continue starts the game with what there is, which is the failure the host already knows (a draw whose key has no library is logged `[RED] failed to load shader …` and dropped, so its panel is black).

The failure summary says it in the player's words: how many of how many shaders could not be compiled, that a panel drawn with one of them stays black, the first missing key, the build's own `[RED]`/`note:` lines, and where the log is. The preflight before the build names the three things the player may lack and what to install: a Python 3.9 or later (`xcode-select --install`), the .NET 10 runtime for the translator (`brew install --cask dotnet-sdk`), and the Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`).

`.NET` and the Metal toolchain are the same prerequisites `scripts/build_ipa_from_nsp.py` already imposes when it builds the shaders on a player's Mac; the app adds no fourth engine. Python is found as `DM_PYTHON`, then `python3` on `PATH`, then `/usr/bin/python3`, and the window's log line names which one it found. No interpreter is embedded in the bundle: a relocatable CPython framework measured 80 MB with nested Mach-O files that `pack_app.py`'s two-step `codesign` cannot sign without `--deep`, which would sign them with the app's own entitlements instead of their own.

## Measurements

On the maintainer's Mac (Apple silicon, macOS 26.6, Xcode 27.1's Metal compiler), NBA 2K26, chain `8e52e2292032`, 20,481 keys:

| | `--msl` | `--shader-pkg` |
|---|---|---|
| shader payload in the app | 43,236 files, 494 MB | 9 files, 187 MB + 14 MB of tools |
| first launch | 0 s | 3 min 12 s with the compile cache present, about 27 min without one |
| disk on the player's Mac | 0 (the files are in the app) | 1.7 GB library + 2.1 GB compile cache |

The 3 min 12 s is the app's own log line (`shader library complete after 3:12`), with `DMSH_CAS` pointed at a copy of a build's compile cache, so the Metal compilations were clones. The 27 min is the same chain's cold build in the checkout, 20,481 libraries at the default `J=8` (`b-8e52e2292032/inputs.tsv` written at 14:29:55, nine thousand of its libraries compiled from 14:04:07 on, the rest cloned from the compile cache as it filled). The two tables (`c1_guard.py`, `cb_extent.py`) run after the libraries and took about 50 s.

The compile cache is what makes a rebuild after a cancellation or a cache clear cheap; it is also half of the disk the cache takes. A build without it on a player's Mac pays the full 27 minutes once.

## How it was verified

The app was packed into `/tmp/apptest/NBA 2K26.app` from the build folder of NBA 2K26 with `--shader-pkg`, started from Finder, and its log read. The three launches:

1. no stamp: the progress window appeared, the build ran, the summary said `20,481 shader libraries in 3:12`, and the host then logged `shader library stamp: game 0100CBF022E18000, inputs bb79de80f1ca` and `failed to load shader` never;
2. a stamp that did not match (a deleted `complete.tsv`): the window appeared again and the build ran again, from the libraries already there;
3. a matching stamp: no window, and `front end: shader library complete (20481 keys, chain 8e52e2292032, …); the host reads it from /Users/…/Library/Caches/nxnative/0100CBF022E18000`.

`dm/tools/tests/test_pack_shader_pkg.py` tests the packer's gate for both ways, the tool tree it bundles (including that the bundled copy reports the same chain), and — because the window itself needs a Mac session — the stamp's contract in `dm/host/front_mac.m` as source: the stamp follows the verification and the tables, is written through a temporary file and `rename`, is removed before a build, and the fast path checks the stamp, `inputs.tsv`, the tables' header and the files.
