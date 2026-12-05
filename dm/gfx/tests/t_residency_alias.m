// Aliased texture residency refcounting across g_alias, g_by_serial, and g_ghost:
// evicting one alias or ghost serial must not remove a live MTLTexture from the residency set while another serial still resolves to it.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_n, g_fail;
static void check(const char *what, int ok) { g_n++; if (!ok) { g_fail++; fprintf(stderr, "FAIL: %s\n", what); } else printf("%-72s OK\n", what); }

static tex_t make_tex(pool_t *pool, uint64_t serial, uint32_t w, uint32_t h) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .pool = pool, .off = 0};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&t.d, &t.L);
    return t;
}

static int is_resident(id<MTLAllocation> obj) {
    pthread_mutex_lock(&g_res_mu);
    int ok = [g_res_objects containsObject:obj];
    pthread_mutex_unlock(&g_res_mu);
    return ok;
}

int main(void) { @autoreleasepool {
    mtl_init();
    pool_t p1 = {.magic = MAGIC('P', 'O', 'O', 'L')}, p2 = {.magic = MAGIC('P', 'O', 'O', 'L')};

    // Filler texture kept live in g_by_serial so we can churn g_ghost cleanly.
    mtl_sub_begin();
    tex_t ft = make_tex(&p2, 77000, 16, 16); mtl_tex_init(&ft);
    id<MTLTexture> filler = tex_mtl(&ft);
    check("filler texture created and resident", filler && is_resident(filler));
    mtl_sub_commit(); mtl_drain();

    // Scenario 1: alias_take_over evicts mt from g_alias while two ghost serials still reference it.
    __weak id weak_mt = nil;
    @autoreleasepool {
        mtl_sub_begin();
        tex_t live = make_tex(&p1, 88000, 128, 64); mtl_tex_init(&live);
        id<MTLTexture> mt = tex_mtl(&live);
        weak_mt = mt;
        check("initial aliased texture resident", mt && is_resident(mt) && alias_has(mt));
        mtl_tex_release(&live);

        tex_t g1 = make_tex(&p1, 88001, 128, 64), g2 = make_tex(&p1, 88002, 128, 64);
        id<MTLTexture> r1 = tex_mtl(&g1), r2 = tex_mtl(&g2);
        check("two finalized ghost serials reuse the aliased MTLTexture", r1 == mt && r2 == mt);

        // Advance past ALIAS_IDLE so another overlapping texture takes over storage.
        g_fence += ALIAS_IDLE + 4;
        tex_t over = make_tex(&p1, 88010, 256, 32); mtl_tex_init(&over);
        id<MTLTexture> mo = tex_mtl(&over);
        check("overlapping texture evicts mt from g_alias", mo && mo != mt && !alias_has(mt));
        mtl_sub_commit(); mtl_drain();

        check("after alias_take_over + drain, mt stays resident for g1 and g2", is_resident(mt));

        // Evict g1 from g_ghost while keeping g2 in g_ghost.
        mtl_sub_begin();
        for (unsigned i = 0; i < NGHOST - 1; i++) tex_put(90000 + i, filler);
        check("g1 evicted from g_ghost while g2 still resolves to mt", tex_get(g1.serial) == nil && tex_get(g2.serial) == mt);
        mtl_sub_commit(); mtl_drain();
        check("evicting g1 does NOT drop mt residency while g2 holds it", is_resident(mt));

        // Evict g2 as well: now zero slots hold mt, so drain must retire it from residency.
        mtl_sub_begin();
        tex_put(90000 + NGHOST - 1, filler);
        check("g2 evicted from g_ghost", tex_get(g2.serial) == nil);
        mtl_tex_release(&over);
        mt = r1 = r2 = nil;
        mtl_sub_commit(); mtl_drain();
    }
    check("after last ghost serial evicted + drain, mt is retired from residency", weak_mt == nil || !is_resident(weak_mt));

    // Scenario 2: mtl_alias_drop_pool drops g_alias while a ghost serial still holds the texture.
    mtl_sub_begin();
    tex_t dlive = make_tex(&p1, 89000, 64, 64); mtl_tex_init(&dlive);
    id<MTLTexture> mt2 = tex_mtl(&dlive);
    mtl_tex_release(&dlive);
    tex_t dg = make_tex(&p1, 89001, 64, 64);
    check("pool drop scenario ghost serial resolves to mt2", tex_mtl(&dg) == mt2);
    mtl_alias_drop_pool(&p1);
    check("after mtl_alias_drop_pool, alias_has(mt2) is false", !alias_has(mt2));
    mtl_sub_commit(); mtl_drain();
    check("after mtl_alias_drop_pool + drain, mt2 stays resident while dg is in g_ghost", is_resident(mt2) && tex_get(dg.serial) == mt2);

    mtl_sub_begin();
    for (unsigned i = 0; i < NGHOST; i++) tex_put(95000 + i, filler);
    mtl_sub_commit(); mtl_drain();
    check("after dg evicted from g_ghost + drain, mt2 is retired from residency", !is_resident(mt2));

    printf("%d checks, %d failed\n", g_n, g_fail);
    return g_fail ? 1 : 0;
} }
