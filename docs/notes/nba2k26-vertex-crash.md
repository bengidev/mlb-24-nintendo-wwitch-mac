# NBA 2K26: SIGSEGV in the AGX driver on the first draw of the 4× multisample scene

**Game:** NBA 2K26 (`0100CBF022E18000`), Mac host, `DM_WINDOW=1`, `DM_PSO_MTL4` default (Metal 4 pipelines).
**State:** root-caused and fixed in `dm/gfx/nvn/nvn_mtl.m`. The crash was a port bug, not a driver bug.

## Summary

The first draw of the 1212-draw 4× multisample scene sampled a texture through a format view for the first time. Giving that texture `MTLTextureUsagePixelFormatView` copies it, the copy runs in the copy encoder, and opening the copy encoder ends the render pass the draw was encoding into. The draw kept its encoder pointer and went on to call `drawPrimitives:vertexStart:vertexCount:` on an ended Metal 4 encoder, whose AGX context is already released — the driver dereferences a NULL context and the process dies with `SIGSEGV` at `addr=0x7bc`.

It was never a vertex fetch problem. The fault is in the driver's own method prologue, before it looks at any attribute, buffer or pipeline.

## Symptom

```
[dm] CRASH sig=11 addr=0x7bc pc=-[AGXG13XFamilyRenderContext_mtlnext drawPrimitives:vertexStart:vertexCount:]+0x40 lr=draw_+0x95bc sp=0x12ca9ef10
```

- Exit 139, within seconds of starting a fresh run: frame 52, pass 105, the first of 1212 draws of the scene submission (program pair `f3fc17069722bc1b` / `4dd21f4dfb67b3a5`, `MTLPrimitiveTypeTriangle`, 6 vertices, 4× MSAA).
- Last `DM_X_DRAWLOG` line before the fault (`enc2.log:1029`):
  `DRAW f52 n105 pass 105 vs f3fc17069722bc1b fs 4dd21f4dfb67b3a5 prim 4 cnt 6 first 0 inst 1 bi 0 pull 0 nattr 3 pvattr 3 piattr 0 samples 4 …`
- No validation message: `MTL_DEBUG_LAYER=1` reports nothing for it (Metal 4 does not check this), and the port's own red lines say nothing about that draw — the run's red lines are the workspace's shader-library stamp warnings, present before and after the fix. The registry, program and pipeline the draw used were all valid; the draw looked well-formed from every side the port can see.

## Where it faulted

Registers at the fault: `x0` = the render encoder, `x2=3` (`MTLPrimitiveTypeTriangle`), `x3=0` (vertexStart), `x4=6` (vertexCount), so the receiver and arguments were the ones the port meant to pass.

The disassembly of `-[AGXG13XFamilyRenderContext_mtlnext drawPrimitives:vertexStart:vertexCount:]` around the fault (`vm_read_overwrite` of the code at `pc-0xc0`, then `.long` per instruction through `llvm-objdump`):

```
a8: mov  x19, x0
b0: ldrsw x24, [x8, #0xfac]      ; cached ObjC ivar offset = 0x68
b4: add  x8, x0, x24
b8: ldr  x21, [x8]               ; x21 = *(self+0x68)  == 0   <- the AGX context is NULL
bc: add  x25, x21, #0x2000
c0: ldr  w8, [x21, #0x7bc]       ; <== FAULTING INSTRUCTION, fault address 0x7bc
c4: str  w8, [x21, #0x7c0]
```

The encoder's internal context object (`self+0x68`, used further at `+0x234`, `+0x7c0`, `+0x2508`, `+0x28e8`) is NULL because the encoder had already been ended — an ended Metal 4 encoder no longer owns a command context, and nothing in Metal 4 rejects a draw on it.

## Root cause

Verified chain, all in `dm/gfx/nvn/nvn_mtl.m`:

