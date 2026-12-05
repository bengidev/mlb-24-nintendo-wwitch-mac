// Reflection conversion unit tests: real B reflection json (translation of the original Switch shaders, build/cache/metal_shader_cache/<key>_b.json) → C arrays, expectations hand-copied from the json text.
// Dummy texture type MTLTextureType: 1D=0 1DArray=1 2D=2 2DArray=3 Cube=5 CubeArray=6 3D=7
#import "../nvn/nvn_refl.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>
#include "dmsh_chain.h"   // dm/gfx/nvn (-I from the Makefile)

enum { C = NVN_RB_CBUF, S = NVN_RB_SAMP, T = NVN_RB_TEX, I = NVN_RB_IMG, TB = NVN_RB_TBUF };
enum { F = NVN_DPF_FLOAT, U = NVN_DPF_UINT, D = NVN_DPF_DEPTH };
static int fail, n, skipped;
static void check(const char *what, long want, long got) {
    n++; int ok = want == got; fail += !ok;
    if (!ok) printf("  %-40s expected %ld → got %ld ✗\n", what, want, got);
}
static NSDictionary *load(const char *key) {
    NSString *p = [NSString stringWithFormat:@"%s%s/build/cache/metal_shader_cache/b-%s/%s.json", getenv("DM_ROOT") ?: getenv("HOME"), getenv("DM_ROOT") ? "" : "/dm-work", DMSH_CHAIN, key];   // the library of the current translation chain version
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d) { printf("SKIP: no reflection sample %s (the samples are translated shaders of Super Mario Bros. Wonder in the NSP script's build cache; DM_ROOT or ~/dm-work/build/cache/metal_shader_cache), the checks on it do not run\n", p.UTF8String); skipped++; return nil; }
    return [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
}

