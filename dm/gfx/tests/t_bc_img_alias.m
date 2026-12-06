// Compute-written raw-block (RG32UI / RGBA32UI) textures synced into aliased BC-compressed (BC1-BC7) textures
// across all ordering patterns (BC created first, lazy BC creation in later submission under open pass,
// same-submission lazy BC creation via bc_prepare), eviction protection, and negative checks.
#include "../nvn/nvn_mtl.m"
#include <math.h>
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static tex_t make_tex(pool_t *pool, int64_t off, uint64_t serial, int target, int fmt, int flags,
                      uint32_t w, uint32_t h, uint32_t depth, uint32_t levels) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .pool = pool, .off = off,
               .mem = pool->mem + off};
    t.d = (nvn_texdesc){.target = target, .format = fmt, .flags = flags, .samples = 1,
                        .width = w, .height = h, .depth = depth, .levels = levels};
    nvn_tex_layout(&t.d, &t.L);
    return t;
}

static NvProg *make_comp_img_prog(id<MTLLibrary> lib, NSString *name, uint32_t dtt, prog_t *out_pg) {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    NvShader *cs = [NvShader new];
    cs->fn = fn4_note(fn, lib, name, nil);
    cs->stage = 5;
    cs->rf.route_b = 1; cs->rf.nb = 1; cs->rf.abi = 0;
    cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .rw = 1, .dtt = (uint8_t)dtt, .dpf = NVN_DPF_UINT, .reg = 0, .aid = 0};
    cs->rf.tg[0] = 1; cs->rf.tg[1] = 1; cs->rf.tg[2] = 1;
    cs->ae = [cs->fn newArgumentEncoderWithBufferIndex:0];
    cs->arg_len = cs->ae.encodedLength;
    NvProg *pr = [NvProg new]; pr->sh[5] = cs;
    *out_pg = (prog_t){.magic = MAGIC('P', 'R', 'O', 'G'), .serial = nvn_new_serial(), .nstage = 1};
    serial_put(out_pg->serial, pr);
    return pr;
}

static NvProg *make_comp_sample_prog(id<MTLLibrary> lib, NSString *name, uint32_t dtt, prog_t *out_pg) {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    NvShader *cs = [NvShader new];
    cs->fn = fn4_note(fn, lib, name, nil);
    cs->stage = 5;
    cs->rf.route_b = 1; cs->rf.nb = 2; cs->rf.abi = 0;
    cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .dtt = (uint8_t)dtt, .dpf = NVN_DPF_FLOAT, .reg = 0, .aid = 0};
    cs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 1};
    cs->rf.tg[0] = 1; cs->rf.tg[1] = 1; cs->rf.tg[2] = 1;
    cs->ae = [cs->fn newArgumentEncoderWithBufferIndex:0];
    cs->arg_len = cs->ae.encodedLength;
    NvProg *pr = [NvProg new]; pr->sh[5] = cs;
    *out_pg = (prog_t){.magic = MAGIC('P', 'R', 'O', 'G'), .serial = nvn_new_serial(), .nstage = 1};
    serial_put(out_pg->serial, pr);
    return pr;
}

static int near4(const float *got, float r, float g, float b, float a) {
    return fabsf(got[0] - r) < 0.03f && fabsf(got[1] - g) < 0.03f && fabsf(got[2] - b) < 0.03f && fabsf(got[3] - a) < 0.03f;
}

