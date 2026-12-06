// Bounded LRU caches for unfinalized TARGET_BUFFER descriptors (tex_mtl_) and their 2D-row views (tbuf_as_2d):
// MLB The Show 24 allocates ~80 transient buffer textures per frame via operator new and frees them without calling nvnTextureFinalize.
// Verifies cache reuse for repeated offsets, bounded LRU eviction & residency under sliding ring offsets, GPU readback after eviction,
// writable tbuf_usage without PFV upgrades, and full pool teardown with MTL_DEBUG_LAYER=1.
#include "../nvn/nvn_mtl.m"
#include <stdlib.h>
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_n, g_fail;
static void check(const char *what, int ok) {
    g_n++;
    if (!ok) {
        g_fail++;
        fprintf(stderr, "FAIL: %s\n", what);
    } else {
        printf("%-74s OK\n", what);
    }
}

static size_t res_count(void) {
    pthread_mutex_lock(&g_res_mu);
    size_t c = g_res_objects ? g_res_objects.allObjects.count : 0;
    pthread_mutex_unlock(&g_res_mu);
    return c;
}

static tex_t make_tbuf(pool_t *pl, size_t off, uint32_t width, int fmt, int flags) {
    tex_t tx = {.magic = MAGIC('T', 'E', 'X', 0), .serial = nvn_new_serial(), .pool = pl, .off = (int64_t)off, .mem = pl->mem + off};
    tx.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = fmt, .flags = flags, .width = width, .height = 1, .depth = 1, .levels = 1, .samples = 1};
    tx.L.size = (uint64_t)width * 16;
    return tx;
}

