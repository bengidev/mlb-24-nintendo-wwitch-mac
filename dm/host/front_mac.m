// Mac front end: with DM_WINDOW=1 open a window (CAMetalLayer, for the graphics backend to present frames) + keyboard and controllers → dm_input; the guest runs on a large-stack thread instead and the main thread belongs to AppKit.
// Without DM_WINDOW: the guest runs directly on the current thread, behaving the same as with no front end (windowless tests use this).
// The window is fullscreen-capable (the green button and ⌃⌘F); DM_FULLSCREEN=1 starts it that way. ⌘Q quits; the left mouse button is the touchscreen.
// Key map (Nintendo layout): WASD left stick, arrow keys D-pad, J=A K=B U=X I=Y, Q=L E=R, Z=ZL C=ZR, F=press left stick G=press right stick, Return=+ Tab=−, Space=shake the controller.
// Controllers: buttons by position as on the iPhone (right A, bottom B, top X, left Y), shoulders L R, triggers ZL ZR, Menu + Options −, both sticks and their presses.
// Each controller is a player of its own (local co-op): the first one connected is player 1, together with the keyboard, the next player 2, and so on up to 8 (pad_slots.h);
// DM_PAD_MERGE=1 merges every controller into player 1 instead, DM_KBD_PLAYER=own makes the keyboard player 1 on its own, with the controllers from player 2 on.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <GameController/GameController.h>
#include "dm.h"
#include "dm_input.h"
#include "front.h"
#include "hle.h"
#include "pad_slots.h"
#include "haptics_apple.h"
#include "motion_apple.h"
#include "motion_pro_mac.h"
#import <CommonCrypto/CommonDigest.h>
#include <signal.h>
#include <math.h>
#include <spawn.h>
#include <sys/wait.h>
#include <dirent.h>

static CAMetalLayer *g_layer;
static uint64_t g_btn;
static unsigned char g_keys[128];   // the keys held now by macOS virtual key code: every binding is recomputed from this set (a key can mean a button and an axis)
static int g_input_on = 1;   // main thread: the game window is key, so its keyboard, mouse and controllers reach the game (input_release / input_resume)

void *front_metal_layer(void) { return (__bridge void *)g_layer; }
static _Atomic int g_screen_fps;   // the window's screen's maximumFramesPerSecond, kept up to date when the window moves to another screen
int front_screen_max_fps(void) { return g_screen_fps; }
static _Atomic int g_fullscreen;   // the window is in fullscreen (set when it has entered and when it has left)
int front_fullscreen(void) { return g_fullscreen; }   // nvn_mtl.m link_latency: frame latency 2 in fullscreen
// The screen's refresh rate matched to the game's frame rate in fullscreen (front_screen_match, from PR #79; DM_SCREEN_MATCH=0 turns it off). 60 fps on a 144 Hz screen cannot be paced
// evenly: the display link counts a tick on the refresh nearest each 1/60 s slot (nvn_mtl.m link_range), so frames stay up 2 and 3 refreshes in turn (13.9 / 20.8 ms) and Apple's HUD shows
// the frame interval jumping between them. In fullscreen, a screen whose rate is not a multiple of the game's switches to the mode of the same size with the highest rate that is (144 → 120 Hz
// for 60 and 30 fps), for this app only: macOS switches it back when the host quits, crashes included, and leaving fullscreen or that screen switches it back at once. A window keeps the
// screen's rate, because the switch changes the whole screen for every app and most external screens go black for a second or more. A screen with no such mode keeps the virtual ticks
static NSWindow *g_win; static _Atomic int g_match_want;   // the game's window; the frame rate to match (0 = not known yet), written by the present thread only
static CGDirectDisplayID g_match_id; static CGDisplayModeRef g_match_orig;   // main thread: the screen this host switched and its own mode (NULL = none switched)
static double mode_hz(CGDisplayModeRef m) { double hz = CGDisplayModeGetRefreshRate(m); return hz > 0 ? hz : 0; }   // 0 = not known (older built-in screens report none)
static int hz_multiple(double hz, int fps) { double k = round(hz / fps); return k >= 1 && fabs(hz / fps - k) < 0.01; }   // 59.94 Hz counts as 60
static CGError screen_set_mode(CGDirectDisplayID id, CGDisplayModeRef m) {   // for this app only (kCGConfigureForAppOnly)
    CGDisplayConfigRef cfg; CGError r = CGBeginDisplayConfiguration(&cfg);
    if (r != kCGErrorSuccess) return r;
    r = CGConfigureDisplayWithDisplayMode(cfg, id, m, NULL);
    if (r != kCGErrorSuccess) { CGCancelDisplayConfiguration(cfg); return r; }
    return CGCompleteDisplayConfiguration(cfg, kCGConfigureForAppOnly);
}
static void screen_match_restore(int on_it) {   // main thread: the screen this host switched gets its own mode again; on_it: the window is on that screen
    double hz = mode_hz(g_match_orig); CGError r = screen_set_mode(g_match_id, g_match_orig);
    LOG("front end: screen %s %.0f Hz", r == kCGErrorSuccess ? "back at" : "could not be switched back to", hz);
    if (r == kCGErrorSuccess && on_it && hz > 0) g_screen_fps = (int)round(hz);
    CGDisplayModeRelease(g_match_orig); g_match_orig = NULL;
}
static void screen_match_apply(void) {   // main thread: on a new frame rate, on entering and leaving fullscreen and on a move to another screen
    static int off = -1; if (off < 0) { const char *e = getenv("DM_SCREEN_MATCH"); off = e && !strcmp(e, "0"); if (off) LOG("front end: the screen keeps its refresh rate in fullscreen too (DM_SCREEN_MATCH=0)"); }
    NSScreen *scr = g_win.screen; int want = g_match_want, full = (g_win.styleMask & NSWindowStyleMaskFullScreen) != 0;
    CGDirectDisplayID id = scr ? [scr.deviceDescription[@"NSScreenNumber"] unsignedIntValue] : kCGNullDirectDisplay;
    if (g_match_orig && (!full || id != g_match_id)) screen_match_restore(id == g_match_id);
    if (off || !full || want <= 0 || !scr) return;
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(id);
    if (!cur) return;
    double hz = mode_hz(cur);
    if (hz <= 0 || hz_multiple(hz, want)) {   // already a multiple, or not known
        if (g_match_orig && hz > 0) g_screen_fps = (int)round(hz);   // the screen this host switched: its rate from the mode, which maximumFramesPerSecond (the screen observer) may not show yet
        CGDisplayModeRelease(cur); return;
    }
    size_t w = CGDisplayModeGetWidth(cur), h = CGDisplayModeGetHeight(cur), pw = CGDisplayModeGetPixelWidth(cur), ph = CGDisplayModeGetPixelHeight(cur);
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(id, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES});
    CGDisplayModeRef pick = NULL; double pick_hz = 0;
    for (CFIndex i = 0; modes && i < CFArrayGetCount(modes); i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i); double r = mode_hz(m);
        if (CGDisplayModeGetWidth(m) != w || CGDisplayModeGetHeight(m) != h || CGDisplayModeGetPixelWidth(m) != pw || CGDisplayModeGetPixelHeight(m) != ph || !CGDisplayModeIsUsableForDesktopGUI(m)) continue;
        if (hz_multiple(r, want) && r > pick_hz) { pick = m; pick_hz = r; }
    }
    if (!pick) LOG("front end: screen at %.0f Hz has no mode of this size at a multiple of %d Hz: frames are paced on the nearest refreshes", hz, want);
    else {
        CGError r = screen_set_mode(id, pick);
        LOG("front end: screen at %.0f Hz %s %.0f Hz for %d fps in fullscreen (DM_SCREEN_MATCH=0 keeps it)", hz, r == kCGErrorSuccess ? "switched to" : "could not be switched to", pick_hz, want);
        if (r == kCGErrorSuccess) { if (!g_match_orig) { g_match_orig = CGDisplayModeRetain(cur); g_match_id = id; } g_screen_fps = (int)round(pick_hz); }
    }
    if (modes) CFRelease(modes);
    CGDisplayModeRelease(cur);
}
void front_screen_match(int fps) {
    if (!g_layer || g_match_want == fps) return;   // no window (a windowless run's main thread runs the guest), or the rate as before
    g_match_want = fps; dispatch_async(dispatch_get_main_queue(), ^{ screen_match_apply(); });
}
// Player 1's keyboard layout (the launcher's Mac pad layout): D-pad IJKL, left stick the arrow keys, right stick
// IJKL as well so the two share keys, face buttons ZXCV, shoulders Q/E and 1/3, − and + on the minus and plus keys,
// and the two Shifts press the sticks. A key can carry a button and an axis, so the set of held keys is the state.
enum { AX_LSX_P = 1, AX_LSX_N = 2, AX_LSY_P = 4, AX_LSY_N = 8, AX_RSX_P = 16, AX_RSX_N = 32, AX_RSY_P = 64, AX_RSY_N = 128 };
static const struct { unsigned short key; uint64_t btn; unsigned axes; } g_kbd[] = {
    {34, DM_BTN_UP,    AX_RSY_P},   // I   D-pad up, right stick up
    {40, DM_BTN_DOWN,  AX_RSY_N},   // K   D-pad down, right stick down
    {38, DM_BTN_LEFT,  AX_RSX_N},   // J   D-pad left, right stick left
    {37, DM_BTN_RIGHT, AX_RSX_P},   // L   D-pad right, right stick right
    {126, 0, AX_LSY_P}, {125, 0, AX_LSY_N}, {123, 0, AX_LSX_N}, {124, 0, AX_LSX_P},   // arrows: left stick
    {56, DM_BTN_LS, 0}, {60, DM_BTN_RS, 0},                                          // left / right shift: press the stick
    {6, DM_BTN_A, 0}, {7, DM_BTN_B, 0}, {8, DM_BTN_X, 0}, {9, DM_BTN_Y, 0},           // Z X C V
    {12, DM_BTN_L, 0}, {14, DM_BTN_R, 0}, {18, DM_BTN_ZL, 0}, {20, DM_BTN_ZR, 0},     // Q E 1 3
    {27, DM_BTN_MINUS, 0}, {24, DM_BTN_PLUS, 0},                                      // − +
    {49, DM_BTN_SHAKE, 0},                                                            // Space: shaken while held
};
static int32_t axis_add(int32_t v, unsigned a, int p, int n) { if (a & p) v += DM_STICK_MAX; if (a & n) v -= DM_STICK_MAX; return v; }
static void push(void) {
    uint64_t m = 0; int32_t lx = 0, ly = 0, rx = 0, ry = 0;
    for (size_t i = 0; i < sizeof g_kbd / sizeof g_kbd[0]; i++) {
        unsigned a = g_kbd[i].axes;
        if (!g_keys[g_kbd[i].key & 0x7f]) continue;
        m |= g_kbd[i].btn;
        lx = axis_add(lx, a, AX_LSX_P, AX_LSX_N); ly = axis_add(ly, a, AX_LSY_P, AX_LSY_N);
        rx = axis_add(rx, a, AX_RSX_P, AX_RSX_N); ry = axis_add(ry, a, AX_RSY_P, AX_RSY_N);
    }
    #define CLAMP_STICK(v) ((v) > DM_STICK_MAX ? DM_STICK_MAX : (v) < -DM_STICK_MAX ? -DM_STICK_MAX : (v))
    dm_input_set(m, CLAMP_STICK(lx), CLAMP_STICK(ly), CLAMP_STICK(rx), CLAMP_STICK(ry));
    #undef CLAMP_STICK
}
static void release_keys(void) { for (int i = 0; i < 128; i++) g_keys[i] = 0; g_btn = 0; push(); }
static void on_key(NSEvent *e, int down) {
    if (!g_input_on) return;
    g_keys[e.keyCode & 0x7f] = down ? 1 : 0;
    push();
}