1. `draw_` opens the pass and captures the encoder: `id<MTLRenderCommandEncoder> en = rp_begin_ex(mode);` (`nvn_mtl.m:8977`).
2. The draw binds its arguments, after the pass is open: `if (pr->sh[1] && !S.rast_discard) encode_args(en, pr->sh[1], 1, 0);` (`nvn_mtl.m:9052`).
3. `encode_args_` sampled-texture branch (`nvn_mtl.m:6572`) takes the texture ID from the draw's slot table (`tex_slot_h(S.tex[stage], S.img[stage], reg)`), then `tex_fast_rid(tid, &tv)` → cache miss → `tex_by_id(tid)` (`nvn_mtl.m:4105`).
4. `tex_by_id` finds the view needs `MTLTextureUsagePixelFormatView` on the base texture (`nvn_mtl.m:4155-4156`):
   `if (r.v.set_format && tex_need_pfv(base.pixelFormat, (MTLPixelFormat)pf) && !(base.usage & MTLTextureUsagePixelFormatView)) { base = tex_upgrade_pfv(&rp->t, base, (MTLPixelFormat)pf); sg = g_ser_gen; }`
5. `tex_upgrade` (`nvn_mtl.m:1839`) copies the texture into a replacement that has the usage, and the copy needs a copy encoder: `id<MTL4ComputeCommandEncoder> b = backing ? nil : blit();`
6. `blit()` (`nvn_mtl.m:1010`) → `blit_raw()` (`nvn_mtl.m:974`): `blit_note(); if (enc_open()) g_blit_splits++; rp_end();`
7. `rp_end()` (`nvn_mtl.m:3062`) → `enc_r_end_pass(g_enc)` (`nvn_mtl.m:910`) → `[e endEncoding]`, then `g_enc = nil`.
8. `draw_` keeps encoding on its stale `en`: the draw chain reaches `enc_r_draw(en, …)` and the driver faults on the released context.

The encoder log (temporary `DM_X_ENCLOG` instrumentation, `enc2.log:1022-1029`) shows the pass dying between the two `encode_args` calls, i.e. inside the draw's own fragment-stage binding:

```
draw-args-vs done pass 103 en 0x7b47cd4700 live 0x7b47cd4700
texupgrade enter ser=590 base 0x7b471e6f80 view_pf 193
ENC end 0x7b47cd4700 cb 0x7b47803700 pass 103
ENC begincopy pass 103 cb 0x7b47803700 enc 0x7b46757840
texture upgraded to allow format views ser=590 base format 211 → view format 193 (upgrades=1)
draw-args-fs done pass 103 en 0x7b47cd4700 live 0x0
[dm] CRASH sig=11 addr=0x7bc pc=-[AGXG13XFamilyRenderContext_mtlnext drawPrimitives:vertexStart:vertexCount:]+0x40
```

### Which texture, and why that draw

Serial 590 is `MTLPixelFormatASTC_8x6_LDR` (211) sampled through its `MTLPixelFormatASTC_8x6_sRGB` view (193) — the game called `nvnTextureViewSetFormat` on it. Metal hands out an sRGB view of a linear texture without the format-view usage only for the pairs in `g_pfv_srgb` (`nvn_mtl.m:1577`: RGBA8, BGRA8, BC1, BC2, BC3, BC7), so `tex_need_pfv` (`nvn_mtl.m:1585`) returns 1 for the ASTC pair and the texture is upgraded on first use (`upgrades=1` in the log, once per process).

That first use happens in the 4× multisample scene, whose draw is the first to sample the texture — hence the crash looked like "vertex layout plus multisample pipeline" (see below), when it is really "first draw that samples a format-view texture while its pass is open".

### Why this hazard was not caught before

The port already knows this shape and defends against it for the other two binding classes:

- Images: `image_prepare(NvProg *pr, unsigned stages)` (`nvn_mtl.m:6385`) upgrades an image binding **before the pass opens**; its comment says "An image bind may follow rendering into a texture created without IMAGE; upgrading it inside encode_args would copy out of an attachment while its render pass was still open."
- Render-target views: `attach` keeps a view of the view's format and upgrades the base beforehand (`docs/reference/rendering.md`, "Render-target views that change the format").

Sampled format views had no pre-resolve. A pre-resolve cannot work for them either: the texture a sampled slot reads is the draw's own state (`S.tex[stage][reg]`, set by `nvnDrawTextureSetTexture`; a `TEXU` handle is read out of a uniform buffer at bind time), not something the program's binding table names, so it is only known inside `encode_args`. An attempt at a `sample_view_prepare()` that walked the program's static slots never fired in a run that crashed, while a marker in the `tex_by_id` upgrade branch did (`tex_by_id upgrade tid=16380 pass 109`).

## Fix

`draw_`, right after the two `encode_args` calls (`nvn_mtl.m:9053-9072`): if the encoder it captured is no longer the live one, end whatever pass is open and encode the draw again in a fresh pass.

