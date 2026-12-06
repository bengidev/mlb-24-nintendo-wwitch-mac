// NVN readback contract: a pending clear must reach both GPU buffer copies and CPU reads.
// Expected 8x4 RGBA values are literal bytes, independent of the Metal replay's state.
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int cases, failed;
#define EXPECT(n,w,v) do { int a=(w), b=(v); cases++; printf("%s expected %d -> got %d %s\n",n,a,b,a==b?"PASS":"FAIL"); failed+=a!=b; } while (0)

// Observe the real readback buffer without retaining it. The caller's outer pool stays open,
// as on a long-lived guest thread; ReadTexels must drain its own temporary Metal objects.
@interface ReadbackDevice : NSObject
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic, weak) id<MTLBuffer> lastBuffer;
@property(nonatomic) NSUInteger allocations;
@end
@implementation ReadbackDevice
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    id<MTLBuffer> buffer = [_device newBufferWithLength:length options:options];
    _lastBuffer = buffer; _allocations++; return buffer;
}
- (id)forwardingTargetForSelector:(SEL)selector { (void)selector; return _device; }
@end

// A texture in a sparse virtual pool takes its content from what the pool's page table maps (nvn_sparse_copy), unmapped pages as 0. ReadTexels reads it there on whatever thread asks:
// Tears of the Kingdom reads such textures on its own threads (bake::ModuleMgr), and resolving the host texture there uploaded it outside the submit thread (up_owner_check aborted, #471)
typedef struct { const NVNtexture *t; const NVNcopyRegion *r; uint8_t *dst; } read_job;
static void *read_on_thread(void *p) { read_job *j = p; h_nvnTextureReadTexels(j->t, NULL, j->r, j->dst); return NULL; }
static void sparse_reads(const NVNcopyRegion *region, const uint8_t expected[4]) {
    size_t len = 4 * (size_t)getpagesize();
    uint8_t *phys = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); if (phys == MAP_FAILED) abort();
    pool_t physical, sparse; pool_builder_t pb = {.mem=phys, .size=len, .flags=0x24};
    EXPECT("physical pool init", 1, h_nvnMemoryPoolInitialize((NVNmemoryPool *)&physical, (const NVNmemoryPoolBuilder *)&pb));
    pb = (pool_builder_t){.size=DM_GAME_APP_POOL + 4 * len, .flags=NVN_MEMORY_POOL_FLAGS_VIRTUAL};   // larger than the application pool: sparse
    EXPECT("sparse pool init", 1, h_nvnMemoryPoolInitialize((NVNmemoryPool *)&sparse, (const NVNmemoryPoolBuilder *)&pb));
    map_req map = {.phys=(NVNmemoryPool *)&physical, .size=len};   // [0, len) mapped, the rest not
    EXPECT("sparse mapping", 1, h_nvnMemoryPoolMapVirtual((NVNmemoryPool *)&sparse, 1, (const NVNmappingRequest *)&map));
    EXPECT("pool reads through its page table", 1, nvn_sparse_pool(&sparse));
    for (size_t i = 0; i < len / 4; i++) memcpy(phys + i * 4, expected, 4);   // every texel the same, whatever the block-linear order
    NVNtextureBuilder tb; NVNtexture mapped, unmapped; h_nvnTextureBuilderSetDefaults(&tb); h_nvnTextureBuilderSetWidth(&tb, 8);
    h_nvnTextureBuilderSetHeight(&tb, 4); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&sparse, 0); EXPECT("mapped sparse texture init", 1, h_nvnTextureInitialize(&mapped, &tb));
    h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&sparse, 2 * len); EXPECT("unmapped sparse texture init", 1, h_nvnTextureInitialize(&unmapped, &tb));
    static const uint8_t zero[4];
    for (int other = 1; other >= 0; other--) for (int m = 0; m < 2; m++) {   // a game thread first (the texture not resolved yet), then the submit thread (this one: mtl_sub_begin ran here)
        uint8_t cpu[128]; memset(cpu, 0xEE, sizeof cpu); read_job j = {m ? &unmapped : &mapped, region, cpu};
        if (other) { pthread_t th; pthread_create(&th, NULL, read_on_thread, &j); pthread_join(th, NULL); } else read_on_thread(&j);
        int bad = 0; for (int i = 0; i < 32; i++) bad += memcmp(cpu + i * 4, m ? zero : expected, 4) != 0;
        char name[128]; snprintf(name, sizeof name, "sparse texture, %s pages, ReadTexels on %s thread, 32 literal pixels", m ? "unmapped" : "mapped", other ? "a game" : "the submit");
        EXPECT(name, 0, bad);
    }
    h_nvnTextureFinalize(&unmapped); h_nvnTextureFinalize(&mapped);
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&sparse); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&physical); munmap(phys, len);
}