// Physical controllers (GameController) go to dm_pad_set_player, mapped as the iPhone's (DmGamepad.m read_pad, same layout); player 1's is ORed with the keyboard, a stick takes
// whichever is deflected more (hle_hid.c). DM_KEYS uses player 1's path, so player 1's controller touched during a script takes it over.
// Players: every controller with an extended gamepad profile holds a slot (pad_slots.h: player 1 first, a reconnected controller gets its player back), and hle_hid.c reports
// player n on its own npad while the slot is held (dm_pad_players). A one-player game that supports only No1 / Handheld still sees every controller as player 1 (hle_hid.c).
// With DM_PAD_MERGE=1 every controller is player 1, as before (the last one moved wins; when the last one goes away its buttons and sticks are released)
static pad_slots g_slots;
static GCController *g_held[DM_PLAYERS];   // the controller of each slot, kept alive while it holds it (the slot table keys on its pointer)
static int g_merge, g_kbd_own;
static int32_t pad_axis(float v) { return (int32_t)(fmaxf(-1.f, fminf(1.f, v)) * DM_STICK_MAX); }
static void pad_read(GCExtendedGamepad *g) {
    if (!g_input_on) return;
    int p = g_merge ? 0 : pad_slot_of(&g_slots, (__bridge const void *)g.controller); if (p < 0) return;
    dm_haptics_apple_controller(p, g.controller);
    uint64_t m = 0;
    #define K(btn, bit) if (btn.isPressed) m |= bit
    K(g.buttonB, DM_BTN_A); K(g.buttonA, DM_BTN_B); K(g.buttonY, DM_BTN_X); K(g.buttonX, DM_BTN_Y);   // by position: right A, bottom B, top X, left Y
    K(g.leftShoulder, DM_BTN_L); K(g.rightShoulder, DM_BTN_R); K(g.leftTrigger, DM_BTN_ZL); K(g.rightTrigger, DM_BTN_ZR);
    K(g.buttonMenu, DM_BTN_PLUS); K(g.buttonOptions, DM_BTN_MINUS); K(g.leftThumbstickButton, DM_BTN_LS); K(g.rightThumbstickButton, DM_BTN_RS);   // nil on pads without them: not pressed
    K(g.dpad.left, DM_BTN_LEFT); K(g.dpad.up, DM_BTN_UP); K(g.dpad.right, DM_BTN_RIGHT); K(g.dpad.down, DM_BTN_DOWN);
    #undef K
    dm_pad_set_player(p, m, pad_axis(g.leftThumbstick.xAxis.value), pad_axis(g.leftThumbstick.yAxis.value), pad_axis(g.rightThumbstick.xAxis.value), pad_axis(g.rightThumbstick.yAxis.value));
}
// Home and Capture: without this macOS takes them as system gestures (Home opens the Games app); the host gives them no function
static void pad_keep_system_buttons(GCController *c) { for (NSString *b in @[GCInputButtonHome, GCInputButtonShare]) c.physicalInputProfile.buttons[b].preferredSystemGestureState = GCSystemGestureStateDisabled; }
static const char *pad_name(GCController *c) { return c.vendorName.UTF8String ?: "?"; }
static void npad_name(int p, char *out, size_t cap) { uint32_t id = dm_player_npad(p); if (id == 0x20) snprintf(out, cap, "handheld"); else snprintf(out, cap, "%u", id); }
static void pro_players_changed(GCController *gone) {
    int count = 0, player = -1;
    for (GCController *c in GCController.controllers) if (c != gone && c.extendedGamepad && [c.productCategory isEqualToString:@"Switch Pro Controller"]) {
        count++; player = g_merge ? 0 : pad_slot_of(&g_slots, (__bridge const void *)c);
    }
    dm_motion_pro_players(count, player);
}
static void pro_devices_changed(void) { pro_players_changed(nil); }
// Called at start and on every connect / disconnect (gone: the controller that was just removed, nil on a connect)
static void pads_changed(GCController *gone) {
    if (g_merge) {
        int any = 0;
        for (GCController *c in GCController.controllers) if (c.extendedGamepad && c != gone) {
            any = 1; pad_keep_system_buttons(c); c.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *g, GCControllerElement *el) { (void)el; pad_read(g); };
            dm_motion_attach(c, 0);   // every controller is player 1: the last one moved drives its six-axis sensor
            pad_read(c.extendedGamepad);
        }
        if (gone) dm_motion_detach(gone, 0);
        if (!any) { dm_pad_set(0, 0, 0, 0, 0); dm_haptics_apple_controller(0, nil); }
        pro_players_changed(gone);
        return;
    }
    NSArray<GCController *> *now = GCController.controllers; char nb[16];
    for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p] && (g_held[p] == gone || ![now containsObject:g_held[p]])) {
        npad_name(p, nb, sizeof nb); LOG("controller '%s' disconnected: player %d (npad %s) is free", pad_name(g_held[p]), p + 1, nb);
        g_held[p].extendedGamepad.valueChangedHandler = nil;
        dm_motion_detach(g_held[p], p);
        dm_haptics_apple_controller(p, nil);
        pad_slot_free(&g_slots, (__bridge const void *)g_held[p]); g_held[p] = nil;
        dm_pad_set_player(p, 0, 0, 0, 0, 0);   // nothing stays pressed
    }
    for (GCController *c in now) if (c.extendedGamepad && c != gone && pad_slot_of(&g_slots, (__bridge const void *)c) < 0) {
        int p = pad_slot_take(&g_slots, (__bridge const void *)c, pad_name(c));
        if (p < 0) { LOG("controller '%s' connected: all %d players are taken, not used", pad_name(c), DM_PLAYERS); continue; }
        g_held[p] = c; pad_keep_system_buttons(c);
        c.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *g, GCControllerElement *el) { (void)el; pad_read(g); };
        dm_motion_attach(c, p);
        npad_name(p, nb, sizeof nb); LOG("controller '%s' connected: player %d (npad %s)%s", pad_name(c), p + 1, nb, c.motion.hasRotationRate ? ", with motion (gyro)" : "");
        pad_read(c.extendedGamepad);
    }
    dm_pad_players(pad_slot_mask(&g_slots));
    pro_players_changed(gone);
}
// Focus: a window that is no longer key sees no key-up, mouse-up or controller release, so whatever is held when it loses focus (another app, the text box, minimized) would
// stay pressed in the game. The front end releases only what it pressed itself: scripted buttons and sticks have their own path, and the touch is also DM_KEYS / DM_CTL's (hle_hid.c).
// Out of focus a controller's changes are ignored, so back in focus each controller is read as it is now (a button still held, a stick still deflected)
static int g_mouse_down;   // the mouse holds the touch (DmGameView)
static void input_release(void) {
    g_input_on = 0;
    dm_motion_pro_active(0);
    release_keys();
    if (g_mouse_down) { g_mouse_down = 0; dm_touch_set(NULL, 0); }
    if (g_merge) { for (GCController *c in GCController.controllers) if (c.extendedGamepad) { dm_pad_set(0, 0, 0, 0, 0); break; } }
    else for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p]) dm_pad_set_player(p, 0, 0, 0, 0, 0);
}
static void input_resume(void) {
    g_input_on = 1;
    dm_motion_pro_active(1);
    if (g_merge) { for (GCController *c in GCController.controllers) if (c.extendedGamepad) pad_read(c.extendedGamepad); }
    else for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p].extendedGamepad) pad_read(g_held[p].extendedGamepad);
}
static void pads_start(void) {
    const char *e = getenv("DM_PAD_MERGE"); g_merge = e && atoi(e);
    e = getenv("DM_KBD_PLAYER"); g_kbd_own = !g_merge && e && !strcmp(e, "own");
    static const char kbd = 0;
    if (g_kbd_own) pad_slot_take(&g_slots, &kbd, "keyboard");   // holds player 1 for good
    LOG("front end: %s", g_merge ? "every controller is player 1 (DM_PAD_MERGE)" : g_kbd_own ? "the keyboard is player 1, each controller a player of its own from player 2 on (DM_KBD_PLAYER=own)"
                                                                           : "each controller is a player of its own, the keyboard plays with player 1");
    pads_changed(nil);
    dm_motion_pro_start(pro_devices_changed);
}

