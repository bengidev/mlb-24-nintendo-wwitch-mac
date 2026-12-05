// NVN fixed-function alpha test (nvnColorStateSetAlphaTest + nvnCommandBufferSetAlphaRef):
// verifies all 8 NVNalphaFunc predicates, NaN handling, buffer(30) state binding, depth-write suppression on discard, and end-to-end hle_nvn OP_ALPHA_REF recording + mtl_exec replay.
#include "../nvn/nvn_mtl.m"
#include "../nvn/nvn_protos.h"
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

typedef struct { const char *name; void *fn; const char *why; } test_force_ent;

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

int main(void) { @autoreleasepool {
    mtl_init();
    NSError *err = nil;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v_main(uint vid [[vertex_id]]) {\n"
        "    float2 p = float2((vid << 1) & 2, vid & 2);\n"
        "    return float4(p * 2.0 - 1.0, 0.25, 1.0);\n"
        "}\n"
        "struct FragOut { float4 c [[color(0)]]; };\n"
        "fragment FragOut f_main(float4 pos [[position]]) {\n"
        "    FragOut out;\n"
        "    int idx = clamp(int(pos.x), 0, 3);\n"
        "    float a = idx == 0 ? 0.0f : idx == 1 ? 0.502f : idx == 2 ? 1.0f : as_type<float>(0x7fc00000u);\n"
        "    out.c = float4(0.25f, 0.5f, 0.75f, a);\n"
        "    return out;\n"
        "}\n"
        "struct dm_alpha_t { uint func; float ref; };\n"
        "static inline bool dm_alpha_pass(uint f, float a, float r) {\n"
        "    switch (f) {\n"
        "        case 1: return false; case 2: return a < r; case 3: return a == r; case 4: return a <= r;\n"
        "        case 5: return a > r; case 6: return a != r; case 7: return a >= r; default: return true;\n"
        "    }\n"
        "}\n"
        "fragment FragOut f_alpha(float4 pos [[position]], constant dm_alpha_t& dm_at [[buffer(30)]]) {\n"
        "    FragOut out;\n"
        "    int idx = clamp(int(pos.x), 0, 3);\n"
        "    float a = idx == 0 ? 0.0f : idx == 1 ? 0.502f : idx == 2 ? 1.0f : as_type<float>(0x7fc00000u);\n"
        "    out.c = float4(0.25f, 0.5f, 0.75f, a);\n"
        "    if (!dm_alpha_pass(dm_at.func, out.c.w, dm_at.ref)) discard_fragment();\n"
        "    return out;\n"
        "}\n";
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:src options:nil error:&err];
    CHECK(lib != nil, "alpha-test synthetic shaders compile");
    if (!lib) { fprintf(stderr, "%s\n", err.localizedDescription.UTF8String); return 1; }

    NvShader *vs = [NvShader new], *fs = [NvShader new];
    vs->fn = fn4_note([lib newFunctionWithName:@"v_main"], lib, @"v_main", nil); vs->stage = 0;
    strlcpy(vs->key, "alpha_vs", sizeof vs->key);
    fs->fn = fn4_note([lib newFunctionWithName:@"f_main"], lib, @"f_main", nil);
    fs->fn_a = fn4_note([lib newFunctionWithName:@"f_alpha"], lib, @"f_alpha", nil);
    fs->stage = 1; fs->rf.color_known = 1; fs->rf.color_mask = 1;
    strlcpy(fs->key, "alpha_fs", sizeof fs->key);
    NvProg *pr = [NvProg new]; pr->sh[0] = vs; pr->sh[1] = fs;
    prog_t pg = {.magic = MAGIC('P', 'R', 'O', 'G'), .serial = 99701, .nstage = 2};
    serial_put(pg.serial, pr);

    // Check hle_nvn ColorStateSetAlphaTest + SetAlphaRef recording via nvnBootstrapLoader.
    unsigned long fsz = 0;
    const test_force_ent *fe = (const test_force_ent *)getsectiondata(&_mh_execute_header, "__DATA", "swforce", &fsz);
    void *(*boot)(const char *) = NULL;
    for (unsigned long i = 0; fe && i < fsz / sizeof *fe; i++) if (!strcmp(fe[i].name, "nvnBootstrapLoader")) { boot = fe[i].fn; break; }
    PFNNVNDEVICEGETPROCADDRESSPROC gpa = boot ? (PFNNVNDEVICEGETPROCADDRESSPROC)boot("nvnDeviceGetProcAddress") : NULL;
    NVNdevice dev = {0};
    PFNNVNCOLORSTATESETDEFAULTSPROC pSetDefaults = gpa ? (PFNNVNCOLORSTATESETDEFAULTSPROC)gpa(&dev, "nvnColorStateSetDefaults") : NULL;
    PFNNVNCOLORSTATESETALPHATESTPROC pSetAlphaTest = gpa ? (PFNNVNCOLORSTATESETALPHATESTPROC)gpa(&dev, "nvnColorStateSetAlphaTest") : NULL;
    PFNNVNCOLORSTATEGETALPHATESTPROC pGetAlphaTest = gpa ? (PFNNVNCOLORSTATEGETALPHATESTPROC)gpa(&dev, "nvnColorStateGetAlphaTest") : NULL;
    PFNNVNCOMMANDBUFFERSETALPHAREFPROC pSetAlphaRef = gpa ? (PFNNVNCOMMANDBUFFERSETALPHAREFPROC)gpa(&dev, "nvnCommandBufferSetAlphaRef") : NULL;
    CHECK(pSetDefaults && pSetAlphaTest && pGetAlphaTest && pSetAlphaRef, "alpha-test NVN entry points resolved");
    uint8_t hle_rec[64] = {0};
    cmd_t cm = {.magic = MAGIC('C', 'M', 'D', 0), .recording = 1, .cur = hle_rec, .end = hle_rec + sizeof hle_rec, .begin = hle_rec};
    pSetAlphaRef((NVNcommandBuffer *)&cm, 0.502f);
    op_hdr hh; p_alpha_ref har; memcpy(&hh, hle_rec, 8); memcpy(&har, hle_rec + 8, sizeof har);
    CHECK(hh.op == OP_ALPHA_REF && hh.size == 16 && har.ref == 0.502f, "hle_nvn SetAlphaRef records OP_ALPHA_REF payload");

    tex_t ctex = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 99702};
    ctex.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA32F, .width = 4, .height = 1, .depth = 1, .levels = 1, .samples = 1};
    tex_t dtex = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 99703};
    dtex.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_DEPTH32F, .width = 4, .height = 1, .depth = 1, .levels = 1, .samples = 1};
    mtl_tex_init(&ctex); mtl_tex_init(&dtex);
    id<MTLTexture> c_mtl = tex_mtl(&ctex), d_mtl = tex_mtl(&dtex);
    CHECK(c_mtl != nil && d_mtl != nil, "color and depth targets created");

    id<MTLBuffer> c_out = [g_dev newBufferWithLength:4 * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> d_out = [g_dev newBufferWithLength:4 * 4 options:MTLResourceStorageModeShared];
    res_add(c_out); res_add(d_out);

    // Expected pass mask per NVNalphaFunc (1..8) for pixels {0.0, 0.502, 1.0, NaN} with ref=0.502:
    const int want[9][4] = {
        {0, 0, 0, 0},
        {0, 0, 0, 0}, // 1: NEVER
        {1, 0, 0, 0}, // 2: LESS
        {0, 1, 0, 0}, // 3: EQUAL
        {1, 1, 0, 0}, // 4: LEQUAL
        {0, 0, 1, 0}, // 5: GREATER
        {1, 0, 1, 1}, // 6: NOTEQUAL (NaN != 0.502 is true)
        {0, 1, 1, 0}, // 7: GEQUAL
        {1, 1, 1, 1}, // 8: ALWAYS
    };

    uint8_t cmds[4096];
    for (int func = NVN_ALPHA_FUNC_NEVER; func <= NVN_ALPHA_FUNC_ALWAYS; func++) {
        NVNcolorState ncs; pSetDefaults(&ncs); pSetAlphaTest(&ncs, (NVNalphaFunc)func);
        CHECK(pGetAlphaTest(&ncs) == (NVNalphaFunc)func, "ColorState AlphaTest setter/getter round-trip");

        size_t used = 0;
        #define EMIT(OP, X) do { size_t z = (8 + sizeof(X) + 7) & ~7ull; op_hdr h_ = {OP, (uint32_t)z}; memcpy(cmds + used, &h_, 8); memcpy(cmds + used + 8, &(X), sizeof(X)); used += z; } while (0)
        p_set_rt rt = {.n = 1}; rt.color[0] = &ctex; rt.depth = &dtex; EMIT(OP_SET_RT, rt);
        p_viewports vp = {.n = 1}; vp.v[0][2] = 4.0f; vp.v[0][3] = 1.0f; EMIT(OP_VIEWPORTS, vp);
        p_scissor sc = {0, 0, 4, 1}; EMIT(OP_SCISSOR, sc);
        p_clear_color cc = {.index = 0, .mask = 15, .rgba = {0.9f, 0.8f, 0.7f, 0.6f}}; EMIT(OP_CLEAR_COLOR, cc);
        p_clear_ds cd = {.depth = 0.9f, .depth_mask = 1}; EMIT(OP_CLEAR_DS, cd);
        p_bind_program bp = {&pg, 3}; EMIT(OP_BIND_PROGRAM, bp);
        p_bind_state st_col = {.kind = 1}; memcpy(st_col.bytes, &ncs, sizeof(color_st)); EMIT(OP_BIND_STATE, st_col);
        chmask_st chm = {.mask = 0xffffffffu}; p_bind_state st_chm = {.kind = 2}; memcpy(st_chm.bytes, &chm, sizeof chm); EMIT(OP_BIND_STATE, st_chm);
        ds_st dss = {.dt = 1, .dw = 1, .df = NVN_DEPTH_FUNC_ALWAYS}; p_bind_state st_ds = {.kind = 5}; memcpy(st_ds.bytes, &dss, sizeof dss); EMIT(OP_BIND_STATE, st_ds);
        p_alpha_ref ar = {.ref = 0.502f}; EMIT(OP_ALPHA_REF, ar);
        p_draw dr = {.prim = 4, .first = 0, .count = 3, .instances = 1}; EMIT(OP_DRAW, dr);
        op_hdr endh = {OP_END, 8}; memcpy(cmds + used, &endh, 8);
        #undef EMIT

        mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
        mtl_exec(cmds);
        rp_end();
        id<MTL4ComputeCommandEncoder> b = blit();
        enc_b_copy_texture_buffer(b, c_mtl, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(4, 1, 1), c_out, 0, 64, 64);
        enc_b_copy_texture_buffer(b, d_mtl, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(4, 1, 1), d_out, 0, 16, 16);
        uint64_t f = mtl_sub_commit();
        CHECK(mtl_wait(f, 5000000000ull), "alpha-test draw waits cleanly");
        CHECK(!mtl_last_commit_error(), "alpha-test draw has no Metal error");

        const float *cp = c_out.contents, *dp = d_out.contents;
        int row_ok = 1;
        for (int x = 0; x < 4; x++) {
            float exp_r = want[func][x] ? 0.25f : 0.9f;
            float exp_g = want[func][x] ? 0.50f : 0.8f;
            float exp_b = want[func][x] ? 0.75f : 0.7f;
            float exp_d = want[func][x] ? 0.25f : 0.9f;
            int cok = fabsf(cp[x * 4 + 0] - exp_r) < 1e-4f && fabsf(cp[x * 4 + 1] - exp_g) < 1e-4f && fabsf(cp[x * 4 + 2] - exp_b) < 1e-4f;
            int dok = fabsf(dp[x] - exp_d) < 1e-4f;
            if (!cok || !dok) {
                row_ok = 0;
                fprintf(stderr, "func=%d x=%d want=%d got rgba=(%.3f,%.3f,%.3f,%.3f) depth=%.3f (exp %.3f)\n",
                        func, x, want[func][x], cp[x * 4], cp[x * 4 + 1], cp[x * 4 + 2], cp[x * 4 + 3], dp[x], exp_d);
            }
        }
        char label[96]; snprintf(label, sizeof label, "NVNalphaFunc=%d matches color and depth discard semantics", func);
        CHECK(row_ok, label);
    }

    mtl_tex_release(&ctex); mtl_tex_release(&dtex); mtl_drain();
    printf("alpha test: %d checks, %d failed\n", checks, failed);
    return failed ? 1 : 0;
} }
