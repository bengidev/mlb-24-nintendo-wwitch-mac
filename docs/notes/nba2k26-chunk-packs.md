# NBA 2K26: the RomFS chunk packs, and the 20,481 shaders inside them

**Game:** NBA 2K26 (`0100CBF022E18000`), RomFS image `RomFS.img` (`DMROMFS1`), NintendoSDK 19.3.11.
**State:** read offline. The shader split goes from 8 shaders (the run-time dump) to 20,481 from the RomFS, and it reproduces byte for byte.

## Summary

The game's 152,224 shader assets are zip members inside 33 chunk files of its RomFS, every one of them Oodle-compressed with a legacy compressor that the host's Oodle tool mode refuses. Decoding them through the game's own decoder, with fuzz safety off, gives 20,481 unique GLSLC programs: 18,659 pixel, 1,771 vertex, 50 compute, 1 geometry. The split reads them in 18 s with `J=8`.

## The container

`RomFS.img` has 93 root entries, all files: 33 chunks (`0A`, `0C`, `0E`, `0I` … `2O`, 72,982,672 to 4,125,151,420 bytes), 60 four-byte `00 00 00 00` placeholders (`0B`, `0D`, … `3N`) and `/chunkinfo.bin` (1,624 bytes, the chunk names and sizes).

A chunk is **a run of the game's zip archives written back to back**: 90,970 archives, 714,829 members in the retail image. Nothing marks the seams, and the central directory's offsets are relative to a base the container does not keep, so the archive has to be found from its end:

- `PK\x05\x06` at `e`; `cdsz` = u32 at `e+12`; the directory starts at `cstart = e − cdsz` and its `PK\x01\x02` entries walk exactly to `e`.
- The local headers and their members lie back to back in front of the directory with no gap, so `base = cstart − Σ(30 + name length + stored length)`; each member's data is at `base + lfh + 30 + namelen + extralen`. `base` is 0 for an archive at its container's start, 1,522,208 for `0A`'s (that chunk opens with a `bf b3 00 aa` table), and up to 1,024 more than the recorded offsets for some of `0C`'s.
- 29 chunks carry data of their own after their last archive (up to 46 MB), so the last end record is not near the end of the file: the reader steps back a MB at a time until one walks to its members. `PK\x05\x06` inside compressed data gives 3 false archives in the whole image, rejected because their directory does not walk.

Members are stored (145,861), Deflate (10,162), Oodle method 27 (535,331) and method 32 (23,475). Every `.shader` member is method 27 and its payload starts `8c 05`: byte 0 `0x8c`, byte 1's low 7 bits the compressor — 6 Kraken, 10 Mermaid/Selkie, 12 Leviathan — so **5 is a compressor older than Kraken**, which Oodle decodes only with fuzz safety off. The method-32 members start `8c 0c` (Leviathan).

## How the payload is decoded

By the game's own decoder, never by a guess: `dm/host/hle_oodle.c`'s tool mode (`DM_OODLE_SERVE=1`, one host per worker, `struct('<QQ', len, n)` then the bytes in, a u64 length and the bytes out), the same pattern `shader_split.py`'s `oodle()` uses for Trinity packs and `uepak.py`'s `OodleHost` for GFPAK. `pack_oodle` restarts a host that aborted and sends no more legacy streams once one is refused.

`dm/host/hle_oodle.c:143` passes `1` for fuzz safety, so **an unpatched host refuses all 152,224 streams**: `OODLE ERROR : Requested Fuzz Safety, saw a compressor that can't decode Safe`, then `[dm] game called nn::diag abort` and `sig=6`. Measured with a copy of the host whose `dec_run` passes `0` (one word: `mov w4,#1` `24 00 80 52` → `mov w4,#0` `04 00 80 52`); the split then reports 20,481 and prints no red line. Without it, it reports the 8 dumped shaders and one `[RED] the game's Oodle refused a stream of a compressor before Kraken (8C 05) …` line per pool worker.

A decoded member is one shader asset: `e8 1c 9e c6 | stage | control length | code length | 0 | 0 | control section | code area`, so `len == 0x18 + both`, the control section starts `34 12 76 98` and the code area `78 56 34 12` (`79 56 34 12` for compute) — the same pair the split's `check()` already validates. Each member holds one stage, and its name prefix (`VS` / `PS` / `CS` / `GS`) agrees with the decoded stage in all 20,472 keys whose first appearance is a member.

## Numbers

| | |
|---|---|
| `.shader` members | 152,224 in 32 of the 33 chunks (`0C` 65,367; the rest 1,255 to 3,734; `0A` has none) |
| compressed / decoded | 395,198,168 bytes / 1,154,667,424 bytes (2,281 to 46,057 each) |
| programs | 63,278 vertex, 88,895 pixel, 50 compute, 1 geometry |
| unique keys | **20,481** (18,659 pixel, 1,771 vertex, 50 compute, 1 geometry); the 8 dumped keys are among them |
| split | `shaders: 20481 …`, 20.5 s wall, `J=8`, 239 byte-range jobs; rerun into fresh tables gives a byte-identical `shader_map.tsv` / `shader_facts.tsv` / `shader_pairs.tsv` |
| package | `{cs,gs,ps,vs}_romfs.bin`, 196,267,393 bytes |

## What reads it

`dm/gfx/tools/shader_split.py`: `rompack_jobs` (one job per 32 MB range of a chunk, the file left to `zip_jobs` when it is a single archive), `pack_members` (the walk above), `rompack_shaders` (each range's archives, `.shader` members only), `pack_member` (stored / Deflate / `pack_oodle`), `pack_pairs` (the asset header into a program) and `pack_oodle` (the legacy-compressor host). Entry in `docs/reference/shaders.md`, game note in `dm/games/0100CBF022E18000/README.md`.

## Still unread

- The 29 chunks' trailing data: `0E` alone has 46,043,136 bytes after its last archive. It holds Oodle streams (`8c 05` × 274, `8c 0c` × 348 in `0E`) but no local header, central directory or member name, so nothing there can be keyed; `/chunkinfo.bin` does not reach it.
- 48 shaders carry a bindless handle pool (`<stage>_t2d|i2d|s_cb0_40000000`): the build describes them correctly (`kind` and element type, no slot — `dmsh_build.py` counts them as `a binding whose slot was not decoded`), and it is the decode that has to expand them. Six compute shaders of the user's run were refused for an image pool (`has no resolved slot number`); the image half is fixed, the 40 that also have texture and sampler pools wait for `tex_dyn_slots`. See [NBA 2K26: two shader gaps](nba2k26-shader-gaps.md).
- 17 programs the user's run reached are not in the map at all: the game compiles them at run time, so they need a `DM_NVN_SHDUMP` capture (same note).
- No PC pairing exists for this title, so `shader_pairs.tsv` is empty and only the control sections' facts (thread group, shared memory of the 50 compute shaders) are known.