// Mouse as a single-point touchscreen (front.h dm_touch_set): left button down / drag = finger 0, release = lifted. The content view takes the clicks,
// not a window-wide event monitor, so clicks on the title bar, the window buttons and the resize edges still reach AppKit.
@interface DmGameView : NSView @end
@implementation DmGameView
- (void)mouseDown:(NSEvent *)e { [self mouseDragged:e]; }
- (void)mouseDragged:(NSEvent *)e {
    if (!g_input_on) return;
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; NSSize b = self.bounds.size;
    double w = b.width, h = b.height;
    if (w <= 0 || h <= 0) return;
    if (w / h > 16.0 / 9.0) w = h * 16.0 / 9.0; else h = w * 9.0 / 16.0;   // the centered 16:9 picture the present fits into the view, as on the iPhone (DmGamepad.m)
    double x0 = (b.width - w) / 2, y0 = (b.height - h) / 2;
    dm_touch t = {0, (float)fmin(fmax((p.x - x0) / w, 0), 0.999), (float)fmin(fmax(1 - (p.y - y0) / h, 0), 0.999)};   // The AppKit view origin is at bottom left, the touchscreen origin is at top left
    dm_touch_set(&t, 1); g_mouse_down = 1;
}
- (void)mouseUp:(NSEvent *)e { (void)e; if (g_mouse_down) { g_mouse_down = 0; dm_touch_set(NULL, 0); } }
// The drawable follows the view in pixels: a layer assigned to a layer-backed view kept the drawable at the first window's 1280x720 in fullscreen too, so the game picture was
// scaled down to it and up again by the compositor
- (void)fitDrawable {
    CAMetalLayer *l = (CAMetalLayer *)self.layer; if (![l isKindOfClass:CAMetalLayer.class] || !self.window) return;
    l.contentsScale = self.window.backingScaleFactor;
    NSSize px = [self convertSizeToBacking:self.bounds.size]; if (px.width < 1 || px.height < 1 || CGSizeEqualToSize(l.drawableSize, px)) return;
    l.drawableSize = px; LOG("front end: drawable %.0fx%.0f", px.width, px.height);
}
- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; [self fitDrawable]; }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self fitDrawable]; }
@end

typedef struct { void (*fn)(void); } guest_arg;
static void *guest_tramp(void *p) {
    static char alt[65536];                       // The signal alternate stack is per thread; crash printing must also work on the guest thread
    stack_t ss = {.ss_sp = alt, .ss_size = sizeof alt}; sigaltstack(&ss, 0);
    ((guest_arg *)p)->fn(); LOG("guest thread finished"); exit(0);
}

// ---- First-launch shader library completion -----------------------------------------------------------------------------------------------------------
// A packed app that carries the split's shader package instead of a compiled library (dm/mac/pack_app.py --shader-pkg) has the inputs but not the result, and it runs on
// a Mac with no repository checkout, so it builds the library itself: dm/gfx/tools/own_compilers.py — the repo's own player-Mac path, the one
// scripts/build_ipa_from_nsp.py's build_shaders runs — as a child process, with a progress window, Cancel, and the result in a cache the host draws from.
// The launcher sets DM_SHADER_PKG (the bundled package), DM_SHADER_TREE (the bundled tool tree, a dm/ mirror) and DM_SHADER_CACHE (~/Library/Caches/nxnative/<title ID>)
// only when the app carries them; the development run (dm/host/dmhost with DM_MSL_DIR) sets none of them and this whole block does nothing.
// The cache: <cache>/games/<title ID>/ (a copy of the profile, which the tools rewrite: c1_full.tsv and cb_extent.tsv must name the library's stamp, and the bundle is
// signed and must not be written), <cache>/b-<chain>/ (the library the host reads), <cache>/cas/ (the per-shader compile cache: a cancelled or interrupted run continues
// from it), <cache>/build.log, and <cache>/complete.tsv, the stamp written last that the next launch trusts instead of preparing anything again.
// The build prints nothing until it ends, so progress is read from the files it writes (as scripts/build_ipa_from_nsp.py's ShaderWatch does): each finished key leaves
// <key>_b.metallib (the pulling variant <key>_bp.metallib is another file and is not counted) and the pool works on several keys at once.
static NSString *sp_env(const char *name) { const char *v = getenv(name); return v && *v ? @(v) : nil; }
extern char **environ;

static NSDictionary<NSString *, NSString *> *sp_table(NSString *path) {   // inputs.tsv, complete.tsv, game.tsv: key<TAB>value rows, '#' comment lines; nil when there is no file
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!s) return nil;
    NSMutableDictionary *t = [NSMutableDictionary dictionary];
    for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
        NSRange tab = [line rangeOfString:@"\t"];
        if (!line.length || [line hasPrefix:@"#"] || tab.location == NSNotFound) continue;
        t[[line substringToIndex:tab.location]] = [line substringFromIndex:tab.location + 1];
    }
    return t;
}

static BOOL sp_mkdirs(NSString *p) {
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:NULL] || [fm fileExistsAtPath:p];
}

static NSString *sp_chain(NSString *tree) {   // the chain version of the bundled tools, from the header they carry (dm/gfx/nvn/dmsh_chain.h, written by dmsh_chain.py --header)
    NSString *h = [NSString stringWithContentsOfFile:[tree stringByAppendingPathComponent:@"dm/gfx/nvn/dmsh_chain.h"] encoding:NSUTF8StringEncoding error:NULL];
    for (NSString *line in [h componentsSeparatedByString:@"\n"]) {
        if (![line hasPrefix:@"#define DMSH_CHAIN \""]) continue;
        NSString *v = [line substringFromIndex:[@"#define DMSH_CHAIN " length]];
        return v.length > 2 ? [v substringWithRange:NSMakeRange(1, v.length - 2)] : nil;
    }
    return nil;
}

