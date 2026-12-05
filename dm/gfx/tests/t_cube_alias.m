// CUBEMAP / CUBEMAP_ARRAY and 2D_ARRAY descriptors at the same pool offset share one Metal backing
// (alias_key_for): compute writes via a 2D_ARRAY image view land in the cubemap sampled later.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static tex_t make_tex(pool_t *pool, int64_t off, uint64_t serial, int target, int fmt, int flags,
                      uint32_t w, uint32_t h, uint32_t depth, uint32_t levels, int samples) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .pool = pool, .off = off,
               .mem = pool->mem + off};
    t.d = (nvn_texdesc){.target = target, .format = fmt, .flags = flags, .samples = samples,
                        .width = w, .height = h, .depth = depth, .levels = levels};
    nvn_tex_layout(&t.d, &t.L);
    return t;
}

static void run_indirect_1arg(id<MTLComputePipelineState> ps, uint64_t rid, id<MTLBuffer> extra,
                              MTLSize tg, MTLSize th) {
    NSError *error = nil;
    id<MTLBuffer> args = [g_dev newBufferWithLength:8 options:MTLResourceStorageModeShared];
    *(uint64_t *)args.contents = rid;
    res_add(args);
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = extra ? 2 : 1;
    id<MTL4ArgumentTable> at = rec_table([g_dev newArgumentTableWithDescriptor:ad error:&error]);
    [at setAddress:args.gpuAddress atIndex:0];
    if (extra) [at setAddress:extra.gpuAddress atIndex:1];
    id<MTL4ComputeCommandEncoder> e = enc_c_begin(nil);
    [e setArgumentTable:at];
    enc_c_pso(e, ps);
    enc_c_dispatch(e, tg, th);
    enc_c_end(e);
    mtl_sub_commit(); mtl_drain();
    CHECK(!mtl_last_commit_error(), "indirect compute dispatch completed");
    res_remove(args);
    mtl_sub_begin();
}

