// Mac controller layout (Xbox label vs Nintendo positional), trigger threshold, and DM_PAD_MAP tests (pad_layout.h). No host, no controller.
#include "pad_layout.h"
#include <stdio.h>

static int checks, fails;
#define CHECK(c, msg) do { checks++; if (!(c)) { fails++; fprintf(stderr, "FAIL: %s (line %d)\n", msg, __LINE__); } } while (0)

int main(void) {
    int xbox = 0;
    CHECK(dm_pad_layout_parse(NULL, &xbox) && xbox == 1, "NULL defaults to xbox");
    xbox = 0; CHECK(dm_pad_layout_parse("", &xbox) && xbox == 1, "empty defaults to xbox");
    xbox = 0; CHECK(dm_pad_layout_parse("xbox", &xbox) && xbox == 1, "xbox lowercase");
    xbox = 0; CHECK(dm_pad_layout_parse("XBOX", &xbox) && xbox == 1, "XBOX uppercase");
    xbox = 0; CHECK(dm_pad_layout_parse("label", &xbox) && xbox == 1, "label alias");

    xbox = 1; CHECK(dm_pad_layout_parse("nintendo", &xbox) && xbox == 0, "nintendo lowercase");
    xbox = 1; CHECK(dm_pad_layout_parse("Nintendo", &xbox) && xbox == 0, "Nintendo mixed case");
    xbox = 1; CHECK(dm_pad_layout_parse("switch", &xbox) && xbox == 0, "switch alias");
    xbox = 1; CHECK(dm_pad_layout_parse("positional", &xbox) && xbox == 0, "positional alias");

    xbox = 0; CHECK(!dm_pad_layout_parse("bogus", &xbox) && xbox == 1, "bogus rejects and falls back to xbox");

    // Xbox face-button mapping (1:1 by label)
    CHECK(dm_pad_face_bits(1, 1, 0, 0, 0) == DM_BTN_A, "xbox: A -> A");
    CHECK(dm_pad_face_bits(1, 0, 1, 0, 0) == DM_BTN_B, "xbox: B -> B");
    CHECK(dm_pad_face_bits(1, 0, 0, 1, 0) == DM_BTN_X, "xbox: X -> X");
    CHECK(dm_pad_face_bits(1, 0, 0, 0, 1) == DM_BTN_Y, "xbox: Y -> Y");
    CHECK(dm_pad_face_bits(1, 1, 0, 1, 0) == (DM_BTN_A | DM_BTN_X), "xbox: combined A+X");

    // Nintendo positional mapping (B->A, A->B, Y->X, X->Y)
    CHECK(dm_pad_face_bits(0, 1, 0, 0, 0) == DM_BTN_B, "nintendo: bottom A -> B");
    CHECK(dm_pad_face_bits(0, 0, 1, 0, 0) == DM_BTN_A, "nintendo: right B -> A");
    CHECK(dm_pad_face_bits(0, 0, 0, 1, 0) == DM_BTN_Y, "nintendo: left X -> Y");
    CHECK(dm_pad_face_bits(0, 0, 0, 0, 1) == DM_BTN_X, "nintendo: top Y -> X");
    CHECK(dm_pad_face_bits(0, 1, 0, 1, 0) == (DM_BTN_B | DM_BTN_Y), "nintendo: combined bottom+left");

    // Analog trigger threshold (Xbox LT/RT rest deadzone > 0.25f)
    CHECK(!dm_pad_trigger_pressed(0.0f), "trigger 0.0 not pressed");
    CHECK(!dm_pad_trigger_pressed(0.06f), "trigger 0.06 resting noise filtered");
    CHECK(!dm_pad_trigger_pressed(0.25f), "trigger at 0.25 boundary not pressed");
    CHECK(dm_pad_trigger_pressed(0.26f), "trigger 0.26 pressed");
    CHECK(dm_pad_trigger_pressed(0.5f), "trigger 0.5 pressed");
    CHECK(dm_pad_trigger_pressed(1.0f), "trigger 1.0 pressed");

    // Default identity map preserves all 16 buttons and upper bits (e.g. DM_BTN_SHAKE)
    dm_pad_map m;
    dm_pad_map_default(&m);
    uint64_t all_std = 0xffffull;
    CHECK(dm_pad_map_apply(&m, all_std | DM_BTN_SHAKE) == (all_std | DM_BTN_SHAKE), "identity preserves all buttons + DM_BTN_SHAKE");

    // Swap A<->B, X<->Y
    dm_pad_map_default(&m);
    CHECK(dm_pad_map_parse(&m, "A=B,B=A,X=Y,Y=X", 0) == 0, "parse face swap cleanly");
    CHECK(dm_pad_map_apply(&m, DM_BTN_A | DM_BTN_X) == (DM_BTN_B | DM_BTN_Y), "apply face swap");

    // Bumper / trigger swap L<->ZL, R<->ZR
    dm_pad_map_default(&m);
    CHECK(dm_pad_map_parse(&m, "L=ZL,ZL=L,R=ZR,ZR=R", 0) == 0, "parse bumper/trigger swap cleanly");
    CHECK(dm_pad_map_apply(&m, DM_BTN_L | DM_BTN_ZR) == (DM_BTN_ZL | DM_BTN_R), "apply bumper/trigger swap");

    // Unbind Minus=none while preserving other buttons
    dm_pad_map_default(&m);
    CHECK(dm_pad_map_parse(&m, "Minus=none", 0) == 0, "parse unbind cleanly");
    CHECK(dm_pad_map_apply(&m, DM_BTN_MINUS | DM_BTN_PLUS | DM_BTN_SHAKE) == (DM_BTN_PLUS | DM_BTN_SHAKE), "unbind drops only Minus");

    // Case-insensitive button names
    dm_pad_map_default(&m);
    CHECK(dm_pad_map_parse(&m, "a=y,plus=minus", 0) == 0, "case-insensitive names");
    CHECK(dm_pad_map_apply(&m, DM_BTN_A | DM_BTN_PLUS) == (DM_BTN_Y | DM_BTN_MINUS), "case-insensitive apply");

    // Malformed tokens counted while valid entries still apply
    dm_pad_map_default(&m);
    int bad = dm_pad_map_parse(&m, "bad,A=Nope,=B,X=Y,L=R", 0);
    CHECK(bad == 3, "malformed token count is 3");
    CHECK(dm_pad_map_apply(&m, DM_BTN_X | DM_BTN_L) == (DM_BTN_Y | DM_BTN_R), "valid entries after malformed tokens still apply");

    printf("t_pad_layout: %d checks, %d failed\n", checks, fails);
    return fails ? 1 : 0;
}