static NSString *sp_profile_sha(NSString *tree, NSString *game) {   // sha256 of the bundled profile, by name then contents: a changed table is a library the cache must not keep trusting
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:[tree stringByAppendingFormat:@"/dm/games/%@", game] error:NULL];
    CC_SHA256_CTX c; CC_SHA256_Init(&c);
    for (NSString *n in [names sortedArrayUsingSelector:@selector(compare:)]) {
        NSData *d = [NSData dataWithContentsOfFile:[tree stringByAppendingFormat:@"/dm/games/%@/%@", game, n]];
        if (!d) continue;   // a folder: no profile has one
        CC_SHA256_Update(&c, n.UTF8String, (CC_LONG)strlen(n.UTF8String));
        CC_SHA256_Update(&c, d.bytes, (CC_LONG)d.length);
    }
    unsigned char md[CC_SHA256_DIGEST_LENGTH]; CC_SHA256_Final(md, &c);
    NSMutableString *s = [NSMutableString stringWithCapacity:2 * CC_SHA256_DIGEST_LENGTH];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", md[i]];
    return s;
}

static long sp_count(NSString *dir, NSString *suffix) {   // files whose name ends with suffix; -1 when the folder is not there ("_b.metallib" does not match the pulling variant "_bp.metallib")
    DIR *dp = opendir(dir.fileSystemRepresentation);
    if (!dp) return -1;
    const char *sfx = suffix.UTF8String; size_t sl = strlen(sfx), l; long n = 0; struct dirent *e;
    while ((e = readdir(dp))) if ((l = strlen(e->d_name)) >= sl && !memcmp(e->d_name + l - sl, sfx, sl) && (e->d_type == DT_REG || e->d_type == DT_UNKNOWN)) n++;
    closedir(dp);
    return n;
}

static NSMutableSet<NSString *> *sp_lib_keys(NSString *dir) {   // the keys that have a library: <key>_b.metallib in the library folder
    NSMutableSet *s = [NSMutableSet set];
    DIR *dp = opendir(dir.fileSystemRepresentation);
    if (!dp) return s;
    const char *sfx = "_b.metallib"; size_t sl = strlen(sfx), l; struct dirent *e;
    while ((e = readdir(dp))) if ((l = strlen(e->d_name)) > sl && !memcmp(e->d_name + l - sl, sfx, sl)) [s addObject:[[NSString alloc] initWithBytes:e->d_name length:l - sl encoding:NSUTF8StringEncoding]];
    closedir(dp);
    return s;
}

static NSMutableSet<NSString *> *sp_map_keys(NSString *shmap) {   // the keys the profile's shader_map.tsv names: the 4th field of each data row when it is a 16-digit key, as pack_app.py reads it (the map's own header row is a data row too)
    NSString *s = [NSString stringWithContentsOfFile:shmap encoding:NSUTF8StringEncoding error:NULL];
    NSMutableSet *k = [NSMutableSet set];
    NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
        if (!line.length || [line hasPrefix:@"#"]) continue;
        NSArray *f = [line componentsSeparatedByString:@"\t"];
        if (f.count > 3 && [f[3] length] == 16 && [f[3] rangeOfCharacterFromSet:[hex invertedSet]].location == NSNotFound) [k addObject:f[3]];
    }
    return k;
}

static char **sp_child_env(NSArray<NSString *> *extra, size_t *added) {   // environ plus the build's own variables, each only when the player's environment (env.txt included) has none
    size_t n = 0, m;
    while (environ[n]) n++;
    char **e = calloc(n + extra.count + 1, sizeof *e);
    for (size_t i = 0; i < n; i++) e[i] = environ[i];
    for (m = n; m < n + extra.count; m++) e[m] = NULL;
    *added = 0;
    for (NSString *kv in extra) {
        NSRange eq = [kv rangeOfString:@"="];
        if (eq.location == NSNotFound || getenv([[kv substringToIndex:eq.location] UTF8String])) continue;
        e[n + (*added)++] = strdup(kv.UTF8String);
    }
    e[n + *added] = NULL;
    return e;
}

static void sp_child_env_free(char **e, size_t added) {
    size_t n = 0;
    while (environ[n]) n++;
    for (size_t i = n; e && i < n + added; i++) free(e[i]);
    free(e);
}

static pid_t sp_spawn(NSArray<NSString *> *args, char **envp, NSString *log) {   // the child in its own process group (Cancel reaches its compiler and translator too), output to log
    pid_t pid = -1;
    char **argv = calloc(args.count + 1, sizeof *argv);
    for (NSUInteger i = 0; i < args.count; i++) argv[i] = strdup(args[i].UTF8String);
    posix_spawn_file_actions_t fa; posix_spawn_file_actions_init(&fa);
    if (log) {
        posix_spawn_file_actions_addopen(&fa, 1, log.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
        posix_spawn_file_actions_adddup2(&fa, 1, 2);
    }
    posix_spawnattr_t at; posix_spawnattr_init(&at);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_SETPGROUP); posix_spawnattr_setpgroup(&at, 0);
    int err = posix_spawn(&pid, argv[0], &fa, &at, argv, envp ?: environ);
    posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&at);
    if (err) { LOG("[RED] front end: cannot start %s: %s", argv[0], strerror(err)); pid = -1; }
    for (NSUInteger i = 0; i < args.count; i++) free(argv[i]);
    free(argv);
    return pid;
}

static int sp_run(NSArray<NSString *> *args, double timeout, NSString **out) {   // a probe: run it, collect its output, kill it after timeout seconds
    int fds[2];
    if (pipe(fds)) return -1;
    pid_t pid = -1; int st = -1;
    char **argv = calloc(args.count + 1, sizeof *argv);
    for (NSUInteger i = 0; i < args.count; i++) argv[i] = strdup(args[i].UTF8String);
    fcntl(fds[0], F_SETFL, O_NONBLOCK);
    posix_spawn_file_actions_t fa; posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fds[1], 1); posix_spawn_file_actions_adddup2(&fa, fds[1], 2);
    posix_spawn_file_actions_addclose(&fa, fds[0]); posix_spawn_file_actions_addclose(&fa, fds[1]);
    posix_spawnattr_t at; posix_spawnattr_init(&at);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_SETPGROUP); posix_spawnattr_setpgroup(&at, 0);
    int err = posix_spawn(&pid, argv[0], &fa, &at, argv, environ);
    posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&at);
    for (NSUInteger i = 0; i < args.count; i++) free(argv[i]);
    free(argv);
    close(fds[1]);
    if (err) { close(fds[0]); return -1; }
    NSMutableData *d = [NSMutableData data];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    for (;;) {
        char buf[4096]; ssize_t n;
        while ((n = read(fds[0], buf, sizeof buf)) > 0) [d appendBytes:buf length:(NSUInteger)n];
        if (waitpid(pid, &st, WNOHANG) == pid) { while ((n = read(fds[0], buf, sizeof buf)) > 0) [d appendBytes:buf length:(NSUInteger)n]; break; }
        if ([deadline timeIntervalSinceNow] < 0) { kill(-pid, SIGKILL); waitpid(pid, &st, 0); st = -1; break; }
        usleep(20000);
    }
    close(fds[0]);
    if (out) *out = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

static NSString *sp_duration(double s) {
    long t = (long)(s + 0.5);
    return t >= 3600 ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", t / 3600, (t / 60) % 60, t % 60] : [NSString stringWithFormat:@"%ld:%02ld", t / 60, t % 60];
}

static NSString *sp_num(long n) { return [NSNumberFormatter localizedStringFromNumber:@(n) numberStyle:NSNumberFormatterDecimalStyle]; }

// --- the window: a title, the phase, a bar, done/total, the elapsed and remaining time, and at the end a summary with Quit / Continue
static volatile int g_sp_sig;   // 1 = Cancel, 2 = Quit, 3 = Continue / Play
@interface DmSpBut : NSObject
@property (nonatomic) int sig;
@end
@implementation DmSpBut
- (void)hit:(id)sender { (void)sender; g_sp_sig = self.sig; LOG("front end: the preparation window's button %d was chosen", self.sig); }
@end
static NSWindow *g_sp_win; static NSTextField *g_sp_head, *g_sp_phase, *g_sp_count, *g_sp_time, *g_sp_body; static NSProgressIndicator *g_sp_bar;
static NSButton *g_sp_cancel, *g_sp_quit, *g_sp_go; static DmSpBut *g_sp_cancel_sig, *g_sp_quit_sig, *g_sp_go_sig;

static void sp_pump(double secs) {   // AppKit's events while the main thread waits (NSApp has not been run yet): the window draws and the buttons work
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:secs];
    for (;;) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        if (!e) break;
        [NSApp sendEvent:e];
    }
    if (g_sp_win) [g_sp_win displayIfNeeded];
}

static void sp_layout(void) {   // the views hang from the window's top edge, so the summary can be taller than the progress phase (bottom-left origin: y counts up from the bottom)
    CGFloat h = g_sp_win.contentView.bounds.size.height;
    g_sp_head.frame = NSMakeRect(20, h - 50, 520, 26);
    g_sp_phase.frame = NSMakeRect(20, h - 78, 520, 20);
    g_sp_bar.frame = NSMakeRect(20, h - 108, 520, 20);
    g_sp_count.frame = NSMakeRect(20, h - 134, 260, 18);
    g_sp_time.frame = NSMakeRect(280, h - 134, 260, 18);
    g_sp_body.frame = NSMakeRect(20, 44, 520, MAX(60, h - 190));
}

