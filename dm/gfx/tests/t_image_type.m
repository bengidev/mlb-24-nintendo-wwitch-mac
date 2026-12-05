// Type-compatible writable image views (img_fit_type / img_binding): a 2D mip view bound to a shader's
// texture2d_array<float, access::write> (and 2DArray -> texture2d) gets an unswizzled root-backed view so
// writes land in the expected mip/slice with Metal residency intact; unbridgeable types fall back to the write sink.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static void seed_rg32f(id<MTLTexture> tex, NSUInteger level, NSUInteger slice, float r, float g) {
    NSUInteger w = tex.width >> level, h = tex.height >> level;
    if (!w) w = 1;
    if (!h) h = 1;
    NSUInteger row = w * 8, bytes = row * h;
    id<MTLBuffer> buf = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    float *p = buf.contents;
    for (NSUInteger i = 0; i < w * h; i++) { p[2 * i] = r; p[2 * i + 1] = g; }
    res_add(buf);
    mtl_sub_begin();
    enc_b_copy_buffer_texture(blit(), buf, 0, row, bytes, MTLSizeMake(w, h, 1), tex, slice, level, MTLOriginMake(0, 0, 0));
    mtl_sub_commit(); mtl_drain();
    CHECK(!mtl_last_commit_error(), "seed rg32f completed");
    res_remove(buf);
}

static void read_rg32f(id<MTLTexture> tex, NSUInteger level, NSUInteger slice, float *out) {
    NSUInteger w = tex.width >> level, h = tex.height >> level;
    if (!w) w = 1;
    if (!h) h = 1;
    NSUInteger row = w * 8, bytes = row * h;
    id<MTLBuffer> buf = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = q_cb(); id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:tex sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
              toBuffer:buf destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:bytes];
    [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
    CHECK(cb.status == MTLCommandBufferStatusCompleted && !cb.error, "readback completed");
    memcpy(out, buf.contents, bytes);
}

static void run_indirect_write(id<MTLComputePipelineState> ps, uint64_t rid, NSUInteger w, NSUInteger h) {
    NSError *error = nil;
    id<MTLBuffer> args = [g_dev newBufferWithLength:8 options:MTLResourceStorageModeShared];
    *(uint64_t *)args.contents = rid;
    res_add(args);
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 1;
    id<MTL4ArgumentTable> at = rec_table([g_dev newArgumentTableWithDescriptor:ad error:&error]);
    [at setAddress:args.gpuAddress atIndex:0];
    mtl_sub_begin();
    id<MTL4ComputeCommandEncoder> e = enc_c_begin(nil);
    [e setArgumentTable:at];
    enc_c_pso(e, ps);
    enc_c_dispatch(e, MTLSizeMake(1, 1, 1), MTLSizeMake(w, h, 1));
    enc_c_end(e);
    mtl_sub_commit(); mtl_drain();
    CHECK(!mtl_last_commit_error(), "indirect compute image write completed");
    res_remove(args);
}