int main(void) { @autoreleasepool {
    mtl_init();
    NSError *err = nil;
    NSString *k_msl =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Arg1D { texture_buffer<uint> t [[id(0)]]; device uint4 *o [[id(1)]]; };\n"
        "kernel void r1d(constant Arg1D &a [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
        "    if (i < 16u) a.o[i] = a.t.read(i);\n"
        "}\n"
        "struct Arg2D { texture2d<uint> t [[id(0)]]; device uint4 *o [[id(1)]]; };\n"
        "kernel void r2d(constant Arg2D &a [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
        "    if (i < 16u) a.o[i] = a.t.read(uint2(i & 16383u, i >> 14u), 0);\n"
        "}\n";
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:k_msl options:nil error:&err];
    check("compute readback library compiles", lib != nil);
    if (!lib) return 1;

    size_t pg = (size_t)getpagesize();
    size_t pool_sz = (1u << 20);
    uint8_t *pool_mem = NULL;
    if (posix_memalign((void **)&pool_mem, pg, pool_sz)) abort();
    memset(pool_mem, 0, pool_sz);
    pool_t pl = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = pool_mem, .size = pool_sz, .flags = 0};
    mtl_pool_add(pool_mem, pool_sz);

    // Output buffer inside its own mapped pool so dispatch can bind SBUFP at pool address.
    uint8_t *out_mem = NULL;
    if (posix_memalign((void **)&out_mem, pg, pg)) abort();
    memset(out_mem, 0, pg);
    pool_t out_pl = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = out_mem, .size = pg, .flags = 0};
    mtl_pool_add(out_mem, pg);
    (void)out_pl;

    @autoreleasepool {
        // Test 1: Repeated unfinalized TARGET_BUFFER descriptors across 5,000 fresh serials (MLB 24 pattern A).
        mtl_sub_begin();
        for (int i = 0; i < 5000; i++) {
            size_t off = (size_t)(i & 15) * 256u;
            tex_t tx = make_tbuf(&pl, off, 16, NVN_FORMAT_RGBA32UI, 0);
            mtl_tex_init(&tx);
            mtl_reg_tex(1, &tx, NULL);
            os_unfair_lock_lock(&g_rmu);
            id<MTLTexture> mt = tex_by_id(1);
            uint64_t r2 = 0;
            id<MTLTexture> rowv = mt ? tbuf_as_2d(1, mt, &r2) : nil;
            os_unfair_lock_unlock(&g_rmu);
            if (!mt || !rowv) {
                fprintf(stderr, "FAIL: iter %d mt=%p rowv=%p\n", i, (__bridge void *)mt, (__bridge void *)rowv);
                g_fail++;
                break;
            }
            if ((i & 255) == 255) {
                mtl_sub_commit(); mtl_drain(); defer_drain(); mtl_sub_begin();
            }
        }
        mtl_sub_commit(); mtl_drain(); defer_drain();

        pthread_mutex_lock(&g_smu);
        uint32_t tbuf_n = g_tbuf_map.n, by_ser_n = g_by_serial.n, live_n = g_tex_live.n;
        uint64_t made = g_tbuf_made, hits = g_tbuf_hits;
        pthread_mutex_unlock(&g_smu);

        os_unfair_lock_lock(&g_rmu);
        uint32_t tb2_n = g_tb2_map.n, vc_n = g_vc.n;
        os_unfair_lock_unlock(&g_rmu);

        check("Test 1: 5000 serials reuse 16 TARGET_BUFFER entries", tbuf_n == 16 && made == 16 && hits == 5000 - 16);
        check("Test 1: 5000 lookups reuse 16 tbuf_as_2d entries", tb2_n == 16 && g_tb2_made == 16);
        check("Test 1: no entries leaked into g_by_serial, g_tex_live, or g_vc", by_ser_n == 0 && live_n == 0 && vc_n == 0);
        check("Test 1: residency set count stays flat", res_count() <= 64);

        // Test 3: Read-only built TARGET_BUFFER already includes write & PFV usages with 0 upgrades.
        uint64_t pfv0 = g_pfv_upgrades;
        tex_t ro_tx = make_tbuf(&pl, 4096, 16, NVN_FORMAT_RGBA32F, 0);
        mtl_tex_init(&ro_tx);
        id<MTLTexture> ro_mt = tex_mtl(&ro_tx);
        check("Test 3: non-IMAGE RGBA32F TARGET_BUFFER gets ShaderWrite & PFV", ro_mt && (ro_mt.usage & MTLTextureUsageShaderWrite) && (ro_mt.usage & MTLTextureUsagePixelFormatView));
        NvProg *img_pr = [NvProg new]; NvShader *img_cs = [NvShader new]; img_pr->sh[5] = img_cs;
        img_cs->rf.nb = 1; img_cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .rw = 1, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_FLOAT, .reg = 0};
        mtl_reg_tex(2, &ro_tx, NULL);
        S.img[5][0] = 2; image_prepare(img_pr, 0x20);
        check("Test 3: image_prepare triggers zero PFV upgrades on TARGET_BUFFER", g_pfv_upgrades == pfv0);
    }

    // Test 2: Sliding ring-buffer of 10,000 unfinalized offsets exceeding TBUF_CACHE_MAX and TB2_CACHE_MAX.
    @autoreleasepool {
        uint32_t expected0[16 * 4];
        for (uint32_t i = 0; i < 16 * 4; i++) expected0[i] = 0xA1B20000u ^ (i * 0x010103u);
        memcpy(pool_mem, expected0, sizeof expected0);

        mtl_sub_begin();
        for (int i = 0; i < 10000; i++) {
            size_t off = (size_t)i * 64u;
            tex_t tx = make_tbuf(&pl, off, 16, NVN_FORMAT_RGBA32UI, 0);
            mtl_tex_init(&tx);
            mtl_reg_tex(1, &tx, NULL);
            os_unfair_lock_lock(&g_rmu);
            id<MTLTexture> mt = tex_by_id(1);
            uint64_t r2 = 0;
            id<MTLTexture> rowv = mt ? tbuf_as_2d(1, mt, &r2) : nil;
            os_unfair_lock_unlock(&g_rmu);
            if (!mt || !rowv) {
                fprintf(stderr, "FAIL: sweep iter %d mt=%p rowv=%p\n", i, (__bridge void *)mt, (__bridge void *)rowv);
                g_fail++;
                break;
            }
            if ((i & 255) == 255) {
                mtl_sub_commit(); mtl_drain(); defer_drain(); mtl_sub_begin();
            }
        }
        mtl_sub_commit(); mtl_drain(); defer_drain();

        pthread_mutex_lock(&g_smu);
        uint32_t tbuf_n = g_tbuf_map.n, by_ser_n = g_by_serial.n, live_n = g_tex_live.n;
        uint64_t evicts = g_tbuf_evicts;
        pthread_mutex_unlock(&g_smu);

        os_unfair_lock_lock(&g_rmu);
        uint32_t tb2_n = g_tb2_map.n, vc_n = g_vc.n;
        os_unfair_lock_unlock(&g_rmu);

        check("Test 2: TARGET_BUFFER LRU stays capped at TBUF_CACHE_MAX", tbuf_n == TBUF_CACHE_MAX && evicts > 0);
        check("Test 2: tbuf_as_2d LRU stays capped at TB2_CACHE_MAX", tb2_n == TB2_CACHE_MAX);
        check("Test 2: g_by_serial, g_tex_live, g_vc stay empty", by_ser_n == 0 && live_n == 0 && vc_n == 0);
        check("Test 2: residency set stays bounded after 10k descriptors", res_count() <= TBUF_CACHE_MAX + TB2_CACHE_MAX + 64);

        // Offset 0 was evicted early in the 10k sweep; re-create and verify indirect GPU readback on both 1D and 2D-row forms.
        tex_t tx0 = make_tbuf(&pl, 0, 16, NVN_FORMAT_RGBA32UI, 0);
        mtl_tex_init(&tx0);
        mtl_reg_tex(3, &tx0, NULL);

        NvShader *cs1 = [NvShader new];
        cs1->fn = fn4_note([lib newFunctionWithName:@"r1d"], lib, @"r1d", nil); cs1->stage = 5;
        cs1->rf.route_b = 1; cs1->rf.nb = 2; cs1->rf.abi = 0;
        cs1->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_UINT, .reg = 0, .aid = 0};
        cs1->rf.b[1] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 1};
        cs1->rf.tg[0] = 16; cs1->rf.tg[1] = 1; cs1->rf.tg[2] = 1;
        cs1->ae = [cs1->fn newArgumentEncoderWithBufferIndex:0]; cs1->arg_len = cs1->ae.encodedLength;
        NvProg *pr1 = [NvProg new]; pr1->sh[5] = cs1;
        prog_t pg1 = {.magic = MAGIC('P', 'R', 'O', 'G'), .serial = nvn_new_serial(), .nstage = 1};
        serial_put(pg1.serial, pr1);

        NvShader *cs2 = [NvShader new];
        cs2->fn = fn4_note([lib newFunctionWithName:@"r2d"], lib, @"r2d", nil); cs2->stage = 5;
        cs2->rf.route_b = 1; cs2->rf.nb = 2; cs2->rf.abi = 0;
        cs2->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .f1d = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_UINT, .reg = 0, .aid = 0};
        cs2->rf.b[1] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 1};
        cs2->rf.tg[0] = 16; cs2->rf.tg[1] = 1; cs2->rf.tg[2] = 1;
        cs2->ae = [cs2->fn newArgumentEncoderWithBufferIndex:0]; cs2->arg_len = cs2->ae.encodedLength;
        NvProg *pr2 = [NvProg new]; pr2->sh[5] = cs2;
        prog_t pg2 = {.magic = MAGIC('P', 'R', 'O', 'G'), .serial = nvn_new_serial(), .nstage = 1};
        serial_put(pg2.serial, pr2);

        p_dispatch dp = {.x = 1, .y = 1, .z = 1};
        memset(out_mem, 0, sizeof expected0);
        mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
        S.cprog = &pg1; S.tex[5][0] = 3; S.ssbo[5][0] = (typeof(S.ssbo[5][0])){.addr = (uint64_t)out_mem, .size = sizeof expected0};
        dispatch(&dp);
        mtl_sub_commit(); mtl_drain();
        check("Test 2: evicted offset 0 1D texture_buffer GPU readback clean & exact", !mtl_last_commit_error() && memcmp(out_mem, expected0, sizeof expected0) == 0);

        memset(out_mem, 0, sizeof expected0);
        mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
        S.cprog = &pg2; S.tex[5][0] = 3; S.ssbo[5][0] = (typeof(S.ssbo[5][0])){.addr = (uint64_t)out_mem, .size = sizeof expected0};
        dispatch(&dp);
        mtl_sub_commit(); mtl_drain();
        check("Test 2: evicted offset 0 tbuf_as_2d 2D-row GPU readback clean & exact", !mtl_last_commit_error() && memcmp(out_mem, expected0, sizeof expected0) == 0);
    }

    // Clear registered texture IDs referencing pl so Test 4 starts cleanly from cache teardown.
    mtl_reg_tex(1, NULL, NULL);
    mtl_reg_tex(2, NULL, NULL);
    mtl_reg_tex(3, NULL, NULL);

    // Test 4: Pool finalization evicts all cached buffer & 2D-row views and retires residency after fence completion.
    @autoreleasepool {
        mtl_sub_begin();
        mtl_alias_drop_pool(&pl);
        mtl_pool_del(pool_mem);
        mtl_sub_commit();
    }
    mtl_drain();
    defer_drain();

    pthread_mutex_lock(&g_smu);
    uint32_t tbuf_after = g_tbuf_map.n;
    pthread_mutex_unlock(&g_smu);
    os_unfair_lock_lock(&g_rmu);
    uint32_t tb2_after = g_tb2_map.n;
    os_unfair_lock_unlock(&g_rmu);

    size_t rcnt_after = res_count();
    check("Test 4: pool teardown empties g_tbuf_map & g_tb2_map", tbuf_after == 0 && tb2_after == 0);
    check("Test 4: pool teardown retires all cached buffer textures from residency", rcnt_after <= 16);
    if (rcnt_after > 16) fprintf(stderr, "  note: res_count=%zu\n", rcnt_after);

    mtl_pool_del(out_mem);
    mtl_drain(); defer_drain();
    free(pool_mem);
    free(out_mem);

    printf("%d checks, %d failed\n", g_n, g_fail);
    return g_fail ? 1 : 0;
} }