static void sp_open(NSString *title) {
    NSRect r = NSMakeRect(0, 0, 560, 250);
    g_sp_win = [[NSWindow alloc] initWithContentRect:r styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
    g_sp_win.title = title;
    g_sp_win.releasedWhenClosed = NO;
    NSView *cv = g_sp_win.contentView;
    g_sp_head = [NSTextField labelWithString:@""];
    g_sp_head.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    g_sp_phase = [NSTextField labelWithString:@""];
    g_sp_phase.font = [NSFont systemFontOfSize:13]; g_sp_phase.textColor = NSColor.secondaryLabelColor;
    g_sp_bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0, 0, 520, 20)];
    g_sp_bar.style = NSProgressIndicatorStyleBar; g_sp_bar.indeterminate = NO;
    g_sp_count = [NSTextField labelWithString:@""];
    g_sp_count.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular]; g_sp_count.textColor = NSColor.secondaryLabelColor;
    g_sp_time = [NSTextField labelWithString:@""]; g_sp_time.alignment = NSTextAlignmentRight;
    g_sp_time.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular]; g_sp_time.textColor = NSColor.secondaryLabelColor;
    g_sp_body = [NSTextField wrappingLabelWithString:@""];
    g_sp_body.font = [NSFont systemFontOfSize:11.5]; g_sp_body.hidden = YES;
    g_sp_cancel_sig = [DmSpBut new]; g_sp_cancel_sig.sig = 1;
    g_sp_quit_sig = [DmSpBut new]; g_sp_quit_sig.sig = 2;
    g_sp_go_sig = [DmSpBut new]; g_sp_go_sig.sig = 3;
    g_sp_cancel = [NSButton buttonWithTitle:@"Cancel" target:g_sp_cancel_sig action:@selector(hit:)]; g_sp_cancel.frame = NSMakeRect(446, 12, 94, 32);
    g_sp_go = [NSButton buttonWithTitle:@"Continue" target:g_sp_go_sig action:@selector(hit:)]; g_sp_go.frame = NSMakeRect(340, 12, 94, 32); g_sp_go.hidden = YES; g_sp_go.keyEquivalent = @"\r";
    g_sp_quit = [NSButton buttonWithTitle:@"Quit" target:g_sp_quit_sig action:@selector(hit:)]; g_sp_quit.frame = NSMakeRect(234, 12, 94, 32); g_sp_quit.hidden = YES;
    for (NSView *v in @[g_sp_head, g_sp_phase, g_sp_bar, g_sp_count, g_sp_time, g_sp_body, g_sp_cancel, g_sp_go, g_sp_quit]) [cv addSubview:v];
    sp_layout();
    [g_sp_win center];
    [g_sp_win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    sp_pump(0.05);
}

static void sp_show(NSString *head, NSString *phase, NSString *count, NSString *time, double done, double total) {
    g_sp_head.stringValue = head ?: @"";
    g_sp_phase.stringValue = phase ?: @"";
    g_sp_count.stringValue = count ?: @"";
    g_sp_time.stringValue = time ?: @"";
    g_sp_bar.indeterminate = NO; g_sp_bar.maxValue = total > 0 ? total : 1; g_sp_bar.doubleValue = done;
    sp_pump(0.0);
}

static void sp_busy(NSString *phase) {   // a step with no count of its own (copying the profile, the preflight checks, checking the result)
    g_sp_head.stringValue = @"Preparing the shader library";
    g_sp_phase.stringValue = phase ?: @"";
    g_sp_count.stringValue = @""; g_sp_time.stringValue = @"";
    g_sp_bar.indeterminate = YES; [g_sp_bar startAnimation:nil];
    sp_pump(0.0);
}

static int sp_ask(void) {   // wait for the player: 1 = quit, 0 = go on
    g_sp_sig = 0;
    LOG("front end: the preparation window waits for the player");
    while (!g_sp_sig) sp_pump(0.1);
    return g_sp_sig == 2 ? 1 : 0;
}

static void sp_end(NSString *head, NSString *body, NSString *label) {   // the summary: the plain-words text replaces the phase line, and the buttons become Quit / Continue (Play when all is well)
    g_sp_head.stringValue = head;
    g_sp_phase.stringValue = @"";
    g_sp_bar.indeterminate = NO; [g_sp_bar stopAnimation:nil]; g_sp_bar.hidden = YES;
    g_sp_body.stringValue = body ?: @""; g_sp_body.hidden = NO;
    [g_sp_win setContentSize:NSMakeSize(560, 250 + (body.length > 210 ? 130 : 60))];   // room for the plain-words text: the window is 560 wide, the body label wraps
    [g_sp_win center]; sp_layout();
    g_sp_cancel.hidden = YES;
    g_sp_go.title = label; g_sp_go.hidden = NO; g_sp_quit.hidden = [label isEqualToString:@"Play"];
    g_sp_go.keyEquivalent = @"\r";
}

