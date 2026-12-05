// A texture buffer view at a buffer offset below Metal's 16-byte alignment: nvn_mtl.m tbuf_shadow / tbuf_rows_shadow / g_img_wb
// binds aligned copies for direct reads, 2D-row reads, and compute image writebacks. Checks all 3 paths with MTL_DEBUG_LAYER=1.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static const char *k_msl =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct AB { texture_buffer<uint> t [[id(0)]]; };\n"
    "kernel void kd(texture_buffer<uint> t [[texture(0)]], device uint4 *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = t.read(i); }\n"
    "kernel void ka(constant AB &a [[buffer(1)]], device uint4 *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = a.t.read(i); }\n";

static int g_n, g_fail;
static void check(const char *what, int ok, const char *detail) { g_n++; if (!ok) g_fail++; printf("%-70s %s %s\n", what, ok ? "✓" : "✗", ok ? "" : detail); }

enum { N = 64 };
static id<MTLDevice> dev; static id<MTLCommandQueue> q; static id<MTLComputePipelineState> pd, pa; static id<MTLArgumentEncoder> ae;
// Reads N elements of t into o (uint4 each), directly (argbuf 0) or through an argument buffer (argbuf 1)
static void readback(id<MTLTexture> t, int argbuf, uint32_t *o) {
    id<MTLBuffer> ob = [dev newBufferWithLength:N * 16 options:MTLResourceStorageModeShared], ab = [dev newBufferWithLength:ae.encodedLength options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    if (argbuf) { [ae setArgumentBuffer:ab offset:0]; [ae setTexture:t atIndex:0]; [ce setComputePipelineState:pa]; [ce setBuffer:ab offset:0 atIndex:1]; [ce useResource:t usage:MTLResourceUsageRead]; }
    else { [ce setComputePipelineState:pd]; [ce setTexture:t atIndex:0]; }
    [ce setBuffer:ob offset:0 atIndex:0];
    [ce dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    memcpy(o, ob.contents, N * 16);
}

int main(void) { @autoreleasepool {
    dev = MTLCreateSystemDefaultDevice(); NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(k_msl) options:nil error:&err];
    if (!lib) { printf("MSL compile failed: %s\n", err.localizedDescription.UTF8String); return 1; }
    pd = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"kd"] error:&err];
    id<MTLFunction> fa = [lib newFunctionWithName:@"ka"]; pa = [dev newComputePipelineStateWithFunction:fa error:&err]; ae = [fa newArgumentEncoderWithBufferIndex:1];
    q = [dev newCommandQueue];
    const struct { MTLPixelFormat pf; uint32_t bpb, comps; const char *name; } fm[] = {
        { MTLPixelFormatR32Uint, 4, 1, "R32Uint" }, { MTLPixelFormatRG32Uint, 8, 2, "RG32Uint" }, { MTLPixelFormatRG16Uint, 4, 2, "RG16Uint" } };
    size_t len = 64 + N * 16 + 64;
    id<MTLBuffer> pool = [dev newBufferWithLength:len options:MTLResourceStorageModeShared], stage = [dev newBufferWithLength:len options:MTLResourceStorageModeShared];
    uint16_t *w = pool.contents; for (size_t i = 0; i < len / 2; i++) w[i] = (uint16_t)(i * 7 + 1);   // every 16-bit word distinct
    int direct_off = 0, direct_n = 0; char note[160] = "";
    for (int f = 0; f < 3; f++) for (uint32_t off = 0; off < 64; off += 4) {
        if (off % fm[f].bpb) continue;
        NSUInteger row = (N * fm[f].bpb + 15) & ~15u;
        MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:fm[f].pf width:N resourceOptions:pool.resourceOptions usage:MTLTextureUsageShaderRead];
        memcpy(stage.contents, (uint8_t *)pool.contents + off, row);   // what tbuf_shadow does: the bytes from the offset, at an aligned offset of a staging block (0 here)
        id<MTLTexture> copy = [stage newTextureWithDescriptor:d offset:0 bytesPerRow:row], at = [pool newTextureWithDescriptor:d offset:off bytesPerRow:row];
        for (int argbuf = 0; argbuf < 2; argbuf++) {
            uint32_t got[N * 4], raw[N * 4]; int bad = -1, bad_at = -1;
            readback(copy, argbuf, got);
            for (int i = 0; i < N && bad < 0; i++) for (uint32_t c = 0; c < fm[f].comps; c++) {
                const uint8_t *e = (const uint8_t *)pool.contents + off + (size_t)i * fm[f].bpb; uint32_t want = fm[f].bpb / fm[f].comps == 4 ? ((const uint32_t *)e)[c] : ((const uint16_t *)e)[c];
                if (got[4 * i + c] != want) { bad = i; break; }
            }
            char what[96], det[96]; snprintf(what, sizeof what, "%s offset %2u %s: the aligned copy reads the elements at the offset", fm[f].name, off, argbuf ? "argument buffer" : "direct");
            snprintf(det, sizeof det, "element %d wrong", bad); check(what, bad < 0, det);
            if (off & 15) {
                readback(at, argbuf, raw);
                for (int i = 0; i < N && bad_at < 0; i++) if (memcmp(&raw[4 * i], &got[4 * i], 4 * fm[f].comps)) bad_at = i;
                direct_n++; if (bad_at >= 0) { if (!direct_off++) snprintf(note, sizeof note, "first: %s offset %u, element %d", fm[f].name, off, bad_at); }
            }
        }
    }
    printf("views created at an offset below the 16-byte alignment that read wrong on %s: %d of %d (%s)\n", dev.name.UTF8String, direct_off, direct_n, direct_off ? note : "none");

    // Unaligned 8-byte-offset RGBA16F (0x29) 34-element buffer texture: tbuf_as_2d + compute image write staging (SKINNINGCOMPUTE)
    {
        mtl_init();
        size_t pg = (size_t)getpagesize();
        uint8_t *pool_mem = NULL; if (posix_memalign((void **)&pool_mem, pg, pg * 2)) abort();
        memset(pool_mem, 0xA5, pg * 2);
        pool_t pl = {.magic = MAGIC('P','O','O','L'), .mem = pool_mem, .size = pg * 2, .flags = 0};
        mtl_pool_add(pool_mem, pg * 2);
        size_t off = 1032; // 8 past 16-byte alignment
        enum { NE = 34 };
        _Float16 *el = (_Float16 *)(pool_mem + off);
        for (int i = 0; i < NE * 4; i++) el[i] = (_Float16)((i + 1) * 0.25f);
        tex_t tx = {.magic = MAGIC('T','E','X',0), .serial = nvn_new_serial(), .pool = &pl, .mem = pool_mem + off};
        tx.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_RGBA16F, .flags = NVN_TEXTURE_FLAGS_IMAGE, .width = NE, .height = 1, .depth = 1, .levels = 1, .samples = 1};
        tx.L.size = NE * 8;
        mtl_reg_tex(1, &tx, NULL);
        id<MTLTexture> raw_tb = tex_mtl(&tx);
        check("unaligned RGBA16F buffer texture created", raw_tb != nil, "tex_mtl nil");
        uint64_t r2d = 0; id<MTLTexture> rows = tbuf_as_2d(1, raw_tb, &r2d);
        check("unaligned RGBA16F tbuf_as_2d produces 2D rows (34x1)", rows != nil && rows.width == NE && rows.height == 1, "no rows");
        if (rows) {
            id<MTLLibrary> rlib = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                "kernel void r2(texture2d<float> t [[texture(0)]], device half4 *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { if (i < 34u) o[i] = half4(t.read(uint2(i & 16383u, i >> 14u), 0)); }\n"
                "struct WArgs { texture_buffer<half, access::write> img [[id(0)]]; };\n"
                "kernel void wimg(constant WArgs &a [[buffer(0)]], uint i [[thread_position_in_grid]]) { if (i < 34u) a.img.write(half4(half(i + 100.0f), half(i + 0.5f), half(-2.0f), half(1.0f)), i); }\n"
                options:nil error:&err];
            check("unaligned RGBA16F test kernels compile", rlib != nil, err ? err.localizedDescription.UTF8String : "nil");
            id<MTLComputePipelineState> rps = [g_dev newComputePipelineStateWithFunction:[rlib newFunctionWithName:@"r2"] error:&err];
            id<MTLBuffer> ro = [g_dev newBufferWithLength:NE * 8 options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> rcb = [q commandBuffer]; id<MTLComputeCommandEncoder> rce = [rcb computeCommandEncoder];
            [rce setComputePipelineState:rps]; [rce setTexture:rows atIndex:0]; [rce setBuffer:ro offset:0 atIndex:0];
            [rce dispatchThreads:MTLSizeMake(NE, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [rce endEncoding]; [rcb commit]; [rcb waitUntilCompleted];
            int rbad = 0; const _Float16 *got_r = ro.contents;
            for (int i = 0; i < NE * 4; i++) if (got_r[i] != el[i]) rbad++;
            check("unaligned RGBA16F 2D-row read matches all 34 elements", rbad == 0, "element mismatch");

            id<MTLFunction> wf = [rlib newFunctionWithName:@"wimg"];
            NvShader *cs = [NvShader new];
            cs->fn = fn4_note(wf, rlib, @"wimg", nil); cs->stage = 5;
            cs->rf.route_b = 1; cs->rf.nb = 1; cs->rf.abi = 0;
            cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .rw = 1, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_FLOAT, .reg = 0, .aid = 0};
            cs->rf.tg[0] = 32; cs->rf.tg[1] = 1; cs->rf.tg[2] = 1;
            cs->ae = [cs->fn newArgumentEncoderWithBufferIndex:0]; cs->arg_len = cs->ae.encodedLength;
            NvProg *pr = [NvProg new]; pr->sh[5] = cs;
            prog_t cprog = {.magic = MAGIC('P','R','O','G'), .serial = nvn_new_serial(), .nstage = 1};
            serial_put(cprog.serial, pr);
            mtl_sub_begin(); state_reset(); S.cprog = &cprog; S.img[5][0] = 1;
            p_dispatch dp = {.x = 2, .y = 1, .z = 1};
            dispatch(&dp);
            mtl_sub_commit(); mtl_drain();
            check("unaligned RGBA16F compute write completes without GPU error", !mtl_last_commit_error(), "commit err");
            int wbad = 0;
            for (int i = 0; i < NE; i++) {
                _Float16 e0 = (_Float16)(i + 100.0f), e1 = (_Float16)(i + 0.5f), e2 = (_Float16)(-2.0f), e3 = (_Float16)(1.0f);
                if (el[4 * i] != e0 || el[4 * i + 1] != e1 || el[4 * i + 2] != e2 || el[4 * i + 3] != e3) wbad++;
            }
            check("unaligned RGBA16F compute write updates all 34 elements at +8 offset", wbad == 0, "writeback mismatch");
            int gbad = 0;
            for (size_t i = off - 8; i < off; i++) if (pool_mem[i] != 0xA5) gbad++;
            for (size_t i = off + NE * 8; i < off + NE * 8 + 16; i++) if (pool_mem[i] != 0xA5) gbad++;
            check("unaligned compute writeback preserves guard bytes before/after view", gbad == 0, "guard clobbered");
        }
        free(pool_mem);
    }

    // Aligned RGBA32F (0x2E) + unaligned (+8) RGBA16F (0x29) bound on the same reg=0 as both texture_buffer<uint> (ro) and float/half image (rw):
    // must succeed on the very first dispatch with 0 PixelFormatView upgrades (g_pfv_upgrades unchanged).
    {
        size_t pg = (size_t)getpagesize();
        uint8_t *pm = NULL; if (posix_memalign((void **)&pm, pg, pg * 4)) abort();
        memset(pm, 0x5A, pg * 4);
        pool_t pl = {.magic = MAGIC('P','O','O','L'), .mem = pm, .size = pg * 4, .flags = 0};
        mtl_pool_add(pm, pg * 4);
        id<MTLLibrary> clib = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct DualF32 { texture_buffer<uint> ro [[id(0)]]; texture_buffer<float, access::write> rw [[id(1)]]; };\n"
            "kernel void df32(constant DualF32 &a [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
            "    if (i < 16u) { uint4 u = a.ro.read(i); a.rw.write(as_type<float4>(u ^ uint4(0x11111111u, 0x22222222u, 0x33333333u, 0x44444444u)), i); }\n"
            "}\n"
            "struct DualF16 { texture_buffer<uint> ro [[id(0)]]; texture_buffer<half, access::write> rw [[id(1)]]; };\n"
            "kernel void df16(constant DualF16 &a [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
            "    if (i < 16u) { uint4 u = a.ro.read(i); uint2 p = u.xy ^ uint2(0x01020304u, 0x05060708u); a.rw.write(as_type<half4>(p), i); }\n"
            "}\n" options:nil error:&err];
        check("dual-class compute test kernels compile", clib != nil, err ? err.localizedDescription.UTF8String : "nil");

        uint64_t up0 = g_pfv_upgrades;
        // Part A: 16-byte-aligned RGBA32F (tid=2)
        size_t off32 = 1024;
        uint32_t *u32 = (uint32_t *)(pm + off32), exp32[16 * 4];
        for (int i = 0; i < 16 * 4; i++) {
            u32[i] = 0x3f800000u ^ (uint32_t)(i * 0x010101u);
            uint32_t xorv[4] = {0x11111111u, 0x22222222u, 0x33333333u, 0x44444444u};
            exp32[i] = u32[i] ^ xorv[i & 3];
        }
        tex_t tx32 = {.magic = MAGIC('T','E','X',0), .serial = nvn_new_serial(), .pool = &pl, .mem = pm + off32};
        tx32.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_RGBA32F, .flags = NVN_TEXTURE_FLAGS_IMAGE, .width = 16, .height = 1, .depth = 1, .levels = 1, .samples = 1};
        tx32.L.size = 16 * 16;
        mtl_reg_tex(2, &tx32, NULL);

        NvShader *cs32 = [NvShader new];
        cs32->fn = fn4_note([clib newFunctionWithName:@"df32"], clib, @"df32", nil); cs32->stage = 5;
        cs32->rf.route_b = 1; cs32->rf.nb = 2; cs32->rf.abi = 0;
        cs32->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .rw = 0, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_UINT, .reg = 0, .aid = 0};
        cs32->rf.b[1] = (nvn_rbind){.kind = NVN_RB_IMG, .rw = 1, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_FLOAT, .reg = 0, .aid = 1};
        cs32->rf.tg[0] = 32; cs32->rf.tg[1] = 1; cs32->rf.tg[2] = 1;
        cs32->ae = [cs32->fn newArgumentEncoderWithBufferIndex:0]; cs32->arg_len = cs32->ae.encodedLength;
        NvProg *pr32 = [NvProg new]; pr32->sh[5] = cs32;
        prog_t cp32 = {.magic = MAGIC('P','R','O','G'), .serial = nvn_new_serial(), .nstage = 1};
        serial_put(cp32.serial, pr32);

        // Part B: unaligned (+8 mod 16) RGBA16F (tid=3)
        size_t off16 = 2048 + 8;
        uint32_t *u16 = (uint32_t *)(pm + off16), exp16[16 * 2];
        for (int i = 0; i < 16 * 2; i++) {
            u16[i] = 0x3c003c00u ^ (uint32_t)(i * 0x010203u);
            exp16[i] = u16[i] ^ ((i & 1) ? 0x05060708u : 0x01020304u);
        }
        tex_t tx16 = {.magic = MAGIC('T','E','X',0), .serial = nvn_new_serial(), .pool = &pl, .mem = pm + off16};
        tx16.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_RGBA16F, .flags = NVN_TEXTURE_FLAGS_IMAGE, .width = 16, .height = 1, .depth = 1, .levels = 1, .samples = 1};
        tx16.L.size = 16 * 8;
        mtl_reg_tex(3, &tx16, NULL);

        NvShader *cs16 = [NvShader new];
        cs16->fn = fn4_note([clib newFunctionWithName:@"df16"], clib, @"df16", nil); cs16->stage = 5;
        cs16->rf.route_b = 1; cs16->rf.nb = 2; cs16->rf.abi = 0;
        cs16->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .rw = 0, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_UINT, .reg = 0, .aid = 0};
        cs16->rf.b[1] = (nvn_rbind){.kind = NVN_RB_IMG, .rw = 1, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_FLOAT, .reg = 0, .aid = 1};
        cs16->rf.tg[0] = 32; cs16->rf.tg[1] = 1; cs16->rf.tg[2] = 1;
        cs16->ae = [cs16->fn newArgumentEncoderWithBufferIndex:0]; cs16->arg_len = cs16->ae.encodedLength;
        NvProg *pr16 = [NvProg new]; pr16->sh[5] = cs16;
        prog_t cp16 = {.magic = MAGIC('P','R','O','G'), .serial = nvn_new_serial(), .nstage = 1};
        serial_put(cp16.serial, pr16);

        mtl_sub_begin(); state_reset();
        p_dispatch dp = {.x = 1, .y = 1, .z = 1};
        S.cprog = &cp32; S.img[5][0] = 2; dispatch(&dp);
        S.cprog = &cp16; S.img[5][0] = 3; dispatch(&dp);
        mtl_sub_commit(); mtl_drain();

        check("dual-class aligned RGBA32F first compute dispatch produces exact bits", memcmp(u32, exp32, sizeof exp32) == 0, "bits mismatch");
        check("dual-class unaligned (+8) RGBA16F first compute dispatch produces exact bits", memcmp(u16, exp16, sizeof exp16) == 0, "bits mismatch");
        check("dual-class buffer texture dispatches trigger zero PFV upgrades", g_pfv_upgrades == up0, "unexpected upgrade");
        free(pm);
    }

    printf("%d checks, %d failed\n", g_n, g_fail);
    return g_fail ? 1 : 0;
}}