```c
if ((__bridge void *)g_enc != (__bridge void *)en) {
    static int depth, noted;
    if (depth < 8) {
        if (!noted++) MLOG("a draw's texture binding ran a texture upgrade, which ended its render pass: the draw is encoded again in a new pass");
        depth++; if (g_enc) rp_end(); draw(dw, di); depth--; return;
    }
    RED_ONCE(122, "a draw's render pass ended in the middle of its binding (a texture upgrade) and it was not restarted: the draw is skipped");
    return;
}
```

- **Why re-encoding is correct, not just safe:** the upgrade is once per texture, and the replacement texture carries the usage, so the retry's binds perform no copy and end no pass. The retry terminates.
- **Why not pre-resolve:** above — the texture ID is not known before the draw's binding.
- **Cost:** one discarded pass per upgraded texture, once per process. In these runs: `upgrades=1`, one retry, at frame 52 of a 4-hour-capable run.
- The same restart idiom is already used a few lines below for a render-target range change: `if (g_rt_range_active && …) { rp_end(); draw(dw, di); return; }`.
- `depth < 8` bounds a repeated split; `RED_ONCE(122)` reports a draw that had to be dropped instead of retried forever.

The guard covers every split between `rp_begin_ex` and that line, which is where all binding-time copies happen. Splits that the draw path triggers itself (index conversion, wide-index expansion, indirect argument pools, inline uniform updates) already end the pass *before* `en` is captured (`if (g_enc) { … rp_end(); }` earlier in `draw_`), so they are unaffected.

## Verification

Build and run recipe for every run below: `make -C dm/host GAME=0100CBF022E18000 dmhost` (0 errors), then `rm -f $W/tools/dmhost && cp dm/host/dmhost $W/tools/dmhost` (a fresh inode — overwriting in place yields `SIGKILL (Code Signature Invalid)` on every later run), then `cd $W/run && ./boot.sh <log> <secs> [VAR=val …]`.

| run | build | result |
| --- | --- | --- |
| `enc1.log`, `enc2.log`, `pso0.log` | before the fix | `CRASH sig=11 addr=0x7bc`, 105 draws, frame 52, exit 139 |
| `fix1.log` (90 s, `DM_X_ENCLOG=1 DM_X_DRAWLOG=1`) | with the fix + instrumentation | no crash; 602121 draws, pass 24498, frame 2783 at cutoff; the retry and the upgrade appear at `fix1.log:1059-1062` |
| `fix2.log` (30 s, `DM_X_ENCLOG=1`) | with the fix + instrumentation | no crash |
| `fix3.log` (45 s, no instrumentation) | with the fix | no crash; `texture upgraded … (upgrades=1)` at `fix3.log:152`, the retry line at 153, frame 2400 at exit, `graceful exit` |
| `fix4.log` (90 s, no instrumentation) | with the fix | no crash, frame 5100, `graceful exit` |
| `soak1.log` (240 s, no instrumentation) | with the fix | no crash; 14100 frames (≈59 fps), `graceful exit` at the 240 s cap, the same one-time upgrade and one retry |
| `fix5.log` (45 s, no instrumentation) | rebuilt after a comment-only edit | no crash, frame 2400, one upgrade (`fix5.log:150`), one retry (`fix5.log:151`), `graceful exit` |
| `final.log` (40 s) | final source, all temporary switches removed | 0 crashes, frame 2100, one upgrade (`final.log:159`), one retry (`final.log:160`), `RED_ONCE(122)` never fires, `graceful exit` |

The retry fires at frame 52 — exactly the draw that used to die — and never again: the fix costs one pass in the whole run. The docs tests pass with the reference entry and the regenerated index (`python3 -m unittest dm.tools.tests.test_docs`).

## What did not matter (and why it looked like a vertex bug)

None of these changed the fault, all measured at `addr=0x7bc`, `pc=drawPrimitives+0x40`:

`DM_PSO_HYBRID=0`, `DM_PSO_PREDICT=0`, `DM_PSO_PULL_ALL=1`, `DM_PSO_MTL4=0`, `DM_NVN_DEFER=0`, `DM_NVN_CUT=0`, `DM_NVN_SLICE_MERGE=0`, `DM_NVN_SKIP_FS=1`, `DM_NVN_VBUF_CACHE=0`, `DM_X_PV30=1`, `DM_X_F4=1`, `DM_X_SLOT30=1`.