// --- the checks: is the cache complete, and can this Mac build one at all
static NSString *sp_python(void) {   // a Python 3.9 or later: DM_PYTHON, then python3 in PATH, then the Command Line Tools' one
    NSMutableArray *tries = [NSMutableArray array];
    if (sp_env("DM_PYTHON")) [tries addObject:sp_env("DM_PYTHON")];
    for (NSString *d in [(sp_env("PATH") ?: @"/usr/bin:/bin:/usr/local/bin") componentsSeparatedByString:@":"])
        if (d.length) [tries addObject:[d stringByAppendingPathComponent:@"python3"]];
    [tries addObject:@"/usr/bin/python3"];
    for (NSString *p in tries) {
        if (![NSFileManager.defaultManager isExecutableFileAtPath:p]) continue;
        NSString *v = nil;
        if (sp_run(@[p, @"-c", @"import sys; print('%d.%d' % sys.version_info[:2])"], 30, &v)) continue;
        NSArray *a = [[v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsSeparatedByString:@"."];
        v = [v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (a.count == 2 && ([a[0] intValue] > 3 || ([a[0] intValue] == 3 && [a[1] intValue] >= 9))) { LOG("front end: the shader library is built with %s (Python %s)", p.UTF8String, v.UTF8String); return p; }
        LOG("front end: %s is Python %s, too old for the shader tools", p.UTF8String, v.UTF8String);
    }
    return nil;
}

static NSString *sp_cache_ok(NSString *tree, NSString *cache, NSString *game, NSString *chain, long *keys) {   // nil when the cache is complete, else why it is not
    NSDictionary *st = sp_table([cache stringByAppendingPathComponent:@"complete.tsv"]);
    if (!st) return @"no completion stamp";
    NSString *lib = [cache stringByAppendingFormat:@"/b-%@", chain];
    if (![st[@"chain"] isEqualToString:chain]) return [NSString stringWithFormat:@"built for chain %@", st[@"chain"] ?: @"?"];
    if (![st[@"game"] isEqualToString:game]) return [NSString stringWithFormat:@"built for game %@", st[@"game"] ?: @"?"];
    if (![st[@"profile"] isEqualToString:sp_profile_sha(tree, game)]) return @"the app's shader tables changed";
    // The host trusts a library only through its own stamp (nvn_mtl.m: the game and the inputs) and the table header that names it, so a cache without them is not complete
    NSDictionary *in = sp_table([lib stringByAppendingPathComponent:@"inputs.tsv"]);
    if (!in[@"inputs"] || ![in[@"inputs"] isEqualToString:st[@"inputs"]]) return @"the library has no stamp of its own";
    if (![in[@"game"] isEqualToString:game]) return @"the library's stamp names another game";
    NSString *c1 = [NSString stringWithContentsOfFile:[cache stringByAppendingFormat:@"/games/%@/c1_full.tsv", game] encoding:NSUTF8StringEncoding error:NULL];
    if ([c1 length] >= 0 && ![c1 hasPrefix:[NSString stringWithFormat:@"# chain b-%@ inputs %@ ", chain, in[@"inputs"]]]) return @"c1_full.tsv does not name this library";
    long want = [st[@"keys"] longLongValue], have = sp_count(lib, @"_b.metallib");
    if (want <= 0 || have < want) return [NSString stringWithFormat:@"%ld of %ld libraries are there", have, want];
    *keys = want;
    return nil;
}

static void sp_paths_for_host(NSString *cache, NSString *game) {   // the host reads the library from the cache and the tables beside the stamp that names it (DM_MSL_DIR is the parent of b-<chain>, nvn_mtl.m)
    setenv("DM_MSL_DIR", cache.fileSystemRepresentation, 1);
    setenv("DM_NVN_SHMAP", [cache stringByAppendingFormat:@"/games/%@/shader_map.tsv", game].fileSystemRepresentation, 1);
}

static NSString *sp_tail(NSString *log, NSUInteger lines) {   // the end of the build's log, for the summary and the app log
    NSString *s = [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:NULL];
    NSArray *a = [s componentsSeparatedByString:@"\n"];
    a = a.count > lines + 1 ? [a subarrayWithRange:NSMakeRange(a.count - lines - 1, lines)] : a;
    return [[a componentsJoinedByString:@"\n"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static int sp_prepare(void) {   // 0: the guest starts (DM_MSL_DIR on the cache when the library is there), 1: the player chose Quit
    NSString *pkg = sp_env("DM_SHADER_PKG"), *tree = sp_env("DM_SHADER_TREE"), *cache = sp_env("DM_SHADER_CACHE");
    if (!pkg || !tree || !cache || getenv("DM_NO_SHADER_SETUP")) return 0;   // the development run, and any app packed with a compiled library
    NSString *game = sp_env("DM_GAME");
    if (!game) {   // the launcher sets it from the Info.plist; a hand-made environment names the tree's only profile instead
        NSArray *d = [NSFileManager.defaultManager contentsOfDirectoryAtPath:[tree stringByAppendingPathComponent:@"dm/games"] error:NULL];
        game = d.count == 1 ? d[0] : nil;
    }
    NSString *chain = sp_chain(tree);
    long keys = 0;
    if (!game || !chain) {
        LOG("[RED] front end: the app's shader tree is incomplete: %s (game %s, chain %s)", tree.UTF8String, game.UTF8String ?: "?", chain.UTF8String ?: "?");
        return 0;   // a broken bundle: the launcher's "game data missing" alert covers it, and nothing here could help
    }
    NSString *why = sp_cache_ok(tree, cache, game, chain, &keys);
    if (!why) {
        LOG("front end: shader library complete (%ld keys, chain %s, %s); the host reads it from %s", keys, chain.UTF8String,
            (sp_table([cache stringByAppendingPathComponent:@"complete.tsv"])[@"when"] ?: @"-").UTF8String, cache.UTF8String);
        sp_paths_for_host(cache, game);
        return 0;
    }
    LOG("front end: the shader library is not ready (%s): the first-launch preparation runs now", why.UTF8String);

    NSString *games = [cache stringByAppendingPathComponent:@"games"], *prof = [games stringByAppendingPathComponent:game];
    NSString *lib = [cache stringByAppendingFormat:@"/b-%@", chain], *log = [cache stringByAppendingPathComponent:@"build.log"];
    NSString *c1 = [prof stringByAppendingPathComponent:@"c1_full.tsv"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *b in @[@"cs_romfs.bin", @"gs_romfs.bin", @"ps_romfs.bin", @"vs_romfs.bin"]) if (![fm fileExistsAtPath:[pkg stringByAppendingPathComponent:b]]) {
        LOG("[RED] front end: the app's shader package is incomplete: %s/%s is missing", pkg.UTF8String, b.UTF8String);
        sp_open([NSString stringWithFormat:@"Preparing %s", DM_GAME_NAME]);
        sp_end(@"The shader package is missing",
               [NSString stringWithFormat:@"This app should have carried the game's shaders (%@), and part of them is missing, so it cannot build them on this Mac. Every panel a shader draws stays black in the game, which is most of the picture. Pack the app again, or tell whoever built it.\n\nMissing: %@", pkg, b], @"Continue");
        sp_paths_for_host(cache, game);
        return sp_ask();
    }
    sp_open([NSString stringWithFormat:@"Preparing %s", DM_GAME_NAME]);
    NSDate *t0 = [NSDate date];
    sp_busy(@"Reading this game's shader tables");
    for (NSString *d in @[cache, games, prof]) if (!sp_mkdirs(d)) {
        LOG("[RED] front end: cannot create %s", d.UTF8String);
        sp_end(@"The shader library could not be prepared", [NSString stringWithFormat:@"This Mac does not allow writing to %@, where the library is kept.", cache], @"Continue");
        sp_paths_for_host(cache, game);
        return sp_ask();
    }
    [fm removeItemAtPath:[cache stringByAppendingPathComponent:@"complete.tsv"] error:NULL];   // nothing may trust the cache while it is being rebuilt
    for (NSString *n in [fm contentsOfDirectoryAtPath:[tree stringByAppendingFormat:@"/dm/games/%@", game] error:NULL]) {
        NSString *s = [tree stringByAppendingFormat:@"/dm/games/%@/%@", game, n], *d = [prof stringByAppendingPathComponent:n];
        BOOL dir = NO; if (![fm fileExistsAtPath:s isDirectory:&dir] || dir) continue;
        [fm removeItemAtPath:d error:NULL];
        [fm copyItemAtPath:s toPath:d error:NULL];
    }
    NSMutableSet *want = sp_map_keys([prof stringByAppendingPathComponent:@"shader_map.tsv"]);
    long total = (long)want.count;
    if (!total) {
        LOG("[RED] front end: no shader keys in %s", prof.UTF8String);
        sp_end(@"The shader library could not be prepared", [NSString stringWithFormat:@"The app's shader map (%@/shader_map.tsv) names no shaders.", prof], @"Continue");
        sp_paths_for_host(cache, game);
        return sp_ask();
    }
    // What building one needs on this Mac, checked before hours of work: a Python 3.9 or later, Xcode's Metal compiler, the .NET 10 runtime for the translator
    NSString *py = sp_python(), *out = nil, *trouble = nil;
    if (!py) trouble = @"There is no Python 3.9 or later on this Mac. Install Xcode's Command Line Tools (xcode-select --install) or Python from python.org.";
    else if (sp_run(@[@"/usr/bin/xcrun", @"-sdk", @"macosx", @"metal", @"--version"], 120, &out))
        trouble = [NSString stringWithFormat:@"This Mac has no Metal compiler, so it cannot build shaders: install Xcode and its Metal toolchain (xcodebuild -downloadComponent MetalToolchain).\n%@", [out substringToIndex:MIN(out.length, 200)]];
    else if (sp_run(@[[tree stringByAppendingPathComponent:@"dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate"], @"--source-sha"], 120, &out))
        trouble = [NSString stringWithFormat:@"This Mac cannot run the shader translator: it needs the .NET 10 runtime (brew install --cask dotnet-sdk).\n%@", [out substringToIndex:MIN(out.length, 200)]];
    if (trouble) {
        LOG("[RED] front end: %s", [trouble stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
        sp_end(@"The shader library cannot be built on this Mac", trouble, @"Continue");
        sp_paths_for_host(cache, game);
        return sp_ask();
    }
    // The build itself: own_compilers.py with no keys builds every key of the package into <cache>/b-<chain>, and writes the stamps and the two tables the host checks
    sp_busy(@"Starting the shader build");
    [fm createFileAtPath:log contents:nil attributes:nil];   // each run's log is its own: the summary reads it
    NSArray *extra = @[[@"DM_GAME=" stringByAppendingString:game], [@"DM_GAMES_DIR=" stringByAppendingString:games], @"DM_GAMES_FIRST=1", @"DMSH_TARGETS=mac",
                       [@"DMSH_CAS=" stringByAppendingString:[cache stringByAppendingPathComponent:@"cas"]], @"DM_ALLOW_OTHER_METAL=1"];
    size_t added = 0;
    char **envp = sp_child_env(extra, &added);
    pid_t pid = sp_spawn(@[py, [tree stringByAppendingPathComponent:@"dm/gfx/tools/own_compilers.py"], pkg, cache], envp, log);
    sp_child_env_free(envp, added);
    int status = 0;
    if (pid < 0) trouble = @"The shader build could not be started.";
    else {
        long have_now = 0;
        NSDate *last_scan = t0;
        // Until it ends: the count of finished libraries and the time that rate needs for the rest. Cancel kills its process group, so the compiler and the translator stop too
        for (;;) {
            int st = 0;
            pid_t r = waitpid(pid, &st, WNOHANG);
            if (r == pid) { status = WIFEXITED(st) ? WEXITSTATUS(st) : -1; break; }
            if (r < 0 && errno != EINTR) { status = -1; break; }
            if (g_sp_sig == 1) {
                g_sp_sig = 0;
                kill(-pid, SIGTERM);
                for (int i = 0; i < 200 && waitpid(pid, &st, WNOHANG) != pid; i++) usleep(25000);
                kill(-pid, SIGKILL);
                status = -2;
                break;
            }
            sp_pump(0.1);
            double took = -t0.timeIntervalSinceNow;
            sp_show(@"Preparing the shader library", @"Compiling this game's shaders", [NSString stringWithFormat:@"%@ of %@ libraries", sp_num(have_now), sp_num(total)],
                    [NSString stringWithFormat:@"elapsed %@ · about %@ left", sp_duration(took), sp_duration(have_now > 0 ? took / have_now * (double)(total - have_now) : 0)],
                    (double)have_now, (double)total);
            if ([last_scan timeIntervalSinceNow] < -0.75) { have_now = MAX(0, sp_count(lib, @"_b.metallib")); last_scan = [NSDate date]; }
        }
    }
    double spent = -t0.timeIntervalSinceNow;
    sp_busy(@"Checking the result");
    NSString *summary = sp_tail(log, 400), *in = sp_table([lib stringByAppendingPathComponent:@"inputs.tsv"])[@"inputs"];
    NSMutableString *notes = [NSMutableString string];
    for (NSString *line in [summary componentsSeparatedByString:@"\n"])
        if ([line containsString:@"[RED]"] || [line hasPrefix:@"note:"]) [notes appendFormat:@"%@\n", line];
    NSMutableSet *have = sp_lib_keys(lib);
    NSMutableArray *missing = [NSMutableArray array];
    for (NSString *k in want) if (![have containsObject:k]) [missing addObject:k];
    if (status == -2) {   // Cancel: the library is not stamped, so the next start prepares it again, reusing what the compile cache holds
        LOG("front end: the shader build was cancelled after %s: %ld of %ld libraries", sp_duration(spent).UTF8String, (long)have.count, total);
        sp_end(@"Preparation cancelled", [NSString stringWithFormat:@"%ld of %@ shaders were built and kept. The library is not complete, so the shaders it lacks stay black panels in the game, and the next start prepares the rest.", (long)have.count, sp_num(total)], @"Continue");
        sp_paths_for_host(cache, game);
        return sp_ask();
    }
    if (missing.count) {   // Continue starts the game with what there is: the host drops those draws, exactly as an incomplete library always did
        LOG("[RED] front end: %ld of %ld shader libraries are missing after the build (%s): the host drops those draws, which the player sees as black panels", (long)missing.count, total, log.UTF8String);
        for (NSString *line in [notes componentsSeparatedByString:@"\n"]) if (line.length) LOG("%s", line.UTF8String);
        NSMutableString *body = [NSMutableString stringWithFormat:@"%ld of %@ shaders could not be compiled, and a panel that draws with one of them stays black in the game. You can play anyway, or quit and fix what the log reports.%@", (long)missing.count, sp_num(total), missing.count == 1 ? [NSString stringWithFormat:@" First missing shader: %@.", missing.firstObject] : @""];
        if (notes.length) [body appendFormat:@"\nThe build reported: %@", [notes substringToIndex:MIN(notes.length, 320)]];   // the log's own [RED] and note: lines: what to fix
        [body appendFormat:@"\nBuild log: %@", log];
        sp_end(@"The shader library is incomplete", body, @"Continue");
        sp_paths_for_host(cache, game);
        return sp_ask();
    }
    // The tables the host checks before it trusts a library: c1_guard.py and cb_extent.py write them, and their header must name this library's stamp (nvn_mtl.m)
    if ([fm fileExistsAtPath:c1] && (!in || ![[NSString stringWithContentsOfFile:c1 encoding:NSUTF8StringEncoding error:NULL]
                                          hasPrefix:[NSString stringWithFormat:@"# chain b-%@ inputs %@ ", chain, in]])) {
        for (NSArray<NSString *> *t in @[@[@"c1_guard.py", @"c1_full.tsv"], @[@"cb_extent.py", @"cb_extent.tsv"]]) {
            NSString *tool = [tree stringByAppendingFormat:@"/dm/gfx/tools/%@", t[0]];
            if (sp_run(@[py, tool, cache, [prof stringByAppendingPathComponent:t[1]]], 900, &out)) LOG("[RED] front end: %s failed: %s", t[0].UTF8String, out.UTF8String);
        }
        if (![[NSString stringWithContentsOfFile:c1 encoding:NSUTF8StringEncoding error:NULL] hasPrefix:[NSString stringWithFormat:@"# chain b-%@ inputs %@ ", chain, in]]) {
            LOG("[RED] front end: %s does not name the library b-%s inputs %s", c1.UTF8String, chain.UTF8String, in.UTF8String ?: "?");
            sp_end(@"The shader library is incomplete", [NSString stringWithFormat:@"The shader tables the host reads do not match the library that was built (%@), so the game would draw without it. The build log is %@.", c1, log], @"Continue");
            sp_paths_for_host(cache, game);
            return sp_ask();
        }
    }
    // The completion stamp, last of all: a run that stops before this line is never trusted (the next launch prepares again and reuses the compile cache)
    NSString *stamp = [NSString stringWithFormat:@"# nxnative shader library, complete: written after the last library and the tables (dm/host/front_mac.m)\nchain\t%@\ngame\t%@\nkeys\t%ld\ninputs\t%@\nprofile\t%@\nwhen\t%@\n",
                       chain, game, total, in ?: @"-", sp_profile_sha(tree, game), [NSISO8601DateFormatter.new stringFromDate:[NSDate date]]];
    NSString *stamp_tmp = [cache stringByAppendingPathComponent:@"complete.tsv.tmp"];
    if (![stamp writeToFile:stamp_tmp atomically:NO encoding:NSUTF8StringEncoding error:NULL] || rename(stamp_tmp.fileSystemRepresentation, [cache stringByAppendingPathComponent:@"complete.tsv"].fileSystemRepresentation)) {
        LOG("[RED] front end: cannot write %s/complete.tsv", cache.UTF8String);
        sp_end(@"The shader library is incomplete", [NSString stringWithFormat:@"The library is built but its completion stamp could not be written (%@), so the next start prepares it again. The game starts now.", cache], @"Play");
        sp_paths_for_host(cache, game);
        return sp_ask();
    }
    LOG("front end: shader library complete after %s: %ld keys, chain %s, %s", sp_duration(spent).UTF8String, total, chain.UTF8String, cache.UTF8String);
    for (NSString *line in [summary componentsSeparatedByString:@"\n"])
        if ([line hasPrefix:@"shaders "] || [line hasPrefix:@"Metal cache"] || [line hasPrefix:@"library stamp"] || [line hasPrefix:@"note:"]) LOG("%s", line.UTF8String);
    sp_end(@"Shader library ready", [NSString stringWithFormat:@"%@ shader libraries in %@. The next starts use them straight away, without preparing anything.", sp_num(total), sp_duration(spent)], @"Play");
    sp_paths_for_host(cache, game);
    return sp_ask();
}

// Metal reads MTL_HUD_ENABLED when the process makes its first device, which can be before the window: set from DM_METAL_HUD before main (set in front_run, the HUD did not show)
__attribute__((constructor)) static void hud_env(void) { front_hud_env(); }
void front_run(void (*guest)(void)) {
    // A game: tell macOS its work is latency-critical, so the system does not trade its frame time for power while the frame rate is capped
    static id activity; activity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical reason:@"game"];
    if (!getenv("DM_WINDOW")) { guest(); return; }
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        int quit = sp_prepare();   // a packed app that carries the shader package: complete the library before the guest starts (no window, and no work, in the development run)
        if (g_sp_win) { [g_sp_win close]; g_sp_win = nil; }
        if (quit) exit(0);
        NSRect r = NSMakeRect(0, 0, 1280, 720);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:r
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
                                                      backing:NSBackingStoreBuffered defer:NO];
        win.title = @DM_GAME_NAME;   // the game profile's name (game name label)
        // Fullscreen: without FullScreenPrimary the green button only zooms the window. The present path already scales
        // the game picture to fit the drawable with black bars around it, so fullscreen keeps the game's aspect ratio.
        win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        NSView *v = win.contentView = [[DmGameView alloc] initWithFrame:r];
        v.wantsLayer = YES;
        g_layer = [CAMetalLayer layer];
        g_layer.device = MTLCreateSystemDefaultDevice();
        g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        g_layer.contentsScale = win.backingScaleFactor;
        if (getenv("DM_METAL_HUD") && atoi(getenv("DM_METAL_HUD"))) { g_layer.developerHUDProperties = @{@"mode": @"default"}; LOG("front end: Metal performance HUD on (DM_METAL_HUD)"); }   // Apple's HUD over the game: frame rate, frame and GPU time, memory
        v.layer = g_layer; [(DmGameView *)v fitDrawable];
        [win center];
        [win makeKeyAndOrderFront:nil];
        g_screen_fps = (int)(win.screen ?: NSScreen.mainScreen).maximumFramesPerSecond;
        g_win = win;
        [NSApp activateIgnoringOtherApps:YES];
        // Main menu: AppKit runs ⌘ shortcuts only through menu items, so ⌘Q quits and ⌃⌘F toggles fullscreen from here (AppKit shows the item as Globe-F and keeps ⌃⌘F as a hidden twin)
        NSMenu *bar = [NSMenu new], *app = [NSMenu new], *wm = [[NSMenu alloc] initWithTitle:@"Window"];
        [[bar addItemWithTitle:@"" action:nil keyEquivalent:@""] setSubmenu:app];
        [app addItemWithTitle:@"Quit " DM_GAME_NAME action:@selector(terminate:) keyEquivalent:@"q"];
        [[bar addItemWithTitle:@"Window" action:nil keyEquivalent:@""] setSubmenu:wm];
        [wm addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"].keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
        NSApp.mainMenu = bar;
        const char *fs = getenv("DM_FULLSCREEN");   // 1 (or any value but 0): start in fullscreen; 0, the settings window's Window, or unset: a window
        if (fs && strcmp(fs, "0")) dispatch_async(dispatch_get_main_queue(), ^{ [win toggleFullScreen:nil]; });
        for (NSNotificationName nm in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification])
            [NSNotificationCenter.defaultCenter addObserverForName:nm object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                GCController *c = n.object; int conn = n.name == GCControllerDidConnectNotification;
                if (!c.extendedGamepad || g_merge) LOG("controller %s: %s%s", conn ? "connected" : "disconnected", pad_name(c), c.extendedGamepad ? "" : " (no extended gamepad profile: not used)");
                pads_changed(conn ? nil : c); }];
        dm_haptics_apple_init();
        pads_start();
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskKeyUp handler:^NSEvent *(NSEvent *e) {
            if (e.window != win) return e;   // Only swallow keys for the game window; other windows such as the software keyboard input box receive typing as usual
            if (e.type == NSEventTypeKeyDown && (e.modifierFlags & NSEventModifierFlagCommand)) return e;   // ⌘ shortcuts go to the menu; a key released while ⌘ is held still reaches the game, or it would stay pressed
            if (!e.isARepeat) on_key(e, e.type == NSEventTypeKeyDown);
            return nil;   // Swallow it to avoid the system beep
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification object:win queue:nil
                                                      usingBlock:^(NSNotification *n) { (void)n; exit(0); }];
        // Lifecycle (hle.h / dm.h): focus lost → 2, focus regained → 1; minimized → 3 + audio paused + GPU suspended, restored → resume (followed by focus regained → 1).
        // Input is released when the window stops being key (and when it is minimized) and taken up again when it is key again
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:NSWindowDidChangeScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; if (win.screen) { g_screen_fps = (int)win.screen.maximumFramesPerSecond; g_layer.contentsScale = win.backingScaleFactor; } screen_match_apply(); }];
        // Entering and leaving fullscreen: the layer is layer-backed, so its frame (and with it the drawable) follows the
        // content view by itself; only the scale factor has to be carried over to the screen the window ended up on. The screen's rate is matched in fullscreen only (screen_match_apply)
        [nc addObserverForName:NSWindowDidEnterFullScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; g_fullscreen = 1; g_layer.contentsScale = win.backingScaleFactor; screen_match_apply(); }];
        [nc addObserverForName:NSWindowDidExitFullScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; g_fullscreen = 0; g_layer.contentsScale = win.backingScaleFactor; screen_match_apply(); }];
        [nc addObserverForName:NSWindowDidResignKeyNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; input_release(); if (!win.miniaturized) dm_focus_set(2); }];
        [nc addObserverForName:NSWindowDidBecomeKeyNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; input_resume(); dm_focus_set(1); }];
        [nc addObserverForName:NSWindowDidMiniaturizeNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; input_release(); dm_focus_set(3); dm_audio_suspend(1); dm_gfx_suspend(1); }];
        [nc addObserverForName:NSWindowDidDeminiaturizeNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; dm_gfx_suspend(0); dm_audio_suspend(0); dm_focus_set(2); }];
        // Guest thread: 64 MiB stack (the Switch main thread stack is specified by npdm; the host gives plenty)
        static guest_arg ga; ga.fn = guest;
        pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 64u << 20);
        pthread_t th; if (pthread_create(&th, &a, guest_tramp, &ga)) die("pthread_create guest");
        [NSApp run];
    }
}

