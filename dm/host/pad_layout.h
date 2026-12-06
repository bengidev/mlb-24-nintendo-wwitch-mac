// Mac controller face-button layout (Xbox label mapping vs Nintendo positional mapping),
// analog trigger threshold filtering, and optional DM_PAD_MAP button remapping.
#pragma once
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include "dm_input.h"

enum { DM_PAD_BUTTONS = 16 };
#define DM_PAD_TRIGGER_THRESHOLD 0.25f

typedef struct {
    int8_t to[DM_PAD_BUTTONS];
} dm_pad_map;

static const char *const dm_pad_names[DM_PAD_BUTTONS] = {
    "A", "B", "X", "Y", "LS", "RS", "L", "R", "ZL", "ZR", "Plus", "Minus", "Left", "Up", "Right", "Down",
};

// Parses DM_PAD_LAYOUT: xbox/label -> *xbox = 1 (default), nintendo/switch/positional -> *xbox = 0.
// Returns 1 if recognized or empty/NULL, 0 if unrecognized (still falls back to *xbox = 1).
static inline int dm_pad_layout_parse(const char *env, int *xbox) {
    if (!env || !*env || !strcasecmp(env, "xbox") || !strcasecmp(env, "label")) {
        *xbox = 1;
        return 1;
    }
    if (!strcasecmp(env, "nintendo") || !strcasecmp(env, "switch") || !strcasecmp(env, "positional")) {
        *xbox = 0;
        return 1;
    }
    *xbox = 1;
    return 0;
}

static inline uint64_t dm_pad_face_bits(int xbox, int btn_a, int btn_b, int btn_x, int btn_y) {
    if (xbox) {
        return (btn_a ? (uint64_t)DM_BTN_A : 0) | (btn_b ? (uint64_t)DM_BTN_B : 0)
             | (btn_x ? (uint64_t)DM_BTN_X : 0) | (btn_y ? (uint64_t)DM_BTN_Y : 0);
    }
    return (btn_b ? (uint64_t)DM_BTN_A : 0) | (btn_a ? (uint64_t)DM_BTN_B : 0)
         | (btn_y ? (uint64_t)DM_BTN_X : 0) | (btn_x ? (uint64_t)DM_BTN_Y : 0);
}

static inline int dm_pad_trigger_pressed(float value) {
    return value > DM_PAD_TRIGGER_THRESHOLD;
}

static inline void dm_pad_map_default(dm_pad_map *m) {
    for (int b = 0; b < DM_PAD_BUTTONS; b++) m->to[b] = (int8_t)b;
}

static inline int dm_pad_map_name(const char *s, size_t n) {
    if (!s || !n) return -1;
    for (int b = 0; b < DM_PAD_BUTTONS; b++) {
        if (strlen(dm_pad_names[b]) == n && !strncasecmp(s, dm_pad_names[b], n)) return b;
    }
    return -1;
}

// Parses comma-separated "<src>=<dst|none>" entries, applying valid ones and counting malformed ones.
static inline int dm_pad_map_parse(dm_pad_map *m, const char *spec, int log_err) {
    int bad = 0;
    for (const char *p = spec; p && *p; ) {
        const char *end = strchr(p, ',');
        size_t n = end ? (size_t)(end - p) : strlen(p);
        const char *eq = (const char *)memchr(p, '=', n);
        int src = eq ? dm_pad_map_name(p, (size_t)(eq - p)) : -1;
        int ok = 0;
        if (src >= 0) {
            const char *rhs = eq + 1;
            size_t rn = n - (size_t)(rhs - p);
            if (rn == 4 && !strncasecmp(rhs, "none", 4)) {
                m->to[src] = -1;
                ok = 1;
            } else {
                int dst = dm_pad_map_name(rhs, rn);
                if (dst >= 0) {
                    m->to[src] = (int8_t)dst;
                    ok = 1;
                }
            }
        }
        if (!ok) {
            if (log_err) fprintf(stderr, "[dm] [RED] pad map: '%.*s' is not <name>=<name|none>, left out\n", (int)n, p);
            bad++;
        }
        p = end ? end + 1 : NULL;
    }
    return bad;
}

static inline uint64_t dm_pad_map_apply(const dm_pad_map *m, uint64_t btn) {
    uint64_t out = btn & ~0xffffull;
    for (int b = 0; b < DM_PAD_BUTTONS; b++) {
        if (((btn >> b) & 1ull) && m->to[b] >= 0) out |= 1ull << m->to[b];
    }
    return out;
}