static int alias_cached(const tex_t *t) {
    alias_key ak = alias_key_for(t);
    pthread_mutex_lock(&g_smu);
    int r = hm_get_id(&g_alias, &ak) != nil;
    pthread_mutex_unlock(&g_smu);
    return r;
}

static void init_storage_reads(void) {
    // 1. CPU_UNCACHED | GPU_CACHED initial content (RGBA8 8x4 + BC7_SRGB 8x8), read off-thread before first GPU use:
    //    ReadTexels must deswizzle guest memory without resolving an all-zero host texture into g_alias / g_by_serial,
    //    and a subsequent submit-thread GPU resolve must upload the exact initial bytes via tex_init_fill.
    const size_t psz = 524288;
    void *umem = NULL, *cmem = NULL, *kmem = NULL;
    if (posix_memalign(&umem, getpagesize(), psz) || posix_memalign(&cmem, getpagesize(), 262144) || posix_memalign(&kmem, getpagesize(), 262144)) abort();
    memset(umem, 0, psz); memset(cmem, 0, 262144); memset(kmem, 0, 262144);

    NVNmemoryPool upool_s, cpool_s, kpool_s;
    pool_builder_t pb = {.mem = umem, .size = psz, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    EXPECT("init_storage: uncached pool init", 1, h_nvnMemoryPoolInitialize(&upool_s, (const NVNmemoryPoolBuilder *)&pb));
    pb = (pool_builder_t){.mem = cmem, .size = 262144, .flags = 0};
    EXPECT("init_storage: cmd pool init", 1, h_nvnMemoryPoolInitialize(&cpool_s, (const NVNmemoryPoolBuilder *)&pb));
    pb = (pool_builder_t){.mem = kmem, .size = 262144, .flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    EXPECT("init_storage: cached pool init", 1, h_nvnMemoryPoolInitialize(&kpool_s, (const NVNmemoryPoolBuilder *)&pb));

    NVNtextureBuilder tb;
    h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetFlags(&tb, 0);
    h_nvnTextureBuilderSetWidth(&tb, 8);
    h_nvnTextureBuilderSetHeight(&tb, 4);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, &upool_s, 0x10000);
    NVNtexture ur8, ur8_alias;
    EXPECT("init_storage: uncached RGBA8 init", 1, h_nvnTextureInitialize(&ur8, &tb));
    EXPECT("init_storage: uncached RGBA8 alias init", 1, h_nvnTextureInitialize(&ur8_alias, &tb));

    uint8_t lin_rgba[128];
    for (int i = 0; i < 32; i++) {
        lin_rgba[i * 4 + 0] = (uint8_t)(0x20 + i * 3);
        lin_rgba[i * 4 + 1] = (uint8_t)(0x40 + i * 2);
        lin_rgba[i * 4 + 2] = (uint8_t)(0x80 + i);
        lin_rgba[i * 4 + 3] = 0xff;
    }
    EXPECT("init_storage: swizzle RGBA8 succeeds", 0, nvn_swizzle(&TX(&ur8)->d, 0, 0, lin_rgba, 32, (uint8_t *)umem + 0x10000));

    NVNcopyRegion r8 = {0, 0, 0, 8, 4, 1};
    uint8_t cpu_rgba[128]; memset(cpu_rgba, 0xEE, sizeof cpu_rgba);
    read_job j8 = {&ur8, &r8, cpu_rgba};
    pthread_t th; pthread_create(&th, NULL, read_on_thread, &j8); pthread_join(th, NULL);
    EXPECT("init_storage: off-thread ReadTexels uncached RGBA8 matches", 0, memcmp(cpu_rgba, lin_rgba, sizeof lin_rgba) != 0);
    EXPECT("init_storage: off-thread ReadTexels RGBA8 leaves serial uncached", 1, tex_get(TX(&ur8)->serial) == nil);
    EXPECT("init_storage: off-thread ReadTexels RGBA8 leaves g_alias uncached", 0, alias_cached(TX(&ur8)));

    // BC7_SRGB (0x4e, 8x8 = 2x2 blocks = 64 bytes)
    h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetFlags(&tb, 0);
    h_nvnTextureBuilderSetWidth(&tb, 8);
    h_nvnTextureBuilderSetHeight(&tb, 8);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_BPTC_UNORM_SRGB);
    h_nvnTextureBuilderSetStorage(&tb, &upool_s, 0x20000);
    NVNtexture ubc7, ubc7_alias;
    EXPECT("init_storage: uncached BC7_SRGB init", 1, h_nvnTextureInitialize(&ubc7, &tb));
    EXPECT("init_storage: uncached BC7_SRGB alias init", 1, h_nvnTextureInitialize(&ubc7_alias, &tb));

    uint8_t lin_bc7[64];
    for (int i = 0; i < 64; i++) lin_bc7[i] = (uint8_t)(0xA1 ^ (i * 7));
    EXPECT("init_storage: swizzle BC7_SRGB succeeds", 0, nvn_swizzle(&TX(&ubc7)->d, 0, 0, lin_bc7, 32, (uint8_t *)umem + 0x20000));

    NVNcopyRegion rbc7 = {0, 0, 0, 8, 8, 1};
    uint8_t cpu_bc7[64]; memset(cpu_bc7, 0xEE, sizeof cpu_bc7);
    read_job jbc7 = {&ubc7, &rbc7, cpu_bc7};
    pthread_create(&th, NULL, read_on_thread, &jbc7); pthread_join(th, NULL);
    EXPECT("init_storage: off-thread ReadTexels uncached BC7_SRGB matches", 0, memcmp(cpu_bc7, lin_bc7, sizeof lin_bc7) != 0);
    EXPECT("init_storage: off-thread ReadTexels BC7_SRGB leaves serial uncached", 1, tex_get(TX(&ubc7)->serial) == nil);
    EXPECT("init_storage: off-thread ReadTexels BC7_SRGB leaves g_alias uncached", 0, alias_cached(TX(&ubc7)));

    // 2. CPU_CACHED | GPU_CACHED + nvnMemoryPoolFlushMappedRange before first GPU use
    h_nvnTextureBuilderSetStorage(&tb, &kpool_s, 0x10000);
    NVNtexture fbc7, fbc7_alias;
    EXPECT("init_storage: cached BC7_SRGB init", 1, h_nvnTextureInitialize(&fbc7, &tb));
    EXPECT("init_storage: cached BC7_SRGB alias init", 1, h_nvnTextureInitialize(&fbc7_alias, &tb));
    uint8_t lin_fbc7[64];
    for (int i = 0; i < 64; i++) lin_fbc7[i] = (uint8_t)(0x5B + i * 3);
    EXPECT("init_storage: swizzle cached BC7_SRGB succeeds", 0, nvn_swizzle(&TX(&fbc7)->d, 0, 0, lin_fbc7, 32, (uint8_t *)kmem + 0x10000));
    h_nvnMemoryPoolFlushMappedRange(&kpool_s, 0x10000, TX(&fbc7)->L.size);

    memset(cpu_bc7, 0xEE, sizeof cpu_bc7);
    read_job jfbc7 = {&fbc7, &rbc7, cpu_bc7};
    pthread_create(&th, NULL, read_on_thread, &jfbc7); pthread_join(th, NULL);
    EXPECT("init_storage: off-thread ReadTexels flushed BC7_SRGB matches", 0, memcmp(cpu_bc7, lin_fbc7, sizeof lin_fbc7) != 0);
    EXPECT("init_storage: off-thread ReadTexels flushed leaves serial uncached", 1, tex_get(TX(&fbc7)->serial) == nil);
    EXPECT("init_storage: off-thread ReadTexels flushed leaves g_alias uncached", 0, alias_cached(TX(&fbc7)));

    // Resolve aliases on submit thread via GPU CopyTextureToBuffer -> proves tex_init_fill succeeded after off-thread reads
    uint8_t *out_r8 = (uint8_t *)cmem + 0x20000; memset(out_r8, 0xEE, 256);
    uint8_t *out_ubc7 = (uint8_t *)cmem + 0x21000; memset(out_ubc7, 0xEE, 256);
    uint8_t *out_fbc7 = (uint8_t *)cmem + 0x22000; memset(out_fbc7, 0xEE, 256);

    NVNcommandBuffer cmd; EXPECT("init_storage: cmd init", 1, h_nvnCommandBufferInitialize(&cmd, NULL));
    h_nvnCommandBufferAddCommandMemory(&cmd, &cpool_s, 0, 65536);
    h_nvnCommandBufferBeginRecording(&cmd);
    h_nvnCommandBufferSetCopyRowStride(&cmd, 64);
    h_nvnCommandBufferCopyTextureToBuffer(&cmd, &ur8_alias, NULL, &r8, (NVNbufferAddress)out_r8, 0);
    h_nvnCommandBufferSetCopyRowStride(&cmd, 0);
    h_nvnCommandBufferCopyTextureToBuffer(&cmd, &ubc7_alias, NULL, &rbc7, (NVNbufferAddress)out_ubc7, 0);
    h_nvnCommandBufferCopyTextureToBuffer(&cmd, &fbc7_alias, NULL, &rbc7, (NVNbufferAddress)out_fbc7, 0);

    // 3. GPU-written CPU_UNCACHED texture: guest holds pattern A, GPU clears to color B, off-thread + on-thread ReadTexels return B
    h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetFlags(&tb, 0);
    h_nvnTextureBuilderSetWidth(&tb, 8);
    h_nvnTextureBuilderSetHeight(&tb, 4);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, &upool_s, 0x30000);
    NVNtexture ugpu;
    EXPECT("init_storage: uncached gpu-written init", 1, h_nvnTextureInitialize(&ugpu, &tb));
    uint8_t pat_a[128];
    for (int i = 0; i < 32; i++) { pat_a[i * 4 + 0] = 0x11; pat_a[i * 4 + 1] = 0x22; pat_a[i * 4 + 2] = 0x33; pat_a[i * 4 + 3] = 0xff; }
    EXPECT("init_storage: swizzle pat A succeeds", 0, nvn_swizzle(&TX(&ugpu)->d, 0, 0, pat_a, 32, (uint8_t *)umem + 0x30000));
    const NVNtexture *targets[] = {&ugpu}; const NVNtextureView *views[] = {NULL};
    h_nvnCommandBufferSetRenderTargets(&cmd, 1, targets, views, NULL, NULL);
    float col_b[] = {0.2f, 0.4f, 0.6f, 1.f};
    h_nvnCommandBufferClearColor(&cmd, 0, col_b, 15);

    NVNsync sync; h_nvnSyncInitialize(&sync, NULL);
    h_nvnCommandBufferFenceSync(&cmd, &sync, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
    NVNcommandHandle h = h_nvnCommandBufferEndRecording(&cmd);
    state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin(); mtl_exec((const uint8_t *)h); mtl_sub_commit();
    int wait = h_nvnSyncWait(&sync, 5000000000ull); EXPECT("init_storage: fence wait", 1, wait == 0 || wait == 1);
    EXPECT("init_storage: GPU success", 0, mtl_last_commit_error());

    int bad_gpu = 0;
    for (int y = 0; y < 4; y++) bad_gpu += memcmp(out_r8 + y * 64, lin_rgba + y * 32, 32) != 0;
    EXPECT("init_storage: submit-thread GPU uncached RGBA8 matches initial bytes", 0, bad_gpu);
    EXPECT("init_storage: submit-thread GPU uncached BC7_SRGB matches initial bytes", 0, memcmp(out_ubc7, lin_bc7, sizeof lin_bc7) != 0);
    EXPECT("init_storage: submit-thread GPU flushed BC7_SRGB matches initial bytes", 0, memcmp(out_fbc7, lin_fbc7, sizeof lin_fbc7) != 0);

    static const uint8_t expected_b[] = {51, 102, 153, 255};
    memset(cpu_rgba, 0xEE, sizeof cpu_rgba);
    read_job jgpu = {&ugpu, &r8, cpu_rgba};
    pthread_create(&th, NULL, read_on_thread, &jgpu); pthread_join(th, NULL);
    bad_gpu = 0; for (int i = 0; i < 32; i++) bad_gpu += memcmp(cpu_rgba + i * 4, expected_b, 4) != 0;
    EXPECT("init_storage: GPU-written uncached off-thread ReadTexels returns clear color B", 0, bad_gpu);
    memset(cpu_rgba, 0xEE, sizeof cpu_rgba);
    h_nvnTextureReadTexels(&ugpu, NULL, &r8, cpu_rgba);
    bad_gpu = 0; for (int i = 0; i < 32; i++) bad_gpu += memcmp(cpu_rgba + i * 4, expected_b, 4) != 0;
    EXPECT("init_storage: GPU-written uncached submit-thread ReadTexels returns clear color B", 0, bad_gpu);

    // 4. Compute-written BC alias: when a raw-block partner is in g_alias + g_bc_raw_written,
    //    tex_read_init_storage must return 0 for the matching BC texture even with non-zero CPU_UNCACHED storage.
    h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetFlags(&tb, 0);
    h_nvnTextureBuilderSetWidth(&tb, 2);
    h_nvnTextureBuilderSetHeight(&tb, 2);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA32UI);
    h_nvnTextureBuilderSetStorage(&tb, &upool_s, 0x40000);
    NVNtexture raw_blk, bc_aliased;
    EXPECT("init_storage: raw-block alias partner init", 1, h_nvnTextureInitialize(&raw_blk, &tb));
    h_nvnTextureBuilderSetWidth(&tb, 8);
    h_nvnTextureBuilderSetHeight(&tb, 8);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_BPTC_UNORM_SRGB);
    EXPECT("init_storage: BC alias target init", 1, h_nvnTextureInitialize(&bc_aliased, &tb));
    EXPECT("init_storage: swizzle BC alias storage succeeds", 0, nvn_swizzle(&TX(&bc_aliased)->d, 0, 0, lin_bc7, 32, (uint8_t *)umem + 0x40000));
    EXPECT("init_storage: BC alias reads init storage before compute write", 1, tex_read_init_storage(TX(&bc_aliased), 0));

    mtl_sub_begin();
    id<MTLTexture> rmt = tex_mtl(TX(&raw_blk));
    EXPECT("init_storage: raw-block Metal texture resolves", 1, rmt != nil);
    EXPECT("init_storage: raw-block resolve submission completes", 1, mtl_wait(mtl_sub_commit(), 5000000000ull));
    EXPECT("init_storage: raw-block resolve GPU success", 0, mtl_last_commit_error());
    alias_key rk = alias_key_for(TX(&raw_blk));
    pthread_mutex_lock(&g_smu);
    nvn_hm_put(&g_bc_raw_written, &rk, (void *)(uintptr_t)g_sub_serial);
    pthread_mutex_unlock(&g_smu);
    EXPECT("init_storage: BC alias skips init storage after raw-block write", 0, tex_read_init_storage(TX(&bc_aliased), 0));

    h_nvnTextureFinalize(&bc_aliased); h_nvnTextureFinalize(&raw_blk);
    h_nvnTextureFinalize(&ugpu);
    h_nvnTextureFinalize(&fbc7_alias); h_nvnTextureFinalize(&fbc7);
    h_nvnTextureFinalize(&ubc7_alias); h_nvnTextureFinalize(&ubc7);
    h_nvnTextureFinalize(&ur8_alias); h_nvnTextureFinalize(&ur8);
    h_nvnMemoryPoolFinalize(&kpool_s); h_nvnMemoryPoolFinalize(&cpool_s); h_nvnMemoryPoolFinalize(&upool_s);
    free(kmem); free(cmem); free(umem);
}