// Progress screen of the prepare step (front.h front_progress): a dark view over the game's, the title, a bar and a count, centered; AppKit views, so it draws while the game's thread waits
static NSView *g_prog; static NSTextField *g_prog_title, *g_prog_count; static NSProgressIndicator *g_prog_bar;
static NSTextField *prog_label(NSRect r, CGFloat size, NSFontWeight w, NSColor *c) {
    NSTextField *t = [NSTextField labelWithString:@""]; t.frame = r; t.alignment = NSTextAlignmentCenter; t.textColor = c;
    t.font = [NSFont monospacedDigitSystemFontOfSize:size weight:w]; return t;
}
void front_progress(const char *title, long done, long total) {
    if (!g_layer) return;
    NSString *tt = title ? @(title) : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!tt) { [g_prog removeFromSuperview]; g_prog = nil; return; }
        if (!g_prog) {
            NSView *cv = g_win.contentView;
            g_prog = [[NSView alloc] initWithFrame:cv.bounds]; g_prog.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            g_prog.wantsLayer = YES; g_prog.layer.backgroundColor = [NSColor colorWithWhite:0.06 alpha:0.94].CGColor;
            NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(floor((cv.bounds.size.width - 400) / 2), floor((cv.bounds.size.height - 96) / 2), 400, 96)];
            box.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin;
            g_prog_title = prog_label(NSMakeRect(0, 62, 400, 30), 20, NSFontWeightSemibold, NSColor.whiteColor);
            g_prog_bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 36, 360, 20)];
            g_prog_bar.style = NSProgressIndicatorStyleBar; g_prog_bar.indeterminate = NO; g_prog_bar.minValue = 0;
            g_prog_count = prog_label(NSMakeRect(0, 4, 400, 22), 13, NSFontWeightRegular, [NSColor colorWithWhite:0.72 alpha:1]);
            [box addSubview:g_prog_title]; [box addSubview:g_prog_bar]; [box addSubview:g_prog_count]; [g_prog addSubview:box];
            [cv addSubview:g_prog];
        }
        g_prog_title.stringValue = tt; g_prog_bar.maxValue = total > 0 ? (double)total : 1; g_prog_bar.doubleValue = (double)done;
        g_prog_count.stringValue = [NSString stringWithFormat:@"%@ of %@", [NSNumberFormatter localizedStringFromNumber:@(done) numberStyle:NSNumberFormatterDecimalStyle],
                                    [NSNumberFormatter localizedStringFromNumber:@(total) numberStyle:NSNumberFormatterDecimalStyle]];
    });
}