- `DM_PSO_MTL4=0` (base `MTLDevice` pipelines instead of Metal 4 specialization) crashes identically, so the fault is not in pipeline specialization.
- `DM_X_NOATTR=1` (every vertex attribute replaced by a `Float4`/stride-16 dummy) made the crash disappear for the 339 frames it was run. That is not a fix: it changed which draws ran first and therefore which draw first bound the view with a pass open. The hazard is latent in any run that samples a format-view texture.
- The per-vertex-layout knobs (`PV30`, `F4`, `SLOT30`) all crash, so vertex fetch is not the trigger — consistent with the disassembly, where the driver faults on the encoder's context before reading any vertex state.

## Temporary instrumentation (all removed)

Mine, from this investigation:

- `dm/gfx/nvn/nvn_mtl.m`: a `// ---- DM-X-ENCLOG (temporary instrumentation, remove)` block (its own `g_stat_pass`/`g_stat_draw` forward declarations, an `enclog_on()` `getenv("DM_X_ENCLOG")` check and an `ENCLOG(...)` macro printing `[dm] [nvn-mtl] ENC …` to stderr), plus markers in `m4_end`, `enc_r_begin_pass`, `enc_r_begin`, `enc_b_begin`, `tex_upgrade`, three places in `draw_` and the `tex_by_id` upgrade branch, and an extra `enc %p cb %p` field in the `DM_X_DRAWLOG` line.
- `dm/host/crash.c`: a `// ---- DM-X-CODEDUMP (temporary instrumentation, remove)` block that printed 56 `[dm] CODE <addr> w0 w1 w2 w3` rows from `pc-0xc0`.

From the earlier phases of the same hunt, also removed at the end: `DM_X_DRAWLOG` (the one-line-per-draw dump), `DM_PSO_SAMPLES` (pass, pipeline, attribute and base-layout prints) and the `DM_X_NOATTR` / `DM_X_PV30` / `DM_X_F4` / `DM_X_SLOT30` vertex-descriptor overrides. `grep -rn "DM_PSO_SAMPLES\|DM_X_NOATTR\|DM_X_PV30\|DM_X_F4\|DM_X_SLOT30\|DM_X_DRAWLOG\|ENCLOG" dm/` is empty afterwards.

Re-adding the encoder log is the cheapest way to see this class of bug again: it prints every encoder begin and end with the pass number, so a draw's `en` can be compared against the live `g_enc`.

Disassembly recipe used for the faulting method: `vm_read_overwrite` the words at `pc-0xc0`, emit `.text` / `.globl _code` / `_code:` plus one `.long 0x<word>` per instruction into `/tmp/code.s`, `clang -arch arm64 -c`, then `llvm-objdump --disassemble` (it cannot read a raw binary; `xcrun llvm-mc` is not installed).

## Follow-ups

- The entry is in `docs/reference/rendering.md` ("A sampled format view's upgrade ends the draw's own pass"), and `docs/agents/symptoms.md` is regenerated (`python3 dm/tools/docs_symptoms.py`, `--check` passes; `python3 -m unittest dm.tools.tests.test_docs` passes).
- `dm/games/0100CBF022E18000/README.md` could carry a one-line pointer to this note under its port status; left out to keep this change to the mechanism.
- Earlier phases of this investigation left behavior changes in `dm/gfx/nvn/nvn_mtl.m` that are not part of this fix and not instrumentation: `bind_vbufs` binds the shared zero buffer to every stream the pipeline names but the draw binds nothing for (a 64-byte buffer grew to 1 MiB), `pso_build_ex` copies the base's sample count / vertex descriptor / topology / alpha-to-coverage onto the specialization descriptor before specializing the colour attachments, a no-fragment stub shader keeps depth-only pipelines on the Metal 4 path (`pso_desc4` returns nil for them), and `RED_ONCE(98)` reports a pipeline built through the `MTLDevice`. None of them alone stopped this fault; they are worth a separate review, and the vertex-descriptor copy is the one that made the classic `vertexBuffer.0: No argument table set for Vertex stage` assert go away.
- Any other helper that ends the pass from inside a draw's binding would be covered by the same guard, but only up to the guard line. The shape to watch for: code that calls `blit*()`, `rp_end()` or any `tex_upgrade*()` reachable from `encode_args`.