int main(void) { @autoreleasepool {
    mtl_init();
    void *mem = NULL; if (posix_memalign(&mem, getpagesize(), 524288)) abort(); memset(mem, 0, 524288);
    // Registered with the dirty tracker as nvnMemoryPoolInitialize does: a packaged texture in an untracked pool is re-uploaded from its storage at every use, which would discard what the GPU wrote into it
    pool_t pool = {.mem=mem, .size=524288}; mtl_pool_add(mem, 524288); nvn_dirty_add_range(mem, 524288);
    NVNtextureBuilder tb; NVNtexture tex; h_nvnTextureBuilderSetDefaults(&tb); h_nvnTextureBuilderSetWidth(&tb, 8);
    h_nvnTextureBuilderSetHeight(&tb, 4); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&pool, 131072); EXPECT("texture init", 1, h_nvnTextureInitialize(&tex, &tb));
    NVNcommandBuffer cmd; EXPECT("command init", 1, h_nvnCommandBufferInitialize(&cmd, NULL));
    h_nvnCommandBufferAddCommandMemory(&cmd, (const NVNmemoryPool *)&pool, 0, 65536);
    h_nvnCommandBufferBeginRecording(&cmd);
    const NVNtexture *targets[] = {&tex}; const NVNtextureView *views[] = {NULL};
    h_nvnCommandBufferSetRenderTargets(&cmd, 1, targets, views, NULL, NULL);
    float color[] = {0.2f, 0.4f, 0.6f, 1.f}; h_nvnCommandBufferClearColor(&cmd, 0, color, 15);
    NVNcopyRegion region = {0, 0, 0, 8, 4, 1}; uint8_t *out = (uint8_t *)mem + 196608; memset(out, 0xEE, 256);
    h_nvnCommandBufferSetCopyRowStride(&cmd, 64);
    h_nvnCommandBufferCopyTextureToBuffer(&cmd, &tex, NULL, &region, (NVNbufferAddress)out, 0);
    // A copy from the cleared (GPU-written) texture into a packaged texture, whose storage is where the host takes its content from: the copy's bytes are read back into the storage
    // when the submission completes (mirror_readback), so ReadTexels, which reads a packaged texture's storage, sees the clear colour
    NVNpackagedTextureLayout lay = {{1, 0, 0, 0, 7, 0, 1, 0}}; NVNtexture pk; h_nvnTextureBuilderSetPackagedTextureLayout(&tb, &lay);
    h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&pool, 163840); EXPECT("packaged texture init", 1, h_nvnTextureInitialize(&pk, &tb));
    h_nvnCommandBufferCopyTextureToTexture(&cmd, &tex, NULL, &region, &pk, NULL, &region, 0);
    // A copy from that packaged texture while its readback is pending: its storage does not hold the content yet, so this copy is read back as well, landing after the first
    NVNtexture pk2; h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&pool, 262144); EXPECT("packaged texture 2 init", 1, h_nvnTextureInitialize(&pk2, &tb));
    h_nvnCommandBufferCopyTextureToTexture(&cmd, &pk, NULL, &region, &pk2, NULL, &region, 0);
    // A buffer a copy queued in this submission writes (out → src2 on the GPU) holds stale bytes on the CPU: the copy from it into a packaged texture is read back
    uint8_t *src2 = (uint8_t *)mem + 200704; memset(src2, 0xEE, 256);
    h_nvnCommandBufferCopyBufferToBuffer(&cmd, (NVNbufferAddress)out, (NVNbufferAddress)src2, 256, 0);
    NVNtexture pk4; h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&pool, 294912); EXPECT("packaged texture 4 init", 1, h_nvnTextureInitialize(&pk4, &tb));
    h_nvnCommandBufferCopyBufferToTexture(&cmd, (NVNbufferAddress)src2, &pk4, NULL, &region, 0);
    // A format-converting copy (RGBA8 → RGBA8 sRGB, the same bytes per texel) from a packaged texture the CPU wrote is drawn on the GPU: the storage takes the converted bytes by readback,
    // not the source's raw bytes. Every texel of the source is the same, whatever its block-linear order
    static const uint8_t expected[] = {51, 102, 153, 255};
    NVNtexture pk7; h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&pool, 425984); EXPECT("packaged texture 7 init", 1, h_nvnTextureInitialize(&pk7, &tb));
    for (int i = 0; i < 1024; i++) memcpy((uint8_t *)mem + 425984 + i * 4, expected, 4);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8_SRGB);
    NVNtexture pk3; h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&pool, 327680); EXPECT("packaged sRGB texture init", 1, h_nvnTextureInitialize(&pk3, &tb));
    h_nvnCommandBufferCopyTextureToTexture(&cmd, &pk7, NULL, &region, &pk3, NULL, &region, 0);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    // A packaged texture the GPU cleared (the clear gives its host texture render-target use) has stale storage: a copy from it is read back, not mirrored from the storage
    NVNtexture pk5, pk6; h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&pool, 360448); EXPECT("packaged texture 5 init", 1, h_nvnTextureInitialize(&pk5, &tb));
    h_nvnTextureBuilderSetStorage(&tb, (const NVNmemoryPool *)&pool, 393216); EXPECT("packaged texture 6 init", 1, h_nvnTextureInitialize(&pk6, &tb));
    float color2[] = {0.8f, 0.6f, 0.4f, 1.f}; h_nvnCommandBufferClearTexture(&cmd, &pk5, NULL, &region, color2, 15);
    h_nvnCommandBufferCopyTextureToTexture(&cmd, &pk5, NULL, &region, &pk6, NULL, &region, 0);
    NVNsync sync; h_nvnSyncInitialize(&sync, NULL);
    h_nvnCommandBufferFenceSync(&cmd, &sync, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
    NVNcommandHandle h = h_nvnCommandBufferEndRecording(&cmd);
    state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin(); mtl_exec((const uint8_t *)h); mtl_sub_commit();
    int wait = h_nvnSyncWait(&sync, 5000000000ull); EXPECT("recorded fence wait", 1, wait == 0 || wait == 1);
    EXPECT("GPU success", 0, mtl_last_commit_error());
    int bad = 0;
    for (int y=0; y<4; y++) { for (int x=0; x<8; x++) bad += memcmp(out+y*64+x*4, expected, 4) != 0;
        for (int x=32; x<64; x++) bad += out[y*64+x] != 0xEE; }
    EXPECT("pending clear -> GPU copy, literal pixels and untouched row padding", 0, bad);
    ReadbackDevice *device = [ReadbackDevice new]; device.device = g_dev; g_dev = (id)device;
    uint8_t cpu[128]; memset(cpu, 0xEE, sizeof cpu); h_nvnTextureReadTexels(&tex, NULL, &region, cpu); bad = 0;
    g_dev = device.device;
    for (int i=0; i<32; i++) bad += memcmp(cpu+i*4, expected, 4) != 0;
    EXPECT("GPU clear -> CPU ReadTexels, 32 literal pixels", 0, bad);
    EXPECT("ReadTexels used the GPU readback path", 1, device.allocations);
    EXPECT("ReadTexels releases its readback buffer before the caller's pool drains", 1, device.lastBuffer == nil);
    memset(cpu, 0xEE, sizeof cpu); h_nvnTextureReadTexels(&pk, NULL, &region, cpu); bad = 0;
    for (int i=0; i<32; i++) bad += memcmp(cpu+i*4, expected, 4) != 0;
    EXPECT("GPU copy into a packaged texture -> its storage (ReadTexels), 32 literal pixels", 0, bad);
    memset(cpu, 0xEE, sizeof cpu); h_nvnTextureReadTexels(&pk2, NULL, &region, cpu); bad = 0;
    for (int i=0; i<32; i++) bad += memcmp(cpu+i*4, expected, 4) != 0;
    EXPECT("copy from a packaged texture with a readback pending -> read back too, 32 literal pixels", 0, bad);
    memset(cpu, 0xEE, sizeof cpu); h_nvnTextureReadTexels(&pk4, NULL, &region, cpu); bad = 0;
    for (int i=0; i<32; i++) bad += memcmp(cpu+i*4, expected, 4) != 0;
    EXPECT("copy from a buffer a queued copy writes -> read back, 32 literal pixels", 0, bad);
    static const uint8_t expected_srgb[] = {124, 170, 203, 255};   // the clear colour sRGB-encoded (within 1: the GPU's encoding curve), not the source's 51, 102, 153
    memset(cpu, 0xEE, sizeof cpu); h_nvnTextureReadTexels(&pk3, NULL, &region, cpu); bad = 0;
    for (int i=0; i<32; i++) for (int k=0; k<4; k++) bad += abs((int)cpu[i*4+k] - expected_srgb[k]) > 1;
    EXPECT("format-converting copy from a CPU-written packaged texture -> converted bytes in its storage, 32 pixels within 1", 0, bad);
    static const uint8_t expected2[] = {204, 153, 102, 255}; memset(cpu, 0xEE, sizeof cpu); h_nvnTextureReadTexels(&pk6, NULL, &region, cpu); bad = 0;
    for (int i=0; i<32; i++) bad += memcmp(cpu+i*4, expected2, 4) != 0;
    EXPECT("copy from a packaged texture the GPU cleared -> read back, 32 literal pixels", 0, bad);
    h_nvnTextureFinalize(&pk6); h_nvnTextureFinalize(&pk5); h_nvnTextureFinalize(&pk3); h_nvnTextureFinalize(&pk7); h_nvnTextureFinalize(&pk4); h_nvnTextureFinalize(&pk2);
    h_nvnTextureFinalize(&pk); h_nvnTextureFinalize(&tex); nvn_dirty_remove_range(mem); mtl_pool_del(mem); free(mem);
    sparse_reads(&region, expected);
    init_storage_reads();
    printf("READBACK cases=%d failed=%d\n", cases, failed); return failed != 0;
} }