int main(void) { @autoreleasepool {
    mtl_init();
    NSError *error = nil;
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Args2DArr { texture2d_array<float, access::write> out [[id(0)]]; };\n"
        "kernel void w_2darr(constant Args2DArr& a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    a.out.write(float4(3.5f, 4.75f, 0.0f, 0.0f), p, 0);\n"
        "}\n"
        "struct Args2D { texture2d<float, access::write> out [[id(0)]]; };\n"
        "kernel void w_2d(constant Args2D& a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    a.out.write(float4(7.0f, 9.0f, 0.0f, 0.0f), p);\n"
        "}\n";
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:src options:nil error:&error];
    CHECK(lib != nil, "test compute shaders compile");
    id<MTLComputePipelineState> ps_2darr = lib ? [g_dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"w_2darr"] error:&error] : nil;
    id<MTLComputePipelineState> ps_2d = lib ? [g_dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"w_2d"] error:&error] : nil;
    CHECK(ps_2darr != nil && ps_2d != nil, "compute pipelines built");
    if (!ps_2darr || !ps_2d) return 2;

    // Case 1: 2D mip-1 view bound as texture2d_array<float, access::write> (MLB 24 crowd mipmap pattern).
    tex_t t2d = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 99601, .off = 0};
    t2d.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RG32F,
                          .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE | NVN_TEXTURE_FLAGS_IMAGE,
                          .width = 16, .height = 16, .depth = 1, .levels = 3, .samples = 1};
    nvn_tex_layout(&t2d.d, &t2d.L);
    mtl_tex_init(&t2d);
    id<MTLTexture> root2d = tex_mtl(&t2d);
    CHECK(root2d && root2d.textureType == MTLTextureType2D && (root2d.usage & MTLTextureUsageShaderWrite), "root 2D RG32F writable texture created");
    seed_rg32f(root2d, 0, 0, 1.25f, 2.5f);
    seed_rg32f(root2d, 1, 0, 0.125f, 0.25f);

    view_t mip1 = {.set_levels = 1, .base_level = 1, .nlevels = 1};
    mtl_reg_image(610, &t2d, &mip1);

    nvn_rbind b_2darr = {.kind = NVN_RB_IMG, .rw = 1, .dtt = MTLTextureType2DArray, .dpf = NVN_DPF_FLOAT, .reg = 0};
    nvn_rbind b_2d = {.kind = NVN_RB_IMG, .rw = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .reg = 0};
    nvn_rbind b_3d = {.kind = NVN_RB_IMG, .rw = 1, .dtt = MTLTextureType3D, .dpf = NVN_DPF_FLOAT, .reg = 0};

    os_unfair_lock_lock(&g_rmu);
    uint64_t rid_arr = 0, rid_arr2 = 0, rid_2d = 0, rid_arr3 = 0;
    int real_arr = 0, real_arr2 = 0, real_2d = 0, real_arr3 = 0;
    id<MTLTexture> img_arr = img_binding(610, &b_2darr, &rid_arr, &real_arr);
    id<MTLTexture> img_arr2 = img_binding(610, &b_2darr, &rid_arr2, &real_arr2);
    id<MTLTexture> img_2d = img_binding(610, &b_2d, &rid_2d, &real_2d);
    id<MTLTexture> img_arr3 = img_binding(610, &b_2darr, &rid_arr3, &real_arr3);
    os_unfair_lock_unlock(&g_rmu);

    CHECK(real_arr && real_arr2 && img_arr && img_arr == img_arr2 && rid_arr == rid_arr2, "2D -> 2DArray image view is created and cached");
    CHECK(img_arr.textureType == MTLTextureType2DArray && img_arr.parentTexture == root2d, "adapted view has 2DArray type and root parent");
    CHECK(img_arr.parentRelativeLevel == 1 && img_arr.mipmapLevelCount == 1 && img_arr.arrayLength == 1, "adapted view preserves mip level 1 and 1 slice");
    CHECK((img_arr.usage & MTLTextureUsageShaderWrite) && rid_arr == img_arr.gpuResourceID._impl, "adapted view keeps ShaderWrite and matches resource ID");
    CHECK(real_2d && img_2d.textureType == MTLTextureType2D && img_2d.parentRelativeLevel == 1, "same descriptor still binds as 2D when shader declares 2D");
    CHECK(real_arr3 && img_arr3.textureType == MTLTextureType2DArray && img_arr3.parentRelativeLevel == 1, "2DArray view rebuilds after type change");

    run_indirect_write(ps_2darr, rid_arr3, 8, 8);
    float px0[16 * 16 * 2], px1[8 * 8 * 2];
    read_rg32f(root2d, 1, 0, px1);
    int mip1_ok = 1;
    for (int i = 0; i < 64; i++) mip1_ok &= px1[2 * i] == 3.5f && px1[2 * i + 1] == 4.75f;
    CHECK(mip1_ok, "2DArray image compute writes land in mip 1 of the root 2D texture");
    read_rg32f(root2d, 0, 0, px0);
    int mip0_ok = 1;
    for (int i = 0; i < 256; i++) mip0_ok &= px0[2 * i] == 1.25f && px0[2 * i + 1] == 2.5f;
    CHECK(mip0_ok, "mip 0 of the root 2D texture stays untouched");

    // Case 2: 2DArray mip-1 view bound as texture2d<float, access::write> writes slice 0 and leaves slice 1 untouched.
    tex_t tarr = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 99602, .off = 1 << 20};
    tarr.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D_ARRAY, .format = NVN_FORMAT_RG32F,
                           .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE | NVN_TEXTURE_FLAGS_IMAGE,
                           .width = 8, .height = 8, .depth = 2, .levels = 2, .samples = 1};
    nvn_tex_layout(&tarr.d, &tarr.L);
    mtl_tex_init(&tarr);
    id<MTLTexture> root_arr = tex_mtl(&tarr);
    CHECK(root_arr && root_arr.textureType == MTLTextureType2DArray, "root 2DArray RG32F texture created");
    seed_rg32f(root_arr, 1, 0, 0.5f, 0.5f);
    seed_rg32f(root_arr, 1, 1, 0.5f, 0.5f);
    view_t mip1_slices = {.set_levels = 1, .base_level = 1, .nlevels = 1, .set_layers = 1, .min_layer = 0, .nlayers = 2};
    mtl_reg_image(611, &tarr, &mip1_slices);

    os_unfair_lock_lock(&g_rmu);
    uint64_t rid_s2d = 0; int real_s2d = 0;
    id<MTLTexture> img_s2d = img_binding(611, &b_2d, &rid_s2d, &real_s2d);
    os_unfair_lock_unlock(&g_rmu);
    CHECK(real_s2d && img_s2d && img_s2d.textureType == MTLTextureType2D && img_s2d.parentTexture == root_arr, "2DArray -> 2D image view created from root");
    CHECK(img_s2d.parentRelativeLevel == 1 && img_s2d.parentRelativeSlice == 0 && img_s2d.arrayLength == 1, "2D view covers mip 1 slice 0");

    run_indirect_write(ps_2d, rid_s2d, 4, 4);
    float s0[4 * 4 * 2], s1[4 * 4 * 2];
    read_rg32f(root_arr, 1, 0, s0);
    read_rg32f(root_arr, 1, 1, s1);
    int slice0_ok = 1, slice1_ok = 1;
    for (int i = 0; i < 16; i++) {
        slice0_ok &= s0[2 * i] == 7.0f && s0[2 * i + 1] == 9.0f;
        slice1_ok &= s1[2 * i] == 0.5f && s1[2 * i + 1] == 0.5f;
    }
    CHECK(slice0_ok && slice1_ok, "2D image write lands in slice 0 of mip 1 and preserves slice 1");

    // Case 3: Unbridgeable type mismatch (2D bound to 3D slot) falls back cleanly to write sink.
    os_unfair_lock_lock(&g_rmu);
    uint64_t rid_3d = 0; int real_3d = 1;
    id<MTLTexture> sink_3d = img_binding(610, &b_3d, &rid_3d, &real_3d);
    os_unfair_lock_unlock(&g_rmu);
    CHECK(!real_3d && sink_3d && sink_3d.textureType == MTLTextureType3D && rid_3d == sink_3d.gpuResourceID._impl, "2D -> 3D image mismatch falls back to 3D write sink");

    printf("image type adaptation: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