int main(void) { @autoreleasepool {
    mtl_init(); mtl_sub_begin();
    uint8_t *mem0 = calloc(1, 32 << 20), *mem1 = calloc(1, 32 << 20);
    pool_t pool = {.mem = mem0, .size = 32 << 20,
                   .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE};
    pool_t other = pool; other.mem = mem1;

    // 1. CUBEMAP (target=8, depth=6 or depth=1) and 2D_ARRAY (target=4, depth=6) alias both ways (RG11B10F & RGBA16F).
    tex_t arr0 = make_tex(&pool, 0x10000, 99701, NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_R11G11B10F,
                          NVN_TEXTURE_FLAGS_IMAGE, 16, 16, 6, 3, 0);
    tex_t cube0 = make_tex(&pool, 0x10000, 99702, NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_R11G11B10F,
                           NVN_TEXTURE_FLAGS_IMAGE, 16, 16, 6, 3, 1);
    tex_t cube_d1 = make_tex(&pool, 0x10000, 99703, NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_R11G11B10F,
                             NVN_TEXTURE_FLAGS_IMAGE, 16, 16, 1, 3, 0);
    mtl_tex_init(&arr0); mtl_tex_init(&cube0); mtl_tex_init(&cube_d1);
    id<MTLTexture> m_arr0 = tex_mtl(&arr0);
    id<MTLTexture> m_cube0 = tex_mtl(&cube0);
    id<MTLTexture> m_cube_d1 = tex_mtl(&cube_d1);
    CHECK(m_arr0 && m_arr0 == m_cube0 && m_arr0 == m_cube_d1,
          "2D_ARRAY first -> CUBEMAP (depth=6 and depth=1, samples 0/1) resolves to same backing");

    tex_t cube_rev = make_tex(&pool, 0x200000, 99704, NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_RGBA16F,
                              NVN_TEXTURE_FLAGS_IMAGE, 16, 16, 6, 1, 0);
    tex_t arr_rev = make_tex(&pool, 0x200000, 99705, NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA16F,
                             NVN_TEXTURE_FLAGS_IMAGE, 16, 16, 6, 0, 1);
    mtl_tex_init(&cube_rev); mtl_tex_init(&arr_rev);
    CHECK(tex_mtl(&cube_rev) && tex_mtl(&cube_rev) == tex_mtl(&arr_rev),
          "CUBEMAP first -> 2D_ARRAY (levels 1 vs 0) resolves to same backing");

    // 2. CUBEMAP_ARRAY (target=9) and 2D_ARRAY (target=4) with matching layer-face depth alias.
    tex_t ca = make_tex(&pool, 0x400000, 99706, NVN_TEXTURE_TARGET_CUBEMAP_ARRAY, NVN_FORMAT_R11G11B10F,
                        NVN_TEXTURE_FLAGS_IMAGE, 8, 8, 12, 2, 1);
    tex_t da12 = make_tex(&pool, 0x400000, 99707, NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_R11G11B10F,
                          NVN_TEXTURE_FLAGS_IMAGE, 8, 8, 12, 2, 1);
    mtl_tex_init(&ca); mtl_tex_init(&da12);
    CHECK(tex_mtl(&ca) && tex_mtl(&ca) == tex_mtl(&da12), "CUBEMAP_ARRAY and 2D_ARRAY share backing");

    // 3. Negative checks: mismatched depth, offset, pool, format, or 2D vs 2D_ARRAY remain distinct.
    tex_t cube_sep = make_tex(&pool, 0x400000, 99708, NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_R11G11B10F,
                              NVN_TEXTURE_FLAGS_IMAGE, 8, 8, 6, 2, 1);
    tex_t diff_off = make_tex(&pool, 0x800000, 99709, NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_R11G11B10F,
                              NVN_TEXTURE_FLAGS_IMAGE, 16, 16, 6, 3, 1);
    tex_t diff_pool = make_tex(&other, 0x10000, 99710, NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_R11G11B10F,
                               NVN_TEXTURE_FLAGS_IMAGE, 16, 16, 6, 3, 1);
    tex_t diff_fmt = make_tex(&pool, 0x10000, 99711, NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_RGBA8,
                              NVN_TEXTURE_FLAGS_IMAGE, 16, 16, 6, 3, 1);
    tex_t tex2d_1 = make_tex(&pool, 0xa00000, 99712, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 0, 8, 8, 1, 1, 1);
    tex_t arr_1 = make_tex(&pool, 0xa00000, 99713, NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8, 0, 8, 8, 1, 1, 1);
    mtl_tex_init(&cube_sep); mtl_tex_init(&diff_off); mtl_tex_init(&diff_pool); mtl_tex_init(&diff_fmt);
    mtl_tex_init(&tex2d_1); mtl_tex_init(&arr_1);
    CHECK(tex_mtl(&cube_sep) != tex_mtl(&da12), "6-face CUBEMAP and 12-layer 2D_ARRAY stay separate");
    CHECK(tex_mtl(&diff_off) != m_arr0, "different pool offset stays separate");
    CHECK(tex_mtl(&diff_pool) != m_arr0, "different pool stays separate");
    CHECK(tex_mtl(&diff_fmt) != m_arr0, "different format stays separate");
    CHECK(tex_mtl(&tex2d_1) != tex_mtl(&arr_1), "2D and 1-layer 2D_ARRAY stay separate");

    // 4. End-to-end GPU check: write per-mip 2D_ARRAY image views into RG11B10F, sample through aliased CUBEMAP.
    NSError *error = nil;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct WArgs { texture2d_array<float, access::write> out [[id(0)]]; };\n"
        "kernel void w_mip0(constant WArgs& a [[buffer(0)]], uint3 p [[thread_position_in_grid]]) {\n"
        "    if (p.x >= 16 || p.y >= 16 || p.z >= 6) return;\n"
        "    a.out.write(float4(0.1f + 0.15f * float(p.z), 0.25f, 0.5f, 1.0f), p.xy, p.z);\n"
        "}\n"
        "kernel void w_mip1(constant WArgs& a [[buffer(0)]], uint3 p [[thread_position_in_grid]]) {\n"
        "    if (p.x >= 8 || p.y >= 8 || p.z >= 6) return;\n"
        "    a.out.write(float4(0.2f + 0.1f * float(p.z), 0.75f, 0.125f, 1.0f), p.xy, p.z);\n"
        "}\n"
        "struct RArgs { texturecube<float> cube [[id(0)]]; };\n"
        "kernel void r_cube(constant RArgs& a [[buffer(0)]], device float4* out [[buffer(1)]], uint tid [[thread_position_in_grid]]) {\n"
        "    if (tid >= 12) return;\n"
        "    constexpr sampler s(coord::normalized, filter::nearest, mip_filter::nearest);\n"
        "    uint face = tid % 6; float lod = tid >= 6 ? 1.0f : 0.0f;\n"
        "    float3 dirs[6] = { float3(1,0,0), float3(-1,0,0), float3(0,1,0), float3(0,-1,0), float3(0,0,1), float3(0,0,-1) };\n"
        "    out[tid] = a.cube.sample(s, dirs[face], level(lod));\n"
        "}\n";
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:src options:nil error:&error];
    CHECK(lib != nil, "GPU compute cubemap shaders compile");
    id<MTLComputePipelineState> ps_w0 = lib ? [g_dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"w_mip0"] error:&error] : nil;
    id<MTLComputePipelineState> ps_w1 = lib ? [g_dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"w_mip1"] error:&error] : nil;
    id<MTLComputePipelineState> ps_rc = lib ? [g_dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"r_cube"] error:&error] : nil;
    CHECK(ps_w0 && ps_w1 && ps_rc, "GPU compute pipelines created");
    if (!ps_w0 || !ps_w1 || !ps_rc) return 2;

    view_t v_mip0 = {.set_levels = 1, .base_level = 0, .nlevels = 1, .set_layers = 1, .min_layer = 0, .nlayers = 6};
    view_t v_mip1 = {.set_levels = 1, .base_level = 1, .nlevels = 1, .set_layers = 1, .min_layer = 0, .nlayers = 6};
    mtl_reg_image(620, &arr0, &v_mip0);
    mtl_reg_image(621, &arr0, &v_mip1);
    mtl_reg_tex(622, &cube0, NULL);

    nvn_rbind b_img = {.kind = NVN_RB_IMG, .rw = 1, .dtt = MTLTextureType2DArray, .dpf = NVN_DPF_FLOAT, .reg = 0};
    os_unfair_lock_lock(&g_rmu);
    uint64_t rid_m0 = 0, rid_m1 = 0, rid_cube = 0; int real_m0 = 0, real_m1 = 0;
    id<MTLTexture> t_m0 = img_binding(620, &b_img, &rid_m0, &real_m0);
    id<MTLTexture> t_m1 = img_binding(621, &b_img, &rid_m1, &real_m1);
    id<MTLTexture> t_cbase = tex_by_id(622);
    id<MTLTexture> t_cube = t_cbase ? tex_fit(622, t_cbase, MTLTextureTypeCube, &rid_cube) : nil;
    os_unfair_lock_unlock(&g_rmu);

    CHECK(real_m0 && real_m1 && t_m0 && t_m1, "both 2D_ARRAY mip views bind as writable images");
    CHECK(t_cube && t_cube.textureType == MTLTextureTypeCube && t_cube.parentTexture == m_arr0, "CUBEMAP serial binds as MTLTextureTypeCube over shared backing");

    run_indirect_1arg(ps_w0, rid_m0, nil, MTLSizeMake(2, 2, 6), MTLSizeMake(8, 8, 1));
    run_indirect_1arg(ps_w1, rid_m1, nil, MTLSizeMake(1, 1, 6), MTLSizeMake(8, 8, 1));

    id<MTLBuffer> out = [g_dev newBufferWithLength:12 * 16 options:MTLResourceStorageModeShared];
    res_add(out);
    run_indirect_1arg(ps_rc, rid_cube, out, MTLSizeMake(1, 1, 1), MTLSizeMake(12, 1, 1));
    const float *px = out.contents;
    int cube_ok = 1;
    for (int f = 0; f < 6; f++) {
        float er0 = 0.1f + 0.15f * f, eg0 = 0.25f, eb0 = 0.5f;
        float er1 = 0.2f + 0.1f * f, eg1 = 0.75f, eb1 = 0.125f;
        cube_ok &= fabsf(px[f * 4 + 0] - er0) < 0.02f && fabsf(px[f * 4 + 1] - eg0) < 0.02f && fabsf(px[f * 4 + 2] - eb0) < 0.02f;
        int m = 6 + f;
        cube_ok &= fabsf(px[m * 4 + 0] - er1) < 0.02f && fabsf(px[m * 4 + 1] - eg1) < 0.02f && fabsf(px[m * 4 + 2] - eb1) < 0.02f;
    }
    CHECK(cube_ok, "CUBEMAP sampler reads every face and mip written via aliased 2D_ARRAY image views");
    res_remove(out);

    // 5. Usage upgrade on a CUBEMAP created without IMAGE propagates to its aliased 2D_ARRAY serial.
    tex_t ro_cube = make_tex(&pool, 0xc00000, 99720, NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_RGBA8,
                             0, 8, 8, 6, 1, 1);
    tex_t rw_arr = make_tex(&pool, 0xc00000, 99721, NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8,
                            NVN_TEXTURE_FLAGS_IMAGE, 8, 8, 6, 1, 1);
    mtl_tex_init(&ro_cube); mtl_tex_init(&rw_arr);
    id<MTLTexture> before_up = tex_mtl(&ro_cube);
    CHECK(before_up && tex_mtl(&rw_arr) == before_up, "non-IMAGE CUBEMAP and IMAGE 2D_ARRAY share initial backing");
    mtl_reg_tex(625, &rw_arr, NULL); S.img[5][0] = 625;
    NvShader *writer = [NvShader new]; writer->rf.nb = 1; writer->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .rw = 1};
    NvProg *prog = [NvProg new]; prog->sh[5] = writer;
    image_prepare(prog, 1u << 5);
    id<MTLTexture> after_up = tex_mtl(&rw_arr);
    CHECK(after_up && after_up != before_up && (after_up.usage & MTLTextureUsageShaderWrite),
          "image_prepare upgrades shared backing to ShaderWrite");
    CHECK(tex_mtl(&ro_cube) == after_up, "CUBEMAP serial follows upgraded 2D_ARRAY backing");

    mtl_sub_commit(); mtl_drain();
    mtl_alias_drop_pool(&pool); mtl_alias_drop_pool(&other);
    free(mem0); free(mem1);
    printf("cubemap aliases: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