int main(void) { @autoreleasepool {
    mtl_init();
    NSError *error = nil;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        // BC7 Mode 6 solid red (1,0,0,1): w0=0x001FFFC0, w1=0xFFFE0000, w2=0, w3=0
        "struct WArgsBC7 { texture2d<uint, access::write> out [[id(0)]]; };\n"
        "kernel void w_bc7_red(constant WArgsBC7& a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    if (p.x >= 4 || p.y >= 4) return;\n"
        "    a.out.write(uint4(0x001FFFC0u, 0xFFFE0000u, 0u, 0u), p);\n"
        "}\n"
        // BC7 Mode 6 solid green (0,1,0,1): w0=0xFFE00040, w1=0xFFFE0007, w2=0, w3=0
        "kernel void w_bc7_green(constant WArgsBC7& a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    if (p.x >= 4 || p.y >= 4) return;\n"
        "    a.out.write(uint4(0xFFE00040u, 0xFFFE0007u, 0u, 0u), p);\n"
        "}\n"
        // BC1 solid green / red / blue / white in RG32UI (first 2 uint32 lanes of a uint4 image write):
        // Green: 0x07E0, Red: 0xF800, Blue: 0x001F, White: 0xFFFF (c0 > 0, c1 = 0, indices = 0)
        "kernel void w_bc1_m0(constant WArgsBC7& a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { a.out.write(uint4(0x000007E0u, 0u, 0u, 0u), p); }\n"
        "kernel void w_bc1_m1(constant WArgsBC7& a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { a.out.write(uint4(0x0000F800u, 0u, 0u, 0u), p); }\n"
        "kernel void w_bc1_m2(constant WArgsBC7& a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { a.out.write(uint4(0x0000001Fu, 0u, 0u, 0u), p); }\n"
        "kernel void w_bc1_m3(constant WArgsBC7& a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { a.out.write(uint4(0x0000FFFFu, 0u, 0u, 0u), p); }\n"
        "struct RArgs { texture2d<float> t [[id(0)]]; device float4* out [[id(1)]]; };\n"
        "kernel void r_mips(constant RArgs& a [[buffer(0)]], uint tid [[thread_position_in_grid]]) {\n"
        "    constexpr sampler s(coord::normalized, filter::nearest, mip_filter::nearest);\n"
        "    a.out[tid] = a.t.sample(s, float2(0.5f, 0.5f), level(float(tid)));\n"
        "}\n"
        "vertex float4 v_tri(uint vid [[vertex_id]]) {\n"
        "    float2 p = float2((vid << 1) & 2, vid & 2);\n"
        "    return float4(p * 2.0f - 1.0f, 0.0f, 1.0f);\n"
        "}\n"
        "struct FArgs { texture2d<float> t [[id(0)]]; };\n"
        "fragment float4 f_sample(constant FArgs& a [[buffer(0)]]) {\n"
        "    constexpr sampler s(coord::normalized, filter::nearest, mip_filter::nearest);\n"
        "    return a.t.sample(s, float2(0.5f, 0.5f), level(0.0f));\n"
        "}\n";
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:src options:nil error:&error];
    CHECK(lib != nil, "BC compute alias test Metal library compiles");
    if (!lib) { fprintf(stderr, "%s\n", error ? error.localizedDescription.UTF8String : "nil"); return 1; }

    prog_t pg_bc7_red, pg_bc7_green, pg_bc1_m[4], pg_read;
    NvProg *pr_keep[7];
    pr_keep[0] = make_comp_img_prog(lib, @"w_bc7_red", MTLTextureType2D, &pg_bc7_red);
    pr_keep[1] = make_comp_img_prog(lib, @"w_bc7_green", MTLTextureType2D, &pg_bc7_green);
    pr_keep[2] = make_comp_img_prog(lib, @"w_bc1_m0", MTLTextureType2D, &pg_bc1_m[0]);
    pr_keep[3] = make_comp_img_prog(lib, @"w_bc1_m1", MTLTextureType2D, &pg_bc1_m[1]);
    pr_keep[4] = make_comp_img_prog(lib, @"w_bc1_m2", MTLTextureType2D, &pg_bc1_m[2]);
    pr_keep[5] = make_comp_img_prog(lib, @"w_bc1_m3", MTLTextureType2D, &pg_bc1_m[3]);
    pr_keep[6] = make_comp_sample_prog(lib, @"r_mips", MTLTextureType2D, &pg_read);
    (void)pr_keep;

    NvShader *gvs = [NvShader new], *gfs = [NvShader new];
    gvs->fn = fn4_note([lib newFunctionWithName:@"v_tri"], lib, @"v_tri", nil); gvs->stage = 0; gvs->rf.route_b = 1;
    gfs->fn = fn4_note([lib newFunctionWithName:@"f_sample"], lib, @"f_sample", nil); gfs->stage = 1;
    gfs->rf.route_b = 1; gfs->rf.color_known = 1; gfs->rf.color_mask = 1; gfs->rf.nb = 1;
    gfs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .reg = 0, .aid = 0};
    gfs->ae = [gfs->fn newArgumentEncoderWithBufferIndex:0]; gfs->arg_len = gfs->ae.encodedLength;
    NvProg *gfx_pr = [NvProg new]; gfx_pr->sh[0] = gvs; gfx_pr->sh[1] = gfs;
    prog_t pg_gfx = {.magic = MAGIC('P', 'R', 'O', 'G'), .serial = nvn_new_serial(), .nstage = 2};
    serial_put(pg_gfx.serial, gfx_pr);

    uint8_t *mem0 = calloc(1, 32 << 20), *mem1 = calloc(1, 4 << 20);
    pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = mem0, .size = 32 << 20,
                   .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE};
    pool_t other = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = mem1, .size = 4 << 20,
                    .flags = pool.flags};
    mtl_pool_add(mem0, 32 << 20);
    pool_t ssbo_pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = mem1, .size = 4 << 20,
                        .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    mtl_pool_add(mem1, 4 << 20);

    // Case 1 (RTTS preview order): BC7_sRGB exists BEFORE compute writes RGBA32UI at the same pool+offset.
    tex_t bc1 = make_tex(&pool, 0x10000, nvn_new_serial(), NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM_SRGB, 0, 16, 16, 1, 1);
    tex_t u1  = make_tex(&pool, 0x10000, nvn_new_serial(), NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA32UI, NVN_TEXTURE_FLAGS_IMAGE, 4, 4, 1, 1);
    mtl_tex_init(&bc1); mtl_tex_init(&u1);
    mtl_reg_tex(600, &bc1, NULL);
    mtl_reg_image(601, &u1, NULL);

    mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
    id<MTLTexture> m_bc1 = tex_mtl(&bc1);
    id<MTLTexture> m_u1 = tex_mtl(&u1);
    CHECK(m_bc1 && m_u1 && m_bc1 != m_u1, "Case 1: BC7_sRGB and RGBA32UI have distinct Metal textures");
    S.cprog = &pg_bc7_red; S.img[5][0] = 601;
    p_dispatch dp = {.x = 4, .y = 4, .z = 1};
    dispatch(&dp);
    S.cprog = &pg_read; S.tex[5][0] = 600;
    S.ssbo[5][0] = (typeof(S.ssbo[5][0])){.addr = (uint64_t)mem1, .size = 64};
    p_dispatch dpr = {.x = 1, .y = 1, .z = 1};
    dispatch(&dpr);
    mtl_sub_commit(); mtl_drain();
    CHECK(!mtl_last_commit_error(), "Case 1: GPU commit completed cleanly");
    CHECK(near4((const float *)mem1, 1.0f, 0.0f, 0.0f, 1.0f), "Case 1: existing BC7_sRGB receives compute RGBA32UI writes (solid red, not black)");

    // Case 2 (baked uniform/face order): multi-mip RG32UI written via per-mip views in submission 1;
    // in submission 2 while a render pass is OPEN (enc_open() == true), 32x16 BC1_sRGB (lv=5 > U.levels=4,
    // including trailing 2x1 mip 4) is resolved for the first time and sampled across all 5 mip levels.
    tex_t u2 = make_tex(&pool, 0x100000, nvn_new_serial(), NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RG32UI, NVN_TEXTURE_FLAGS_IMAGE, 8, 4, 1, 4);
    tex_t bc2 = make_tex(&pool, 0x100000, nvn_new_serial(), NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA_DXT1_SRGB, 0, 32, 16, 1, 5);
    tex_t dummy_rt = make_tex(&pool, 0x180000, nvn_new_serial(), NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 4, 4, 1, 1);
    mtl_tex_init(&u2); mtl_tex_init(&bc2); mtl_tex_init(&dummy_rt);
    for (int lv = 0; lv < 4; lv++) {
        view_t mv = {.set_levels = 1, .base_level = (uint8_t)lv, .nlevels = 1};
        mtl_reg_image(610 + lv, &u2, &mv);
    }
    mtl_reg_tex(614, &bc2, NULL);

    mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
    for (int lv = 0; lv < 4; lv++) {
        uint32_t mw = MAX(8u >> lv, 1u), mh = MAX(4u >> lv, 1u);
        S.cprog = &pg_bc1_m[lv]; S.img[5][0] = 610 + lv;
        p_dispatch dpm = {.x = mw, .y = mh, .z = 1};
        dispatch(&dpm);
    }
    mtl_sub_commit(); mtl_drain();
    CHECK(!mtl_last_commit_error(), "Case 2: multi-mip RG32UI submission 1 completed cleanly");

    mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
    R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &dummy_rt;
    R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake(0, 0, 0, 1);
    CHECK(rp_begin() != nil && enc_open(), "Case 2: render pass is open before lazy BC1 creation");
    id<MTLTexture> m_bc2 = tex_mtl(&bc2);
    CHECK(m_bc2 != nil && enc_open(), "Case 2: lazy BC1 creation under open render pass succeeds without closing pass");
    rp_end();
    memset(mem1, 0, 5 * 16);
    S.cprog = &pg_read; S.tex[5][0] = 614;
    S.ssbo[5][0] = (typeof(S.ssbo[5][0])){.addr = (uint64_t)mem1, .size = 5 * 16};
    p_dispatch dpr5 = {.x = 5, .y = 1, .z = 1};
    dispatch(&dpr5);
    mtl_sub_commit(); mtl_drain();
    CHECK(!mtl_last_commit_error(), "Case 2: submission 2 upload-init + sampling completed cleanly");
    const float *got2 = (const float *)mem1;
    int mips_ok = near4(got2 + 0,  0, 1, 0, 1)
               && near4(got2 + 4,  1, 0, 0, 1)
               && near4(got2 + 8,  0, 0, 1, 1)
               && near4(got2 + 12, 1, 1, 1, 1)
               && near4(got2 + 16, 1, 1, 1, 1);
    CHECK(mips_ok, "Case 2: all 4 RG32UI mips and trailing 2x1 mip 4 decode expected colors in BC1_sRGB");

    // Case 3 (same-submission lazy BC creation): compute writes RGBA32UI before BC7 exists,
    // then graphics draw() in the SAME submission calls bc_prepare() and samples BC7 cleanly.
    tex_t u3  = make_tex(&pool, 0x200000, nvn_new_serial(), NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA32UI, NVN_TEXTURE_FLAGS_IMAGE, 4, 4, 1, 1);
    tex_t bc3 = make_tex(&pool, 0x200000, nvn_new_serial(), NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, 0, 16, 16, 1, 1);
    tex_t rt3 = make_tex(&pool, 0x280000, nvn_new_serial(), NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 4, 4, 1, 1);
    mtl_tex_init(&u3); mtl_tex_init(&bc3); mtl_tex_init(&rt3);
    mtl_reg_image(619, &u3, NULL);
    mtl_reg_tex(620, &bc3, NULL);

    mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
    S.cprog = &pg_bc7_green; S.img[5][0] = 619;
    dispatch(&dp);
    CHECK(tex_get(bc3.serial) == nil, "Case 3: BC7 texture does not exist yet before draw()");
    R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &rt3;
    S.prog = &pg_gfx; S.tex[1][0] = 620;
    p_draw dr = {.prim = 4, .first = 0, .count = 3, .instances = 1};
    draw(&dr, NULL);
    CHECK(tex_get(bc3.serial) != nil, "Case 3: draw() bc_prepare() resolves BC7 before opening render pass");
    rp_end();
    id<MTLBuffer> rb3 = [g_dev newBufferWithLength:4 * 4 * 4 options:MTLResourceStorageModeShared];
    res_add(rb3);
    enc_b_copy_texture_buffer(blit(), tex_mtl(&rt3), 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(4, 4, 1), rb3, 0, 16, 64);
    mtl_sub_commit(); mtl_drain();
    CHECK(!mtl_last_commit_error(), "Case 3: same-submission draw completed cleanly");
    const uint8_t *px3 = (const uint8_t *)rb3.contents;
    int px3_ok = px3[0] < 8 && px3[1] > 245 && px3[2] < 8 && px3[3] > 245;
    CHECK(px3_ok, "Case 3: same-submission draw samples solid green from lazily created BC7");
    res_remove(rb3);

    // Case 4: eviction protection + mtl_alias_drop_pool cleanup.
    alias_key ak_u1 = alias_key_for(&u1), ak_b1 = alias_key_for(&bc1);
    pthread_mutex_lock(&g_smu);
    CHECK(nvn_hm_get(&g_alias, &ak_u1) != NULL && nvn_hm_get(&g_alias, &ak_b1) != NULL,
          "Case 4: alias_take_over preserves both raw-block and BC partners");
    CHECK(g_bc_alias_n >= 3 && g_bc_raw_written.n >= 3,
          "Case 4: BC alias and written-raw-block tracking counts are non-zero before pool drop");
    pthread_mutex_unlock(&g_smu);
    mtl_alias_drop_pool(&pool);
    pthread_mutex_lock(&g_smu);
    int dropped_ok = g_bc_alias_n == 0;
    for (uint32_t i = 0; i < g_bc_raw_written.cap; i++) {
        if (!g_bc_raw_written.vals[i]) continue;
        alias_key k; memcpy(&k, g_bc_raw_written.keys + (size_t)i * g_bc_raw_written.klen, sizeof k);
        if (k.pool == (uint64_t)(uintptr_t)&pool) dropped_ok = 0;
    }
    pthread_mutex_unlock(&g_smu);
    CHECK(dropped_ok, "Case 4: mtl_alias_drop_pool decrements g_bc_alias_n and clears pool from g_bc_raw_written");

    // Case 5: negative checks on bc_raw_alias_match.
    tex_t u_1x1 = make_tex(&pool, 0x100000, 99901, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RG32UI, NVN_TEXTURE_FLAGS_IMAGE, 1, 1, 1, 1);
    tex_t u_wrong_bpb = make_tex(&pool, 0x100000, 99902, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RG32UI, NVN_TEXTURE_FLAGS_IMAGE, 8, 4, 1, 4);
    tex_t bc_16b = make_tex(&pool, 0x100000, 99903, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, 0, 32, 16, 1, 4);
    tex_t u_other_pool = make_tex(&other, 0x100000, 99904, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RG32UI, NVN_TEXTURE_FLAGS_IMAGE, 8, 4, 1, 4);
    tex_t u_other_off = make_tex(&pool, 0x120000, 99905, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RG32UI, NVN_TEXTURE_FLAGS_IMAGE, 8, 4, 1, 4);
    tex_t u_linear = make_tex(&pool, 0x100000, 99906, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RG32UI, NVN_TEXTURE_FLAGS_LINEAR, 8, 4, 1, 4);
    alias_key ku1 = alias_key_for(&u_1x1), kwb = alias_key_for(&u_wrong_bpb), kb16 = alias_key_for(&bc_16b);
    alias_key kop = alias_key_for(&u_other_pool), koo = alias_key_for(&u_other_off), klin = alias_key_for(&u_linear), kb2 = alias_key_for(&bc2);
    CHECK(!bc_raw_alias_match(&ku1, &kb2), "Case 5: 1x1 RG32UI does not match 32x16 BC1");
    CHECK(!bc_raw_alias_match(&kwb, &kb16), "Case 5: 8B RG32UI does not match 16B BC7");
    CHECK(!bc_raw_alias_match(&kop, &kb2), "Case 5: different pool does not match");
    CHECK(!bc_raw_alias_match(&koo, &kb2), "Case 5: different pool offset does not match");
    CHECK(!bc_raw_alias_match(&klin, &kb2), "Case 5: linear flag mismatch does not match");

    mtl_alias_drop_pool(&other);
    mtl_pool_del(mem0); mtl_pool_del(mem1);
    free(mem0); free(mem1);
    (void)ssbo_pool;
    printf("bc compute aliases: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