// Software keyboard input box (front.h): the main thread shows an NSAlert + text field and the guest thread waits synchronously for the result. Not shown in windowless mode (returns -1, the caller treats it as cancel)
extern int g_swkbd_min_chars;   // hle_swkbd.c: this input's minimum length from ShowKeyboardArg; the applet keeps OK disabled until the text is long enough
int front_text_input(const char *title, const char *sub, const char *guide, const char *initial, int max_chars, char *out, int out_cap) {
    if (!g_layer) return -1;
    __block int r = 0;
    __block NSString *text = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        // The box takes the keyboard and the mouse, so the game window never sees the key-up of the button or the touch-up of the click that opened it: nothing may stay pressed
        // while it is up, or the game reads the stuck button / touch the moment the box closes (Stardew Valley's character creation re-opened the keyboard endlessly)
        release_keys();
        dm_touch_set(NULL, 0);
        int min_chars = g_swkbd_min_chars > 0 ? g_swkbd_min_chars : 0;
        NSString *info = [NSString stringWithFormat:@"%s%s%s", sub ? sub : "", sub && *sub && guide && *guide ? "\n" : "", guide ? guide : ""];
        for (;;) {
            NSAlert *a = [NSAlert new];
            a.messageText = title && *title ? @(title) : @"Input";
            a.informativeText = info;
            [a addButtonWithTitle:@"OK"]; [a addButtonWithTitle:@"Cancel"];
            NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 24)];
            f.stringValue = text ?: (initial ? @(initial) : @"");
            if (guide && *guide) f.placeholderString = @(guide);
            a.accessoryView = f; a.window.initialFirstResponder = f;
            r = [a runModal] == NSAlertFirstButtonReturn;
            text = f.stringValue;
            if (!r || (int)text.length >= min_chars) break;
            // On hardware the applet would not have accepted the shorter text (OK stayed disabled); a game that rejects it re-opens the keyboard for ever, so the box comes back with the rule instead
            info = [info stringByAppendingFormat:@"\nAt least %d characters are needed here.", min_chars];
        }
    });
    if (!r) return 0;
    (void)max_chars;                              // Truncation is done uniformly in hle_swkbd.c in UTF-16 units
    snprintf(out, out_cap, "%s", text.UTF8String);
    return 1;
}