int main(void) { @autoreleasepool {
    nvn_refl r; char err[160] = "";
    {   // native image atomics (dmsh_atomic.py): one read_write image, marked atomic by the build; an image the shader only stores to is not
        NSDictionary *j = @{@"route": @"B", @"bindings": @[
            @{@"kind": @"img", @"reg": @2, @"arg_id": @0, @"msl_name": @"cp_i_cb2_4C_r32ui", @"msl_type": @"texture_buffer<uint, access::read_write>", @"atomic": @YES},
            @{@"kind": @"img", @"reg": @3, @"arg_id": @1, @"msl_name": @"cp_i_cb2_4E_r32ui", @"msl_type": @"texture3d<uint, access::write>"}]};
        check("atomic image: conversion succeeds", 0, nvn_refl_from_json(j, &r, err, sizeof err));
        check("atomic image: IMG kind", NVN_RB_IMG, r.b[0].kind);
        check("atomic image: texture type", MTLTextureTypeTextureBuffer, r.b[0].dtt);
        check("atomic image: unsigned format", NVN_DPF_UINT, r.b[0].dpf);
        check("atomic image: written", 1, r.b[0].rw);
        check("atomic image: atomic flag", 1, r.b[0].atom);
        check("stored image: 3D texture type", MTLTextureType3D, r.b[1].dtt);
        check("stored image: no atomic flag", 0, r.b[1].atom);
    }
    {   int f0 = fail;   // Route A is retired: PC-chain reflection (no route = B) must be rejected
        NSDictionary *pc = @{@"arg_buffer_index": @0, @"bindings": @[@{@"type": @"cbuffer", @"reg": @10, @"arg_id": @0, @"access": @"constant", @"msl_type": @"constant cb1_struct*"}], @"vertex_inputs": @[]};
        check("PC chain reflection (no route = B) fails", 1, nvn_refl_from_json(pc, &r, err, sizeof err) != 0);
        printf("%-60s %s\n", "negative control: PC chain reflection rejected (route A retired)", fail == f0 ? "✓" : "✗");
    }

    // Route B (translation of the original Switch shaders, produced by tools/dmsh_build.py): real reflection ps_models_p#0 / vs_models_v#0, expectations hand-copied from the json text
    {   NSDictionary *j = load("5c1ca4e7c3e4657c_b");
        if (j) { int f1 = fail;
            check("B fragment: conversion succeeds", 0, nvn_refl_from_json(j, &r, err, sizeof err));
            check("B fragment: B flag", 1, r.route_b); check("B fragment: argument buffer slot", 0, r.abi); check("B fragment: binding count", 44, r.nb); check("B fragment: vertex input count", 0, r.nv);
            check("B fragment: has c1", 1, r.has_c1); check("B fragment: c1 length 256 (control section field)", 256, r.c1_len);
            uint32_t c1w; memcpy(&c1w, r.c1, 4); check("B fragment: first c1 word = −√1.5 (0xbf9cc471)", 0xbf9cc471u, c1w);
            struct { int i, kind, reg, aid, rw, dtt, dpf; } w[] = {
                {0, NVN_RB_SUPPORT, 0, 0, 0, -1, -1}, {1, C, 10, 1, 0, -1, -1}, {4, NVN_RB_C1, 0, 4, 0, -1, -1}, {7, NVN_RB_DRV0, 0, 7, 0, -1, -1},
                {8, NVN_RB_DRV2, 0, 8, 0, -1, -1}, {11, NVN_RB_SBUFP, 4, 11, 0, -1, -1}, {13, TB, 8, 13, 0, -1, -1}, {14, T, 41, 14, 0, 2, F},
                {15, S, 3, 15, 0, -1, -1}, {28, T, 39, 28, 0, 3, D}, {34, T, 33, 34, 0, 5, D}, {36, T, 46, 36, 0, 7, F}};
            for (unsigned k = 0; k < sizeof w / sizeof *w; k++) {
                const nvn_rbind *g = &r.b[w[k].i]; char m[64];
                snprintf(m, sizeof m, "B binding[%d] kind", w[k].i); check(m, w[k].kind, g->kind);
                snprintf(m, sizeof m, "B binding[%d] slot", w[k].i); check(m, w[k].reg, g->reg);
                snprintf(m, sizeof m, "B binding[%d] argument index", w[k].i); check(m, w[k].aid, g->aid);
                snprintf(m, sizeof m, "B binding[%d] read-write", w[k].i); check(m, w[k].rw, g->rw);
                if (w[k].dtt >= 0) { snprintf(m, sizeof m, "B binding[%d] dummy texture type", w[k].i); check(m, w[k].dtt, g->dtt);
                                     snprintf(m, sizeof m, "B binding[%d] dummy texture pixel class", w[k].i); check(m, w[k].dpf, g->dpf); }
            }
            printf("%-60s %s\n", "B fragment ps_models_p#0: 44 bindings (incl. support / c1 / driver section / storage buffer pointers)", fail == f1 ? "✓" : "✗");
        } }
    {   int f1 = fail;   // an image pool (Ryujinx's bindless fallback for a storage image, NBA 2K26 cp_i2d_cb0_40000000_ / cp_i2da_cb0_40000000_): n single-slot bindings, one argument entry each
        NSDictionary *j = @{@"route": @"B", @"bindings": @[
            @{@"kind": @"ubo_ptr", @"reg": @0, @"arg_id": @0, @"msl_name": @"cp_s0", @"msl_type": @"constant _15*"},
            @{@"kind": @"tex", @"reg": [NSNull null], @"arg_id": @1, @"msl_name": @"cp_t2dms_cb0_40000000", @"msl_type": @"array<texture2d_ms<float>, 32>"},
            @{@"kind": @"?", @"reg": [NSNull null], @"arg_id": @33, @"msl_name": @"cp_s_cb0_40000000", @"msl_type": @"array<sampler, 32>"},
            @{@"kind": @"img", @"reg": [NSNull null], @"arg_id": @65, @"msl_name": @"cp_i2d_cb0_40000000_", @"msl_type": @"array<texture2d<float, access::write>, 32>"}]};
        check("B image pool: conversion succeeds", 0, nvn_refl_from_json(j, &r, err, sizeof err));
        check("B image pool: one binding per element", 35, r.nb);
        check("B image pool: texture pool unchanged (TEXD)", NVN_RB_TEXD, r.b[1].kind);
        check("B image pool: sampler pool unchanged (SAMPD)", NVN_RB_SAMPD, r.b[2].kind);
        check("B image pool: element 0 kind", NVN_RB_IMG, r.b[3].kind);
        check("B image pool: element 0 image slot", 0, r.b[3].reg);
        check("B image pool: element 0 argument entry", 65, r.b[3].aid);
        check("B image pool: element 0 written", 1, r.b[3].rw);
        check("B image pool: element 0 dummy texture type 2D", 2, r.b[3].dtt);
        check("B image pool: element 0 dummy pixel class float", NVN_DPF_FLOAT, r.b[3].dpf);
        check("B image pool: element 31 image slot", 31, r.b[34].reg);
        check("B image pool: element 31 argument entry = the array's last entry", 96, r.b[34].aid);
        check("B image pool: dynamic (the shader also has texture and sampler pools)", 1, r.dyn);
        printf("%-60s %s\n", "B image pool: 32 elements → 32 single-slot image bindings at entries 65-96", fail == f1 ? "✓" : "✗");
    }
    {   int f1 = fail;   // an image pool alone: no TEXD / SAMPD, so no tex_dyn_slots profile requirement (the profile gate must not fire on it)
        NSDictionary *j = @{@"route": @"B", @"bindings": @[
            @{@"kind": @"img", @"reg": [NSNull null], @"arg_id": @0, @"msl_name": @"cp_i2da_cb0_40000000_", @"msl_type": @"array<texture2d_array<uint, access::read_write>, 32>", @"atomic": @YES},
            @{@"kind": @"img", @"reg": [NSNull null], @"arg_id": @32, @"msl_name": @"cp_i2d_cb0_40000000_", @"msl_type": @"array<texture2d<float, access::read>, 32>"}]};
        check("B image pool only: conversion succeeds", 0, nvn_refl_from_json(j, &r, err, sizeof err));
        check("B image pool only: 64 bindings", 64, r.nb);
        check("B image pool only: not dynamic (no profile key needed)", 0, r.dyn);
        check("B image pool only: element 0 texture type 2D array", MTLTextureType2DArray, r.b[0].dtt);
        check("B image pool only: element 0 unsigned pixel class", NVN_DPF_UINT, r.b[0].dpf);
        check("B image pool only: element 0 atomic flag", 1, r.b[0].atom);
        check("B image pool only: read_write element written", 1, r.b[0].rw);
        check("B image pool only: read-only element not written", 0, r.b[32].rw);
        check("B image pool only: second pool element 0 at entry 32", 32, r.b[32].aid);
        printf("%-60s %s\n", "B image pool only: no tex_dyn_slots requirement, atomics and read-only elements kept", fail == f1 ? "✓" : "✗");
    }
    {
        NSDictionary *b3 = @{@"route": @"B", @"bindings": @[@{@"kind": @"img", @"reg": [NSNull null], @"arg_id": @0, @"msl_name": @"cp_x_cb0_40000000", @"msl_type": @"array<float4, 32>"}]};
        check("B pool of a non-handle type fails", 1, nvn_refl_from_json(b3, &r, err, sizeof err) != 0);
    }
    {   NSDictionary *j = load("54f730a6c0efc118_b");
        if (j) { int f1 = fail;
            check("B vertex: conversion succeeds", 0, nvn_refl_from_json(j, &r, err, sizeof err));
            check("B vertex: binding count", 2, r.nb); check("B vertex: input count", 4, r.nv); check("B vertex: c1 length 0 (control section +0x704 − +0x700) → no c1", 0, r.has_c1);
            for (int i = 0; i < 4 && i < r.nv; i++) { char m[48]; snprintf(m, sizeof m, "B vertex input[%d] attribute = location", i); check(m, i, r.v[i].nvn); check(m, i, r.v[i].loc); check("B vertex component float", NVN_CT_FLOAT, r.v[i].ct); }
            check("B vertex: binding[0] uniform slot 0", 0, r.b[0].reg); check("B vertex: binding[1] uniform slot 3", 3, r.b[1].reg);
            printf("%-60s %s\n", "B vertex vs_models_v#0: 4 attributes (attribute = MSL attribute)", fail == f1 ? "✓" : "✗");
        } }
    {   int f1 = fail;   // an array of handles in a uniform buffer (Paper Mario: The Thousand-Year Door b352f7af1c86e9fa_b, its last four bindings): array<…, 32> takes 32 argument entries each
        NSDictionary *j = @{@"route": @"B", @"bindings": @[
            @{@"kind": @"tex_ubo", @"reg": @11, @"off": @16, @"arg_id": @14, @"msl_name": @"fp_t_cb14_4", @"msl_type": @"texture2d<float>"},
            @{@"kind": @"samp_ubo", @"reg": @11, @"off": @16, @"arg_id": @15, @"msl_name": @"fp_t_cb14_4Smplr", @"msl_type": @"sampler"},
            @{@"kind": @"tex_ubo", @"reg": @11, @"off": @0, @"arg_id": @16, @"msl_name": @"fp_t2d_cb14_0", @"msl_type": @"array<texture2d<float>, 32>"},
            @{@"kind": @"samp_ubo", @"reg": @11, @"off": @0, @"arg_id": @48, @"msl_name": @"fp_t2d_cb14_0Smplr", @"msl_type": @"array<sampler, 32>"}]};
        check("B handle array: conversion succeeds", 0, nvn_refl_from_json(j, &r, err, sizeof err));
        check("B handle array: single texture n", 0, r.b[0].n); check("B handle array: single texture offset", 16, r.b[0].off); check("B handle array: single sampler n", 0, r.b[1].n);
        check("B handle array: texture kind", NVN_RB_TEXU, r.b[2].kind); check("B handle array: texture n", 32, r.b[2].n); check("B handle array: texture dummy type 2D", 2, r.b[2].dtt); check("B handle array: texture slot", 11, r.b[2].reg);
        check("B handle array: sampler kind", NVN_RB_SAMPU, r.b[3].kind); check("B handle array: sampler n", 32, r.b[3].n); check("B handle array: bindless", 1, r.bindless);
        printf("%-60s %s\n", "B array of 32 handles in uniform slot 11 (texture + sampler)", fail == f1 ? "✓" : "✗");
    }
    {   int f1 = fail;
        NSDictionary *b1 = @{@"route": @"B", @"bindings": @[@{@"kind": @"foo", @"arg_id": @0, @"msl_name": @"x", @"msl_type": @"constant _16*"}]};
        NSDictionary *b2 = @{@"route": @"B", @"bindings": @[@{@"kind": @"tex", @"reg": [NSNull null], @"arg_id": @0, @"msl_name": @"fp_t_x", @"msl_type": @"texture2d<float>"}]};
        check("B unknown kind fails", 1, nvn_refl_from_json(b1, &r, err, sizeof err) != 0);
        check("B texture without a resolved slot fails", 1, nvn_refl_from_json(b2, &r, err, sizeof err) != 0);
        printf("%-60s %s\n", "B negative control: unknown kind / missing slot", fail == f1 ? "✓" : "✗");
    }
    {   int f1 = fail;   // 173-element separate-texture array in c2 + paired separate-sampler slot array
        NSDictionary *j = @{@"route": @"B", @"bindings": @[
            @{@"kind": @"tex_c2a", @"off": @0, @"arg_id": @0, @"msl_name": @"fp_t2d_cb196610_10570000", @"msl_type": @"array<texture2d<float>, 173>"},
            @{@"kind": @"samp", @"reg": @1, @"arg_id": @173, @"msl_name": @"fp_t2d_cb196610_10570000Smplr", @"msl_type": @"array<sampler, 173>"}]};
        check("B 173-element c2 separate texture array: succeeds", 0, nvn_refl_from_json(j, &r, err, sizeof err));
        check("B 173-element c2 separate texture array: tex_c2a kind", NVN_RB_TEXA, r.b[0].kind);
        check("B 173-element c2 separate texture array: tex n=173", 173, r.b[0].n);
        check("B 173-element c2 separate texture array: tex off=0", 0, r.b[0].off);
        check("B 173-element c2 separate texture array: samp kind", NVN_RB_SAMP, r.b[1].kind);
        check("B 173-element c2 separate texture array: samp reg=1", 1, r.b[1].reg);
        check("B 173-element c2 separate texture array: samp n=173", 173, r.b[1].n);
        printf("%-60s %s\n", "B 173-element c2 separate texture + sampler array", fail == f1 ? "✓" : "✗");
    }
    printf("== %d checks, %d failed, %d sample files missing (those checks skipped) ==\n", n, fail, skipped);
    return fail != 0;
} }
