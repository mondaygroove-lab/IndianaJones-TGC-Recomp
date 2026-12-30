// UIKit side of the window system, replacing cocoa.m on iOS (same cocoa.h interface).
//
// Adapted from the DOOM and Wolfenstein iOS ports (same structure, input and lifecycle handling); the touch controls are Indiana Jones and the Great Circle's.
// The guest runs on its own thread (boot_ios.m); UIKit owns the main thread. A guest top-level window becomes a
// UIView backed by a CAMetalLayer (the swap chain of the native Metal renderer, src/render/rn_frame.m) inside one full-screen root view controller, letterboxed to
// the window's aspect ratio. UIKit input becomes Win32 messages:
//   touch            -> left mouse button + pointer motion
//   hardware keyboard / mouse (GameController) -> keys, buttons, relative motion
// win_from_cocoa() and friends only take window.c's queue lock, so they may be called from UIKit's thread.
#import <UIKit/UIKit.h>
#include <sys/utsname.h>
#include <objc/runtime.h>
#include <objc/message.h>
#import <QuartzCore/CAMetalLayer.h>
#import <GameController/GameController.h>
#import <CoreMotion/CoreMotion.h>
#import <MetricKit/MetricKit.h>
#include <stdatomic.h>
#include <pthread.h>
#include <mach/mach.h>
#include <os/proc.h>
#include "cocoa.h"
void rt_log(const char *fmt, ...);
void rt_ios_gpu_pause(int paused);   // gpu_ios.c
int rt_ios_gpu_paused(void);         // gpu_ios.c

enum {
    WM_MOVE = 3, WM_SIZE = 5, WM_ACTIVATE = 6, WM_SETFOCUS = 7, WM_KILLFOCUS = 8, WM_CLOSE = 0x10, WM_ACTIVATEAPP = 0x1C,
    WM_MOUSEMOVE = 0x200, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_LBUTTONDBLCLK, WM_RBUTTONDOWN, WM_RBUTTONUP, WM_RBUTTONDBLCLK,
    WM_MBUTTONDOWN, WM_MBUTTONUP, WM_MBUTTONDBLCLK, WM_MOUSEWHEEL,
};
enum { VK_LBUTTON = 1, VK_RBUTTON = 2, VK_MBUTTON = 4 };

static int g_active;
static _Atomic int g_dx, g_dy;                 // raw motion since the last cocoa_mouse_delta
static _Atomic int g_cx, g_cy;                 // virtual cursor, guest pixels
static _Atomic int g_buttons;                  // MK_* mask (1 left, 2 right, 0x10 middle)
static _Atomic uint64_t g_key_hwnd;            // window that receives keyboard and mouse input
static _Atomic int g_pointer_locked;
static int g_scr_w = 1920, g_scr_h = 1080, g_scr_hz = 60;   // landscape native pixels
static UIViewController *g_root;
static UIView *g_controls;
static BOOL g_fx_on = YES;                       // FX button: the game's own MetalFX (r_antialiasing 2), set in rn_frame.m's present
static UIView *g_overlay;                       // the on-screen key row (Esc, Enter, ...)
static UILabel *g_mem_label;                    // the memory readout (MEM button on the key row, Settings > "Show memory usage")
// (the HUD button is gone: a layer keeps no Metal performance HUD)
static void metal_hud_apply(CAMetalLayer *l) { if (@available(iOS 16.0, *)) l.developerHUDProperties = nil; }
static UIButton *g_mem_btn;                     // the MEM button: outlined orange (serious) or red (critical) when the phone is hot
// External display (HDMI / USB-C / AirPlay), as in the DOOM 2016 port: the game views move to a window on that screen
// (g_host) and the phone keeps the touch controls and key row, with a touch pad (g_pad) behind them in place of the game view.
static UIView *g_host;                          // view holding the game views; nil = the phone's root view
static UIView *g_pad;                           // phone touch surface while the game is on the external display
static UIWindow *g_ext_window;
static void (^g_ext_wait)(void);                // game start waiting for the external display (launch with a display plugged in)
static UIView *game_host(void);
static int g_vw, g_vh;                          // emulated display mode (0 = native)
static double g_sens = 1.0;                     // look sensitivity multiplier (SENS button), touch and gyro
static _Atomic int g_iface_orient;               // UIInterfaceOrientation, kept current from the main thread
static void gyro_sync(void);                  // below: the motion sensors follow the GYRO button
static _Atomic int g_gyro_on;                   // gyro aiming (GYRO button)
static const double kSensSteps[] = { 0.5, 0.75, 1.0, 1.5, 2.0, 3.0 };

static void on_main(dispatch_block_t b) { if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b); }
int cocoa_is_main_thread(void) { return [NSThread isMainThread]; }
int cocoa_active(void) { return g_active; }

// Settings > Indiana Jones and the Great Circle > Graphics > "Resolution": the display the game is offered is this share of the screen, so it
// renders (and sizes its render targets) smaller; the screen scales the frame up.
static void apply_resolution_share(const char *what) {
    long pct = [NSUserDefaults.standardUserDefaults integerForKey:@"resolution_pct"];
    if (pct != 100 && pct != 75 && pct != 50) pct = 100;   // unset until the Settings page is opened: the default (the game's own video menu picks the resolution)
    int nw = g_scr_w, nh = g_scr_h;
    g_scr_w = (int)(nw * pct / 100) & ~1; g_scr_h = (int)(nh * pct / 100) & ~1;
    rt_log("[screen] game resolution %dx%d (%ld%% of the %s's %dx%d)\n", g_scr_w, g_scr_h, pct, what, nw, nh);
}
// Screen facts (main thread, before the guest starts) for display_ios.c: the phone's own screen, rounded to even pixels
// (the Duo's folded panel is 2032x1397). UIScreen.screens is not consulted: on a phone with a second built-in panel it
// lists that panel as another screen (from the DOOM and Wolfenstein ports).
// The phone's own panel in pixels (landscape). UIScreen.mainScreen always describes the Duo's outer panel (2034x1398)
// and stays so when the phone is unfolded; the app's window follows the panel it is on (951x669 pt on the inner one), so
// its size is used once it exists. A fold or unfold is noticed in the root view's layout (phone_panel_check).
static int g_panel_w, g_panel_h;               // the panel size the game was last given (pixels, before the Resolution share)
static void phone_panel_check(void);
static void phone_panel_px(int *w, int *h) {
    UIWindow *win = (g_root && g_root.isViewLoaded) ? g_root.view.window : nil;
    CGSize n = UIScreen.mainScreen.nativeBounds.size;
    if (win && win.bounds.size.width > 0 && win.bounds.size.height > 0) {
        CGFloat k = win.traitCollection.displayScale > 0 ? win.traitCollection.displayScale : UIScreen.mainScreen.scale;
        n = CGSizeMake(win.bounds.size.width * k, win.bounds.size.height * k);
    }
    *w = (int)lround(fmax(n.width, n.height)) & ~1; *h = (int)lround(fmin(n.width, n.height)) & ~1;
}
void cocoa_ios_screen_init(void) {
    UIScreen *s = UIScreen.mainScreen;
    CGSize n = s.nativeBounds.size; (void)n;
    phone_panel_px(&g_scr_w, &g_scr_h); g_panel_w = g_scr_w; g_panel_h = g_scr_h;
    g_scr_hz = (int)s.maximumFramesPerSecond;
    if (g_scr_hz < 30) g_scr_hz = 60;
    apply_resolution_share("phone screen");
    { struct utsname u; uname(&u);
      rt_log("[screen] %s, iOS %s: bounds %.0fx%.0f pt, native %.0fx%.0f px, scale %.2f/%.2f\n", u.machine,
             UIDevice.currentDevice.systemVersion.UTF8String, s.bounds.size.width, s.bounds.size.height, n.width, n.height, s.scale, s.nativeScale); }
}
static _Atomic int g_scr_read;                  // the game has read the screen size (display_ios.c builds its mode list once)
void cocoa_ios_screen(int *w, int *h, int *hz) { atomic_store(&g_scr_read, 1); *w = g_scr_w; *h = g_scr_h; *hz = g_scr_hz; }
// The game's display on an external display: its resolution (capped at 2560 wide), with the Resolution share applied.
static void use_screen_size(UIScreen *s) {
    CGSize n = s.currentMode.size;
    double w = fmax(n.width, n.height), h = fmin(n.width, n.height);
    if (w < 1 || h < 1) return;
    if (w > 2560) { h = h * 2560 / w; w = 2560; }
    g_scr_w = (int)w & ~1; g_scr_h = (int)h & ~1;
    g_scr_hz = (int)s.maximumFramesPerSecond; if (g_scr_hz < 30) g_scr_hz = 60;
    apply_resolution_share("external display");
}
double cocoa_refresh_hz(void) { return g_scr_hz; }

// ---------------- views ----------------
@class RTView;
static NSMutableArray<RTView *> *g_views;

@interface RTView : UIView
@property uint64_t hwnd;
@property double pxPerPt;                      // guest pixels per point
@property int gx, gy, gw, gh;                  // guest client rect
@property CGPoint last;
@property double downAt;
@property CGPoint start;
@property BOOL moved;
@property(weak) UITouch *tracking;
@end

static uint64_t mk_flags(void) { return (uint64_t)atomic_load(&g_buttons); }
static uint64_t pack_pos(int x, int y) { return (uint64_t)(uint16_t)x | (uint64_t)(uint16_t)y << 16; }
static int clampi(int v, int lo, int hi) { return v < lo ? lo : v > hi ? hi : v; }

static void mouse_button(uint64_t hwnd, int which, int down) {   // which: 1 left, 2 right, 4 middle
    int mk = which == 1 ? 1 : which == 2 ? 2 : 0x10;
    if (down) atomic_fetch_or(&g_buttons, mk); else atomic_fetch_and(&g_buttons, ~mk);
    uint32_t msg = which == 1 ? (down ? WM_LBUTTONDOWN : WM_LBUTTONUP) : which == 2 ? (down ? WM_RBUTTONDOWN : WM_RBUTTONUP) : (down ? WM_MBUTTONDOWN : WM_MBUTTONUP);
    extern void win_set_key(int vk, int down);
    win_set_key(which == 1 ? VK_LBUTTON : which == 2 ? VK_RBUTTON : VK_MBUTTON, down);
    di_mouse_button(which == 1 ? 0 : which == 2 ? 1 : 2, down);
    win_from_cocoa(hwnd, msg, mk_flags(), pack_pos(atomic_load(&g_cx), atomic_load(&g_cy)));
}
static void mouse_motion(uint64_t hwnd, int dx, int dy, int x, int y) {
    atomic_store(&g_cx, x); atomic_store(&g_cy, y);
    atomic_fetch_add(&g_dx, dx); atomic_fetch_add(&g_dy, dy);
    di_mouse_move(dx, dy);
    win_from_cocoa(hwnd, WM_MOUSEMOVE, mk_flags(), pack_pos(x, y));
}

// Touches come from the game view itself, or, while the game is on an external display, from the phone's touch pad,
// which stands for the whole game view: guest pixels per point of whichever view the finger is on.
static double touch_scale(RTView *v) { return g_pad ? v.gw / fmax(1, g_pad.bounds.size.width) : v.pxPerPt; }

@implementation RTView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) { self.multipleTouchEnabled = NO; self.backgroundColor = UIColor.blackColor; self.opaque = YES; }
    return self;
}
- (CGPoint)touchPoint:(UITouch *)t { return [t locationInView:g_pad ? g_pad : self]; }
- (void)point:(UITouch *)t x:(int *)x y:(int *)y {
    CGPoint p = [self touchPoint:t];
    double sx = touch_scale(self), sy = g_pad ? self.gh / fmax(1, g_pad.bounds.size.height) : self.pxPerPt;
    *x = clampi((int)lround(p.x * sx), 0, self.gw - 1); *y = clampi((int)lround(p.y * sy), 0, self.gh - 1);
}
// Trackpad style: dragging moves the cursor by relative motion, a short tap without movement is a left click at the cursor.
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.tracking) return;
    UITouch *t = ts.anyObject; self.tracking = t; self.last = self.start = [self touchPoint:t];
    self.downAt = CACurrentMediaTime(); self.moved = NO;
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    UITouch *t = self.tracking; if (!t || ![ts containsObject:t]) return;
    CGPoint p = [self touchPoint:t];
    if (hypot(p.x - self.start.x, p.y - self.start.y) > (atomic_load(&g_pointer_locked) ? 0 : 8)) self.moved = YES;
    if (!self.moved) return;
    double sens = atomic_load(&g_pointer_locked) ? 1.6 * g_sens : 1.0;   // look speed in gameplay
    double k = touch_scale(self) * sens;
    int dx = (int)lround((p.x - self.last.x) * k), dy = (int)lround((p.y - self.last.y) * k);
    self.last = p;
    mouse_motion(self.hwnd, dx, dy, clampi(atomic_load(&g_cx) + dx, 0, self.gw - 1), clampi(atomic_load(&g_cy) + dy, 0, self.gh - 1));
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    UITouch *t = self.tracking; if (!t || ![ts containsObject:t]) return;
    self.tracking = nil;
    if (atomic_load(&g_pointer_locked)) return;   // gameplay: touches only look around
    if (self.moved || CACurrentMediaTime() - self.downAt > 0.35) return;
    // A tap lands where the finger is: jump the cursor there, give the game a few frames to update the hovered
    // item (menus click the item under the cursor at that moment), then click.
    uint64_t hwnd = self.hwnd;
    int x, y; [self point:t x:&x y:&y];
    mouse_motion(hwnd, x - atomic_load(&g_cx), y - atomic_load(&g_cy), x, y);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        rt_log("[cocoa] tap click at %d,%d\n", atomic_load(&g_cx), atomic_load(&g_cy));
        // The menus' "[ENTER] SELECT" acts on the highlighted item; a mouse click on a checkbox toggled it twice
        // (net nothing), so a tap presses Enter on the item under the cursor instead.
        extern void win_key_from_cocoa(uint64_t hwnd, uint16_t mac_keycode, int down, int repeat, const uint16_t *chars, int nchars);
        uint16_t cr = '\r';
        win_key_from_cocoa(hwnd, 36, 1, 0, &cr, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ win_key_from_cocoa(hwnd, 36, 0, 0, NULL, 0); });
    });
}
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self touchesEnded:ts withEvent:e]; }
@end

// ---------------- root view controller ----------------
static void relayout_all(void);
static void overlay_front(void);
static void release_latched(void);
@interface RTRootViewController : UIViewController @property(strong) id extAccessory; @end
@implementation RTRootViewController
- (void)loadView { UIView *v = [UIView new]; v.backgroundColor = UIColor.blackColor; self.view = v; }
// iOS 27: an app only gets its own scene on an external display if the view controller on screen registers an external
// display scene accessory; otherwise iOS mirrors the phone, whatever Info.plist says. The SDK this builds with (26.x)
// has no declarations for it, so the calls go by name and only where the system has them (from the DOOM 2016 port).
- (void)viewDidLoad {
    [super viewDidLoad];
    Class acc = NSClassFromString(@"UISceneAccessory");
    SEL make = NSSelectorFromString(@"externalNonInteractiveSceneAccessoryWithConfiguration:");
    SEL reg = NSSelectorFromString(@"registerSceneAccessory:");
    if (!acc || ![acc respondsToSelector:make] || ![self respondsToSelector:reg]) { rt_log("[display] no scene accessory API (before iOS 27)\n"); return; }
    UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"External" sessionRole:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
    c.delegateClass = NSClassFromString(@"RTExternalSceneDelegate");
    id a = ((id (*)(id, SEL, id))objc_msgSend)(acc, make, c);
    self.extAccessory = a ? ((id (*)(id, SEL, id))objc_msgSend)(self, reg, a) : nil;
    rt_log("[display] external display scene accessory registered: %s\n", self.extAccessory ? "yes" : a ? "registered (no token)" : "no");
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)prefersPointerLocked { return atomic_load(&g_pointer_locked); }
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews]; relayout_all(); atomic_store(&g_iface_orient, (int)self.view.window.windowScene.interfaceOrientation);
    dispatch_async(dispatch_get_main_queue(), ^{ phone_panel_check(); });   // folded or unfolded?
    if (g_overlay) {   // the key row shrinks (from its top-left corner) when the screen is too narrow for it (the folded Duo)
        g_overlay.transform = CGAffineTransformIdentity;
        [g_overlay layoutIfNeeded];
        CGFloat need = g_overlay.bounds.size.width, h = g_overlay.bounds.size.height;
        UIEdgeInsets in = self.view.safeAreaInsets;
        CGFloat avail = self.view.bounds.size.width - in.left - in.right - 16, s = need > avail && need > 0 ? avail / need : 1;
        g_overlay.transform = s < 1 ? CGAffineTransformScale(CGAffineTransformMakeTranslation(-(1 - s) * need / 2, -(1 - s) * h / 2), s, s)
                                    : CGAffineTransformIdentity;
    }
}
@end

UIViewController *cocoa_ios_root(void) {   // main thread
    if (!g_root) {
        g_root = [RTRootViewController new];
        // Info.plist's GCSupportsControllerUserInteraction lets iOS use a controller to drive UIKit (menus, focus): without
        // an interaction claiming them, its buttons and sticks go to UIKit and GameController reports nothing pressed (a
        // controller that connects but does nothing, even in the game's menus). The whole game view takes them.
        if (@available(iOS 18.0, *)) {
            GCEventInteraction *gi = [GCEventInteraction new];
            gi.handledEventTypes = GCUIEventTypeGamepad;
            [g_root.view addInteraction:gi];
            rt_log("[gamepad] the game view takes controller input (GCEventInteraction)\n");
        }
    }
    return g_root;
}

// Guest client rect -> the view: fill the screen at the rect's own aspect ratio (letterboxed), drawable = cw x ch.
static UIView *game_host(void) { return g_host ? g_host : g_root.view; }
static void layout_view(RTView *v) {
    CGRect b = game_host().bounds;
    if (b.size.width < 1 || b.size.height < 1 || v.gw < 1 || v.gh < 1) return;
    double k = fmin(b.size.width / v.gw, b.size.height / v.gh);   // points per guest pixel
    CGRect f = CGRectMake(floor((b.size.width - v.gw * k) / 2), floor((b.size.height - v.gh * k) / 2), v.gw * k, v.gh * k);
    v.frame = f;
    v.pxPerPt = 1.0 / k;
    v.contentScaleFactor = 1.0 / k;
    CAMetalLayer *l = (CAMetalLayer *)v.layer;
    metal_hud_apply(l);
    l.contentsScale = 1.0 / k;
    // MetalFX (as the DOOM and Wolfenstein ports): the screen pixels the view covers. rn_frame.m's present reads this
    // ("rtUpscaleSize" on the layer): when it is larger than the game's frame, the frame is upscaled to it with the MetalFX
    // spatial scaler and the drawable is that size; without it (FX off, or the game at the screen's resolution already)
    // the drawable is the game's size and the screen stretches it.
    UIScreen *scr = g_host && g_ext_window ? g_ext_window.windowScene.screen : UIScreen.mainScreen;
    double sc = scr.nativeScale > 0 ? scr.nativeScale : scr.scale;
    double ow = round(f.size.width * sc), oh = round(f.size.height * sc);
    (void)ow; (void)oh;   // playable-4: no extra upscaling pass; the FX button switches the game's own MetalFX
    objc_setAssociatedObject(l, sel_registerName("rtUpscaleSize"), nil, OBJC_ASSOCIATION_RETAIN);
}
static void relayout_all(void) { for (RTView *v in g_views) layout_view(v); }

// ---------------- windows ----------------
void *cocoa_window_new(uint64_t hwnd, int x, int y, int cw, int ch, int titled, int resizable, int minimizable, const char *title) {
    __block void *res = NULL;
    on_main(^{
        UIViewController *root = cocoa_ios_root();
        (void)root.view;
        RTView *v = [[RTView alloc] initWithFrame:root.view.bounds];
        v.hwnd = hwnd; v.gx = x; v.gy = y; v.gw = cw; v.gh = ch; v.hidden = YES;
        if (!g_views) g_views = [NSMutableArray array];
        [g_views addObject:v];
        [game_host() addSubview:v];
        overlay_front();
        layout_view(v);
        g_active = 1;
        res = (__bridge_retained void *)v;
    });
    return res;
}
void cocoa_window_free(void *p) {
    on_main(^{
        RTView *v = (__bridge_transfer RTView *)p;
        [v removeFromSuperview]; [g_views removeObject:v];
        if (atomic_load(&g_key_hwnd) == v.hwnd) atomic_store(&g_key_hwnd, 0);
    });
}
void cocoa_window_show(void *p, int show, int activate) {
    on_main(^{
        RTView *v = (__bridge RTView *)p;
        v.hidden = !show;
        if (show) {
            [v.superview bringSubviewToFront:v]; overlay_front();
            atomic_store(&g_key_hwnd, v.hwnd);
            win_from_cocoa(v.hwnd, WM_ACTIVATE, 1, 0);
            win_from_cocoa(v.hwnd, WM_SETFOCUS, 0, 0);
        }
    });
}
void cocoa_window_minimize(void *p, int m) { (void)p; (void)m; }
void cocoa_window_zoom(void *p, int z) { (void)p; (void)z; }
void cocoa_window_state(void *p, int *mn, int *zm, int *vis) {
    __block int v = 1;
    on_main(^{ v = !((__bridge RTView *)p).hidden; });
    *mn = 0; *zm = 0; *vis = v;
}
void cocoa_window_set_style(void *p, int titled, int resizable, int minimizable) { (void)p; (void)titled; (void)resizable; (void)minimizable; }
void cocoa_window_set_client(void *p, int x, int y, int cw, int ch) {
    on_main(^{
        RTView *v = (__bridge RTView *)p;
        v.gx = x; v.gy = y; v.gw = cw; v.gh = ch;
        layout_view(v);
        rt_log("[cocoa] layout hwnd %llx guest %d,%d %dx%d -> view %.0fx%.0f pt, scale %.3f\n", (unsigned long long)v.hwnd, x, y, cw, ch,
               v.frame.size.width, v.frame.size.height, v.contentScaleFactor);
        win_from_cocoa(v.hwnd, WM_SIZE, 0, pack_pos(cw, ch));
    });
}
void cocoa_window_get_client(void *p, int *x, int *y, int *cw, int *ch) {
    __block int a, b, c, d;
    on_main(^{ RTView *v = (__bridge RTView *)p; a = v.gx; b = v.gy; c = v.gw; d = v.gh; });
    *x = a; *y = b; *cw = c; *ch = d;
}
void cocoa_window_set_title(void *p, const char *title) { (void)p; (void)title; }
void cocoa_window_activate(void *p) { cocoa_window_show(p, 1, 1); }
void *cocoa_window_layer(void *p) {
    __block void *l = NULL;
    on_main(^{ l = (__bridge void *)((__bridge RTView *)p).layer; });
    return l;
}
void cocoa_frame_insets(int titled, int resizable, int *l, int *t, int *r, int *b) { (void)titled; (void)resizable; *l = *t = *r = *b = 0; }
void cocoa_set_virtual_screen(int w, int h) { g_vw = w; g_vh = h; }   // the view letterboxes any size onto the screen

void cocoa_pump(int wait_ms) {
    if (![NSThread isMainThread]) return;
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, wait_ms > 0 ? wait_ms / 1000.0 : 0, true);
}

// ---------------- cursor ----------------
void cocoa_cursor_pos(int *x, int *y) { *x = atomic_load(&g_cx); *y = atomic_load(&g_cy); }
void cocoa_set_cursor_pos(int x, int y) { atomic_store(&g_cx, x); atomic_store(&g_cy, y); }
static atomic_int g_cursor_vis = 1;   // the game's cursor is shown (menus): no touch controls
static int g_pad_present;             // a game controller is connected: it drives the game, touch controls stay hidden
static void update_controls_visibility(void);   // defined after the controls view
static void pads_changed(void) {
    int n = 0; for (GCController *c in GCController.controllers) if (c.extendedGamepad) n++;
    if ((n > 0) != g_pad_present) rt_log("[cocoa] game controller %s: touch controls %s\n", n ? "connected" : "disconnected",
        n ? ([NSUserDefaults.standardUserDefaults boolForKey:@"pad_keep_gyro"] ? "reduced to GYRO and SENS" : "hidden") : "shown");
    g_pad_present = n > 0;
    update_controls_visibility();
}
void cocoa_cursor_visible(int v) {
    atomic_store(&g_pointer_locked, !v);
    rt_log("[cocoa] mouse capture %s\n", v ? "off" : "on");
    atomic_store(&g_cursor_vis, v);
    dispatch_async(dispatch_get_main_queue(), ^{ [g_root setNeedsUpdateOfPrefersPointerLocked]; update_controls_visibility(); });
}
void cocoa_mouse_delta(int *dx, int *dy) { *dx = atomic_exchange(&g_dx, 0); *dy = atomic_exchange(&g_dy, 0); }
// Win32 custom cursors (opt-in per game, rt_game.win32_cursors; Indiana Jones and the Great Circle doesn't use them): there is no pointer image to set here.
void *cocoa_cursor_new(const uint8_t *bgra, int w, int h, int hx, int hy) { (void)bgra; (void)w; (void)h; (void)hx; (void)hy; static int dummy; return &dummy; }
void cocoa_cursor_free(void *cursor) { (void)cursor; }
void cocoa_cursor_set(void *cursor, int blank) { (void)cursor; (void)blank; }
// The virtual cursor (rt_game.virtual_cursor, window.c) parks the Mac cursor; there is no pointer to park here.
void cocoa_mouse_associate(int on) { (void)on; }
// hidmouse.m (IOKit HID mouse counts) is macOS-only: Raw Input motion comes from touch, gyro and GCMouse (dinput.c -> rawinput.c)
void rt_hid_mouse_start(void) { rt_log("[cocoa] raw mouse: motion from touch, gyro and GCMouse\n"); }
void rt_hid_mouse_app_active(int a) { (void)a; }

// ---------------- clipboard ----------------
char *cocoa_clipboard_text(void) {
    __block char *r = NULL;
    on_main(^{ NSString *t = UIPasteboard.generalPasteboard.string; if (t) r = strdup(t.UTF8String ?: ""); });
    return r;
}
void cocoa_clipboard_set_text(const char *utf8) {
    NSString *t = [NSString stringWithUTF8String:utf8 ?: ""];
    on_main(^{ UIPasteboard.generalPasteboard.string = t ?: @""; });
}
void cocoa_clipboard_clear(void) { on_main(^{ UIPasteboard.generalPasteboard.items = @[]; }); }

// ---------------- dialogs ----------------
char *cocoa_choose_folder(const char *message) { (void)message; return NULL; }   // the game folder is fixed (boot_ios.m)

static UIViewController *top_vc(void) {
    UIViewController *t = g_root;
    while (t.presentedViewController) t = t.presentedViewController;
    return t;
}
// Blocks the calling (guest) thread until dismissed; from the main thread it returns at once.
void cocoa_alert(const char *title, const char *text) {
    NSString *t = [NSString stringWithUTF8String:title ?: ""], *x = [NSString stringWithUTF8String:text ?: ""];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    BOOL wait = ![NSThread isMainThread];
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:t message:x preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) { dispatch_semaphore_signal(sem); }]];
        [top_vc() presentViewController:a animated:YES completion:nil];
    });
    if (wait) dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
}
void cocoa_pick_friends(int n, const char *const *names, const char *const *details,
                        void (*done)(const int *picked, int npicked, void *ctx), void *ctx) {
    (void)n; (void)names; (void)details;
    dispatch_async(dispatch_get_main_queue(), ^{ done(NULL, 0, ctx); });   // no Steam overlay here
}
void cocoa_log_layer(void *p) {
    CAMetalLayer *l = (__bridge CAMetalLayer *)p;
    rt_log("[cocoa] layer bounds %.0fx%.0f pt, contentsScale %.3f, drawableSize %.0fx%.0f\n", l.bounds.size.width, l.bounds.size.height,
           l.contentsScale, l.drawableSize.width, l.drawableSize.height);
}

// ---------------- keyboard ----------------
// HID usage page 7 -> macOS virtual key code (window.c's key table is keyed by those).
static const uint8_t hid_to_mac[232] = {
    [0x04]=0,[0x05]=11,[0x06]=8,[0x07]=2,[0x08]=14,[0x09]=3,[0x0A]=5,[0x0B]=4,[0x0C]=34,[0x0D]=38,[0x0E]=40,[0x0F]=37,[0x10]=46,
    [0x11]=45,[0x12]=31,[0x13]=35,[0x14]=12,[0x15]=15,[0x16]=1,[0x17]=17,[0x18]=32,[0x19]=9,[0x1A]=13,[0x1B]=7,[0x1C]=16,[0x1D]=6,
    [0x1E]=18,[0x1F]=19,[0x20]=20,[0x21]=21,[0x22]=23,[0x23]=22,[0x24]=26,[0x25]=28,[0x26]=25,[0x27]=29,
    [0x28]=36,[0x29]=53,[0x2A]=51,[0x2B]=48,[0x2C]=49,[0x2D]=27,[0x2E]=24,[0x2F]=33,[0x30]=30,[0x31]=42,[0x33]=41,[0x34]=39,[0x35]=50,
    [0x36]=43,[0x37]=47,[0x38]=44,[0x39]=57,
    [0x3A]=122,[0x3B]=120,[0x3C]=99,[0x3D]=118,[0x3E]=96,[0x3F]=97,[0x40]=98,[0x41]=100,[0x42]=101,[0x43]=109,[0x44]=103,[0x45]=111,
    [0x49]=114,[0x4A]=115,[0x4B]=116,[0x4C]=117,[0x4D]=119,[0x4E]=121,[0x4F]=124,[0x50]=123,[0x51]=125,[0x52]=126,
    [0xE0]=59,[0xE1]=56,[0xE2]=58,[0xE3]=55,[0xE4]=62,[0xE5]=60,[0xE6]=61,[0xE7]=54,
};
static char hid_char(int u, int shift) {
    if (u >= 0x04 && u <= 0x1D) return (char)((shift ? 'A' : 'a') + u - 4);
    if (u >= 0x1E && u <= 0x27) return shift ? ")!@#$%^&*("[(u - 0x1E + 1) % 10] : "1234567890"[u - 0x1E];
    switch (u) {
    case 0x28: return '\r'; case 0x29: return 0x1B; case 0x2A: return 0x7F; case 0x2B: return '\t'; case 0x2C: return ' ';
    case 0x2D: return shift ? '_' : '-'; case 0x2E: return shift ? '+' : '='; case 0x2F: return shift ? '{' : '[';
    case 0x30: return shift ? '}' : ']'; case 0x31: return shift ? '|' : '\\'; case 0x33: return shift ? ':' : ';';
    case 0x34: return shift ? '"' : '\''; case 0x35: return shift ? '~' : '`'; case 0x36: return shift ? '<' : ',';
    case 0x37: return shift ? '>' : '.'; case 0x38: return shift ? '?' : '/';
    }
    return 0;
}
static _Atomic int g_shift;
static void key_event(int usage, int down) {
    if (usage < 0 || usage >= 232 || !(hid_to_mac[usage] || usage == 4)) return;
    uint64_t hwnd = atomic_load(&g_key_hwnd);
    if (!hwnd) return;
    if (usage == 0xE1 || usage == 0xE5) atomic_store(&g_shift, down);
    uint16_t ch[1]; int n = 0;
    char c = hid_char(usage, atomic_load(&g_shift));
    if (c && down) ch[n++] = (uint16_t)(unsigned char)c;
    win_key_from_cocoa(hwnd, hid_to_mac[usage], down, 0, ch, n);
}

static void attach_keyboard(GCKeyboard *kb) {
    kb.keyboardInput.keyChangedHandler = ^(GCKeyboardInput *input, GCControllerButtonInput *key, GCKeyCode code, BOOL pressed) { key_event((int)code, pressed); };
}
static void attach_mouse(GCMouse *m) {
    m.mouseInput.mouseMovedHandler = ^(GCMouseInput *mi, float dx, float dy) {
        uint64_t hwnd = atomic_load(&g_key_hwnd);
        int w = 1, h = 1; for (RTView *v in g_views) if (v.hwnd == hwnd) { w = v.gw; h = v.gh; }
        int ix = (int)lround(dx), iy = (int)lround(-dy);   // GameController's y is up
        mouse_motion(hwnd, ix, iy, clampi(atomic_load(&g_cx) + ix, 0, w - 1), clampi(atomic_load(&g_cy) + iy, 0, h - 1));
    };
    m.mouseInput.leftButton.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL p) { mouse_button(atomic_load(&g_key_hwnd), 1, p); };
    m.mouseInput.rightButton.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL p) { mouse_button(atomic_load(&g_key_hwnd), 2, p); };
    m.mouseInput.middleButton.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL p) { mouse_button(atomic_load(&g_key_hwnd), 4, p); };
    m.mouseInput.scroll.yAxis.valueChangedHandler = ^(GCControllerAxisInput *a, float v) {
        int d = (int)lround(v * 120);
        if (!d) return;
        di_mouse_wheel(d);
        win_from_cocoa(atomic_load(&g_key_hwnd), WM_MOUSEWHEEL, mk_flags() | (uint64_t)(uint16_t)(int16_t)d << 16, pack_pos(atomic_load(&g_cx), atomic_load(&g_cy)));
    };
}


// ---------------- on-screen keys ----------------
// A row of buttons over the game for the keys menus need without a keyboard (Space to continue, Esc, Enter, arrows).
static void overlay_front(void) { if (g_controls) [g_root.view bringSubviewToFront:g_controls]; if (g_overlay) [g_root.view bringSubviewToFront:g_overlay]; }
static void send_key(int mac, uint16_t ch, int down) {
    uint64_t hwnd = atomic_load(&g_key_hwnd);
    if (!hwnd) return;
    win_key_from_cocoa(hwnd, (uint16_t)mac, down, 0, down && ch ? &ch : NULL, down && ch ? 1 : 0);
}
@interface RTKeyButton : UIButton @property int mac; @property uint16_t ch; @end
@implementation RTKeyButton
- (void)pressed { send_key(self.mac, self.ch, 1); }
- (void)released { send_key(self.mac, self.ch, 0); }
@end
// The key row hides itself: it fades out 10 s after launch, after the last tap on the screen, or after the last press of
// one of its buttons, and a tap anywhere brings it back (from the DOOM and Wolfenstein ports). Alpha, not hidden: hidden
// would jump the layout and the Duo shrink transform; below 0.01 alpha UIKit stops sending it touches, so the hidden row
// can't be pressed by accident.
static unsigned g_overlay_gen;   // main thread; a newer show cancels older pending fades
static void overlay_show(void) {
    if (!g_overlay) return;
    unsigned gen = ++g_overlay_gen;
    if (g_overlay.alpha < 1) {
        rt_log("[cocoa] key row shown\n");
        [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{ g_overlay.alpha = 1; } completion:nil];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (!g_overlay || gen != g_overlay_gen) return;
        rt_log("[cocoa] key row faded\n");
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{ g_overlay.alpha = 0; } completion:nil];
    });
}
@interface RTOverlayTap : NSObject <UIGestureRecognizerDelegate> - (void)tapped:(UITapGestureRecognizer *)r; @end
@implementation RTOverlayTap
- (void)tapped:(UITapGestureRecognizer *)r { if (r.state == UIGestureRecognizerStateEnded) overlay_show(); }
// Alongside the game's own touch handling, never instead of it.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b { return YES; }
@end
static void overlay_autohide_start(void) {
    if (!g_overlay) return;
    static RTOverlayTap *target;   // gesture recognizers don't retain their target
    target = [RTOverlayTap new];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:target action:@selector(tapped:)];
    tap.cancelsTouchesInView = NO; tap.delaysTouchesBegan = NO; tap.delaysTouchesEnded = NO; tap.delegate = target;
    [g_root.view addGestureRecognizer:tap];
    overlay_show();   // visible at launch, fades after 10 s
}
// a gesture recognizer's target that runs a block (kept alive by the recognizer it is attached to)
@interface RTBlockTarget : NSObject
@property (copy) void (^block)(UIGestureRecognizer *);
+ (instancetype)with:(void (^)(UIGestureRecognizer *))b;
- (void)fire:(UIGestureRecognizer *)gr;
@end
@implementation RTBlockTarget
+ (instancetype)with:(void (^)(UIGestureRecognizer *))b { RTBlockTarget *t = [RTBlockTarget new]; t.block = b; return t; }
- (void)fire:(UIGestureRecognizer *)gr { if (self.block) self.block(gr); }
@end
static void overlay_keep_alive(UIControl *c) {   // a press of a key-row button restarts the 10 s
    [c addAction:[UIAction actionWithHandler:^(UIAction *a) { overlay_show(); }] forControlEvents:UIControlEventTouchDown];
}
static void build_overlay(void) {
    static const struct { const char *label; int mac; uint16_t ch; } keys[] = {
        {"Esc", 53, 0x1B}, {"Enter", 36, '\r'}, {"Space", 49, ' '}, {"Tab", 48, '\t'},
        {"\u25C0", 123, 0}, {"\u25B2", 126, 0}, {"\u25BC", 125, 0}, {"\u25B6", 124, 0}, {"Y", 16, 'y'}, {"N", 45, 'n'},
    };
    UIView *row = [UIView new];
    g_overlay = row;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    UIStackView *st = [UIStackView new];
    st.axis = UILayoutConstraintAxisHorizontal; st.spacing = 6; st.translatesAutoresizingMaskIntoConstraints = NO;
    for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) {
        RTKeyButton *b = [RTKeyButton buttonWithType:UIButtonTypeSystem];
        b.mac = keys[i].mac; b.ch = keys[i].ch;
        [b setTitle:[NSString stringWithUTF8String:keys[i].label] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
        b.layer.cornerRadius = 8; b.layer.borderWidth = 1; b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
        [b.widthAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        [b.heightAnchor constraintEqualToConstant:36].active = YES;
        [b addTarget:b action:@selector(pressed) forControlEvents:UIControlEventTouchDown];
        [b addTarget:b action:@selector(released) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [st addArrangedSubview:b];
    }
    UIButton *hide = [UIButton buttonWithType:UIButtonTypeSystem];
    [hide setTitle:@"\u2328" forState:UIControlStateNormal];
    [hide setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    hide.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45]; hide.layer.cornerRadius = 8;
    hide.translatesAutoresizingMaskIntoConstraints = NO;
    [hide.widthAnchor constraintEqualToConstant:44].active = YES; [hide.heightAnchor constraintEqualToConstant:36].active = YES;
    [hide addAction:[UIAction actionWithHandler:^(UIAction *a) { st.hidden = !st.hidden; }] forControlEvents:UIControlEventTouchUpInside];
    // FX: MetalFX upscaling on/off, to compare it with the screen's own scaling on the same scene (remembered)
    {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        if ([ud objectForKey:@"metalfx"]) g_fx_on = [ud boolForKey:@"metalfx"];
        UIButton *fx = [UIButton buttonWithType:UIButtonTypeSystem];
        void (^show)(UIButton *) = ^(UIButton *bb) {
            [bb setTitle:g_fx_on ? @"FX on" : @"FX off" forState:UIControlStateNormal];
            bb.backgroundColor = [UIColor colorWithWhite:g_fx_on ? 0.35 : 0 alpha:0.45];
        };
        fx.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        [fx setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        fx.layer.cornerRadius = 8; fx.layer.borderWidth = 1; fx.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
        [fx.widthAnchor constraintGreaterThanOrEqualToConstant:60].active = YES;
        [fx.heightAnchor constraintEqualToConstant:36].active = YES;
        show(fx);
        // the game's own MetalFX (its "DLSS" option, r_antialiasing 2; off: its temporal AA, 1), set by rn_frame.m at
        // the next frame. The game keeps the choice in its own settings; the label follows them (and the video menu).
        extern _Atomic int rn_fx_request, rn_fx_state;
        [fx addAction:[UIAction actionWithHandler:^(UIAction *a) {
            g_fx_on = !g_fx_on; show(fx);
            [ud setBool:g_fx_on forKey:@"metalfx"];
            rn_fx_request = g_fx_on;
            rt_log("[cocoa] FX button: the game's MetalFX %s\n", g_fx_on ? "on" : "off");
        }] forControlEvents:UIControlEventTouchUpInside];
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
            int s = rn_fx_state;
            if (s >= 0 && rn_fx_request < 0 && (BOOL)s != g_fx_on) { g_fx_on = s; show(fx); [ud setBool:g_fx_on forKey:@"metalfx"]; }
        }];
        [st addArrangedSubview:fx];
    }
    {   // FPS: the frame rate, Auto (the game's refresh rate and Settings) -> 60 -> 40 -> 30 -> 120 (boot_ios.m)
        extern int cocoa_ios_fps_button(int next);
        UIButton *fb = [UIButton buttonWithType:UIButtonTypeSystem];
        void (^show)(UIButton *) = ^(UIButton *bb) {
            int v = cocoa_ios_fps_button(0);
            [bb setTitle:v ? [NSString stringWithFormat:@"%d fps", v] : @"FPS auto" forState:UIControlStateNormal];
            bb.backgroundColor = [UIColor colorWithWhite:v ? 0.35 : 0 alpha:0.45];
        };
        fb.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        [fb setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        fb.layer.cornerRadius = 8; fb.layer.borderWidth = 1; fb.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
        [fb.widthAnchor constraintGreaterThanOrEqualToConstant:80].active = YES;
        [fb.heightAnchor constraintEqualToConstant:36].active = YES;
        show(fb);
        [fb addAction:[UIAction actionWithHandler:^(UIAction *a) { cocoa_ios_fps_button(1); show(fb); }] forControlEvents:UIControlEventTouchUpInside];
        [st addArrangedSubview:fb];
    }
    {   // MEM: the memory readout at the top of the screen on/off (the same choice as Settings > "Show memory usage", remembered)
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        UIButton *mem = [UIButton buttonWithType:UIButtonTypeSystem];
        g_mem_btn = mem;
        void (^show)(UIButton *, BOOL) = ^(UIButton *bb, BOOL on) {
            [bb setTitle:on ? @"MEM on" : @"MEM off" forState:UIControlStateNormal];
            bb.backgroundColor = [UIColor colorWithWhite:on ? 0.35 : 0 alpha:0.45];
        };
        mem.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        [mem setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        mem.layer.cornerRadius = 8; mem.layer.borderWidth = 1; mem.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
        [mem.widthAnchor constraintGreaterThanOrEqualToConstant:70].active = YES;
        [mem.heightAnchor constraintEqualToConstant:36].active = YES;
        show(mem, ![ud objectForKey:@"show_memory"] || [ud boolForKey:@"show_memory"]);
        [mem addAction:[UIAction actionWithHandler:^(UIAction *a) {
            BOOL on = g_mem_label ? g_mem_label.hidden : NO;   // toggled
            g_mem_label.hidden = !on; show(mem, on);
            [ud setBool:on forKey:@"show_memory"];
            rt_log("[cocoa] MEM button: memory readout %s\n", on ? "on" : "off");
        }] forControlEvents:UIControlEventTouchUpInside];
        // hold MEM: dump the next frame's render passes into Documents/dump (rn_debug.m; Settings > Debug: Metal 3)
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:nil action:nil];
        lp.minimumPressDuration = 1.0;
        RTBlockTarget *lpt = [RTBlockTarget with:^(UIGestureRecognizer *gr) {
            if (gr.state != UIGestureRecognizerStateBegan) return;
            extern _Atomic int rn_dbg_dump_request; rn_dbg_dump_request = 1;
            [mem setTitle:@"DUMP" forState:UIControlStateNormal];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ show(mem, !g_mem_label.hidden); });
        }];
        [lp addTarget:lpt action:@selector(fire:)];
        objc_setAssociatedObject(lp, "rt_target", lpt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [mem addGestureRecognizer:lp];
        [st addArrangedSubview:mem];
    }
    for (UIView *b in st.arrangedSubviews) if ([b isKindOfClass:UIControl.class]) overlay_keep_alive((UIControl *)b);
    overlay_keep_alive(hide);
    [g_root.view addSubview:g_overlay];
    [row addSubview:st]; [row addSubview:hide];
    UILayoutGuide *g = g_root.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:g.topAnchor constant:8], [row.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:8],
        [row.heightAnchor constraintEqualToConstant:36],
        [hide.leadingAnchor constraintEqualToAnchor:row.leadingAnchor], [hide.topAnchor constraintEqualToAnchor:row.topAnchor],
        [st.leadingAnchor constraintEqualToAnchor:hide.trailingAnchor constant:6], [st.topAnchor constraintEqualToAnchor:row.topAnchor],
        [row.trailingAnchor constraintEqualToAnchor:st.trailingAnchor],
    ]];
}


// ---------------- touch controls (gameplay) ----------------
// Left: a stick that holds W/A/S/D. Right: Indiana Jones and the Great Circle's default PC keys: fire and weapon mod (mouse buttons), jump, dash,
// melee, chainsaw, flame belch, equipment launcher, switch equipment, switch weapon mod, weapon wheel (hold Q and drag),
// plus the mouse wheel for weapons. If a key differs in your copy, rebind it in the game's Settings > Controls.
// Shown while the game has captured the mouse (cocoa_cursor_visible(0)), i.e. in gameplay.
@interface RTStick : UIView
@property(strong) UIView *knob; @property(weak) UITouch *tracking; @property int dirs;   // bit0 W, 1 A, 2 S, 3 D
@end
// The on-screen stick as a controller's left stick (XInputGetState, slot 1, when no controller is there: input.c).
// After its first use slot 1 stays connected (idle when the stick is let go), so the game doesn't see a controller
// come and go with every touch.
static _Atomic float g_tstick_x, g_tstick_y; static _Atomic int g_tstick_used;
static void touch_stick_set(double x, double y) { atomic_store(&g_tstick_x, (float)x); atomic_store(&g_tstick_y, (float)y); if (x || y) atomic_store(&g_tstick_used, 1); }
int ios_touch_stick(unsigned user, unsigned char st[16]) {
    if (user != 0 || !atomic_load(&g_tstick_used)) return 0;
    static uint32_t packet; static int16_t last[2];
    float fx = atomic_load(&g_tstick_x), fy = atomic_load(&g_tstick_y);
    int16_t v[2] = { (int16_t)fmax(-32768, fmin(32767, fx * 32767)), (int16_t)fmax(-32768, fmin(32767, fy * 32767)) };
    if (v[0] != last[0] || v[1] != last[1]) { last[0] = v[0]; last[1] = v[1]; packet++; }
    memset(st, 0, 16);
    memcpy(st, &packet, 4);
    memcpy(st + 8, v, 4);   // sThumbLX, sThumbLY
    static int said; if (!said++) rt_log("[cocoa] on-screen stick: analogue, as a controller's left stick (XInput slot 1)\n");
    return 1;
}
@implementation RTStick
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12]; self.layer.cornerRadius = f.size.width / 2;
        self.layer.borderWidth = 2; self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
        CGFloat k = f.size.width * 0.4;
        self.knob = [[UIView alloc] initWithFrame:CGRectMake((f.size.width - k) / 2, (f.size.height - k) / 2, k, k)];
        self.knob.backgroundColor = [UIColor colorWithWhite:1 alpha:0.5]; self.knob.layer.cornerRadius = k / 2; self.knob.userInteractionEnabled = NO;
        [self addSubview:self.knob];
    }
    return self;
}
- (void)layoutSubviews {   // the controls view resizes the stick for the screen: keep it round, knob in proportion
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, kn = w * 0.4;
    self.layer.cornerRadius = w / 2;
    if (!self.tracking) {
        self.knob.bounds = CGRectMake(0, 0, kn, kn); self.knob.layer.cornerRadius = kn / 2;
        self.knob.center = CGPointMake(w / 2, self.bounds.size.height / 2);
    }
}
- (void)setDirs:(int)d {   // (only ever 0 now: releases any W/A/S/D an older build held)
    static const int mac[4] = { 13, 0, 1, 2 };   // W A S D
    for (int i = 0; i < 4; i++) if (((d ^ _dirs) >> i) & 1) send_key(mac[i], 0, (d >> i) & 1);
    _dirs = d;
}
// Analogue: the knob's position is the left stick of a controller in XInput slot 1 (ios_touch_stick), so the game
// moves at any speed in any direction (it was W/A/S/D: full speed, eight directions). The game ignores a stick inside
// its dead zone (about a quarter of the way out): past a small dead zone of our own, the knob starts just outside it.
- (void)update:(UITouch *)t {
    CGPoint p = [t locationInView:self], c = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height / 2);
    double R = self.bounds.size.width / 2, dx = p.x - c.x, dy = p.y - c.y, len = hypot(dx, dy);
    if (len > R) { dx *= R / len; dy *= R / len; len = R; }
    self.knob.center = CGPointMake(c.x + dx, c.y + dy);
    double r = len / R, out = 0;
    if (r > 0.08) out = 0.27 + 0.73 * fmin(1.0, (r - 0.08) / 0.84);   // full speed a little before the rim
    double k = len > 0 ? out / r : 0;
    touch_stick_set(dx / R * k, -dy / R * k);   // XInput: up is +y
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { if (!self.tracking) { self.tracking = ts.anyObject; [self update:self.tracking]; } }
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { if (self.tracking && [ts containsObject:self.tracking]) [self update:self.tracking]; }
- (void)end:(NSSet<UITouch *> *)ts {
    if (!self.tracking || ![ts containsObject:self.tracking]) return;
    self.tracking = nil; self.dirs = 0; touch_stick_set(0, 0);
    self.knob.center = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height / 2);
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self end:ts]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self end:ts]; }
@end

static double g_ctl_alpha = 1.0;   // opacity of all touch controls (edit mode slider)
typedef enum { ACT_KEY, ACT_MOUSE, ACT_WHEEL, ACT_CUSTOM } ActKind;
@interface RTActionButton : UIButton @property ActKind kind; @property int code, arg; @property(copy) void (^tap)(RTActionButton *); @property BOOL armed; @property double downAt; @end
@implementation RTActionButton
- (void)fire:(int)down {
    uint64_t hwnd = atomic_load(&g_key_hwnd);
    if (self.kind == ACT_KEY) send_key(self.code, 0, down);
    else if (self.kind == ACT_MOUSE) mouse_button(hwnd, self.code, down);
    else if (down) {
        di_mouse_wheel(self.arg);
        win_from_cocoa(hwnd, WM_MOUSEWHEEL, mk_flags() | (uint64_t)(uint16_t)(int16_t)self.arg << 16, pack_pos(atomic_load(&g_cx), atomic_load(&g_cy)));
    }
    self.alpha = down ? 1.0 : 0.75;
}
// ALT FIRE (right mouse button, the secondary fire) is held while the primary fire is pressed, which two thumbs can't do
// alongside the stick and look. Press and hold it: the right button is down while you hold. Once it has been held for
// 0.5 s the button lights up (armed); letting go then fires the primary button, then releases the right button. Let go
// before 0.5 s and it only releases (a plain hold, e.g. zoom).
- (BOOL)isSecondary { return NO; }   // DOOM 2016's hold-to-arm ALT FIRE; Eternal's MOD is a plain hold (most mods fire while held)
- (void)setArmed:(BOOL)on {
    _armed = on;
    self.backgroundColor = [UIColor colorWithWhite:1 alpha:on ? 0.55 : 0.22];
    self.layer.borderColor = (on ? UIColor.systemOrangeColor : [UIColor colorWithWhite:1 alpha:0.45]).CGColor;
}
- (void)pressed {
    if (self.kind == ACT_CUSTOM) return;
    [self fire:1];
    if ([self isSecondary]) {
        self.downAt = CACurrentMediaTime();
        double t0 = self.downAt;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (self.downAt == t0 && self.state & UIControlStateHighlighted) self.armed = YES;   // still the same press
        });
    }
}
- (void)released {
    if (self.kind == ACT_CUSTOM) { if (self.tap) self.tap(self); return; }
    if ([self isSecondary]) {
        BOOL fireNow = self.armed;
        self.downAt = 0; self.armed = NO;
        if (fireNow) {   // held long enough: primary fire while the secondary is still down, then let both go
            uint64_t hwnd = atomic_load(&g_key_hwnd);
            mouse_button(hwnd, 1, 1);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                mouse_button(hwnd, 1, 0);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ mouse_button(hwnd, 2, 0); });
            });
            self.alpha = 0.75;
            return;
        }
    }
    [self fire:0];
}
// Hold FIRE or ALT FIRE and drag the same finger to keep aiming while it is held.
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    [super touchesMoved:ts withEvent:e];
    // FIRE and ALT FIRE: dragging the held finger aims. SWAP (Q): holding opens the weapon wheel and dragging picks a weapon.
    if (!(self.kind == ACT_MOUSE || (self.kind == ACT_KEY && self.code == 12))) return;
    UITouch *t = ts.anyObject;
    CGPoint p = [t locationInView:g_root.view], q = [t previousLocationInView:g_root.view];
    uint64_t hwnd = atomic_load(&g_key_hwnd);
    double k = 1.6 * g_sens;
    for (RTView *v in g_views) if (v.hwnd == hwnd) k *= touch_scale(v);
    int dx = (int)lround((p.x - q.x) * k), dy = (int)lround((p.y - q.y) * k);
    if (dx || dy) mouse_motion(hwnd, dx, dy, clampi(atomic_load(&g_cx) + dx, 0, 4095), clampi(atomic_load(&g_cy) + dy, 0, 4095));
}
@end

static RTActionButton *action(NSString *title, ActKind kind, int code, int arg, CGFloat size) {
    RTActionButton *b = [RTActionButton buttonWithType:UIButtonTypeCustom];
    b.kind = kind; b.code = code; b.arg = arg;
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:size > 80 ? 20 : 14];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.22]; b.alpha = 0.75;
    b.layer.cornerRadius = size / 2; b.layer.borderWidth = 2; b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.45].CGColor;
    b.bounds = CGRectMake(0, 0, size, size);
    [b addTarget:b action:@selector(pressed) forControlEvents:UIControlEventTouchDown];
    [b addTarget:b action:@selector(released) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return b;
}
@interface RTControlsView : UIView
@property(strong) RTStick *stick; @property(strong) NSArray<RTActionButton *> *buttons;
@property(strong) NSMutableArray<NSValue *> *offsets; @property(strong) NSArray<NSValue *> *defaultOffsets; @property(strong) NSArray<NSNumber *> *sizes; @property(strong) NSArray<NSString *> *names;   // each button's own name (its default label): the saved layout's keys
@property(strong) UIView *content, *panel; @property(strong) UIButton *gear; @property(strong) UISlider *slider;
@property(nonatomic) BOOL editing; @property(weak) RTActionButton *drag; @property CGPoint grab;
@end
@implementation RTControlsView
// Laid out for a large landscape screen (951 x 669 pt, the Duo's inner panel). A smaller one (its folded outer panel,
// 678 x 466 pt) gets the same layout scaled down, or the column beside FIRE goes off the top and the rest crowds left
// (from the DOOM port). Offsets and sizes are kept at that design size; edit mode saves them at it too.
static const CGFloat kCtlDesignW = 951, kCtlDesignH = 669;
- (CGFloat)scale { CGFloat W = self.bounds.size.width, H = self.bounds.size.height; return W > 0 && H > 0 ? fmin(1.0, fmin(W / kCtlDesignW, H / kCtlDesignH)) : 1.0; }
// Edit mode (the gear at the top right): buttons stop firing and can be dragged to new spots; a slider sets the opacity of all
// controls. Positions (offsets from the bottom-right corner) and opacity are saved in NSUserDefaults.
- (void)setEditing:(BOOL)on {
    _editing = on;
    for (RTActionButton *b in self.buttons) {
        b.userInteractionEnabled = !on;
        b.layer.borderWidth = on ? 3 : 2;
        b.layer.borderColor = (on ? UIColor.systemYellowColor : [UIColor colorWithWhite:1 alpha:0.45]).CGColor;
    }
    if (on) { release_latched(); self.stick.dirs = 0; }
    self.panel.hidden = !on; self.gear.hidden = on; self.drag = nil;
    [self setNeedsLayout];
}
- (void)enterEdit { self.editing = YES; }
- (void)doneEdit { self.editing = NO; [self save]; }
- (void)resetEdit {
    self.offsets = [self.defaultOffsets mutableCopy];
    g_ctl_alpha = 1.0; self.slider.value = 1.0; self.content.alpha = 1.0;
    [self save]; [self setNeedsLayout];
}
- (void)opacityChanged:(UISlider *)sl { g_ctl_alpha = sl.value; self.content.alpha = g_ctl_alpha; [self save]; }
- (void)save {
    // by button name: the old layout ("ctlOffsets") was by position in the list, and a build with the buttons in another
    // order put saved spots on the wrong buttons (GYRO over SENS)
    NSMutableDictionary *a = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < self.offsets.count && i < self.names.count; i++)
        a[self.names[i]] = @[ @(self.offsets[i].CGPointValue.x), @(self.offsets[i].CGPointValue.y) ];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setObject:a forKey:@"ctlLayout"]; [d removeObjectForKey:@"ctlOffsets"]; [d setDouble:g_ctl_alpha forKey:@"ctlAlpha"];
}
- (void)makePanel {
    UIView *p = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 360, 150)];
    p.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75]; p.layer.cornerRadius = 14; p.hidden = YES;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(16, 10, 328, 24)];
    l.text = @"Edit controls: drag buttons to move them"; l.textColor = UIColor.whiteColor; l.font = [UIFont boldSystemFontOfSize:14];
    l.textAlignment = NSTextAlignmentCenter; [p addSubview:l];
    UILabel *o = [[UILabel alloc] initWithFrame:CGRectMake(16, 52, 70, 30)];
    o.text = @"Opacity"; o.textColor = UIColor.whiteColor; o.font = [UIFont systemFontOfSize:14]; [p addSubview:o];
    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(90, 52, 254, 30)];
    sl.minimumValue = 0.15; sl.maximumValue = 1.0; sl.value = g_ctl_alpha;
    [sl addTarget:self action:@selector(opacityChanged:) forControlEvents:UIControlEventValueChanged];
    [p addSubview:sl]; self.slider = sl;
    UIButton *r = [UIButton buttonWithType:UIButtonTypeSystem]; r.frame = CGRectMake(16, 98, 150, 38);
    [r setTitle:@"Reset" forState:UIControlStateNormal]; [r addTarget:self action:@selector(resetEdit) forControlEvents:UIControlEventTouchUpInside];
    UIButton *d = [UIButton buttonWithType:UIButtonTypeSystem]; d.frame = CGRectMake(194, 98, 150, 38);
    [d setTitle:@"Done" forState:UIControlStateNormal]; [d addTarget:self action:@selector(doneEdit) forControlEvents:UIControlEventTouchUpInside];
    for (UIButton *b in @[ r, d ]) { b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.2]; b.layer.cornerRadius = 10; b.titleLabel.font = [UIFont boldSystemFontOfSize:16]; [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal]; [p addSubview:b]; }
    self.panel = p; [self addSubview:p];
    UIButton *g = [UIButton buttonWithType:UIButtonTypeCustom]; g.frame = CGRectMake(0, 0, 40, 40);
    [g setTitle:@"\u2699\uFE0E" forState:UIControlStateNormal]; g.titleLabel.font = [UIFont systemFontOfSize:22];
    g.backgroundColor = [UIColor colorWithWhite:1 alpha:0.15]; g.layer.cornerRadius = 20; g.alpha = 0.6;
    [g addTarget:self action:@selector(enterEdit) forControlEvents:UIControlEventTouchUpInside];
    self.gear = g; [self addSubview:g];
}
// The left half of the screen is a floating stick: a touch there puts the stick under the finger. Buttons keep their own
// touches; the right half's empty space goes to the game view (look).
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    if (v != self && v != self.content) return v;
    if (self.editing) return self;
    if (g_pad_present) return nil;
    return p.x < self.bounds.size.width * 0.5 ? self : nil;
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.editing) {
        CGPoint p = [ts.anyObject locationInView:self]; self.drag = nil;
        for (NSInteger i = (NSInteger)self.buttons.count - 1; i >= 0; i--) {
            RTActionButton *b = self.buttons[i];
            if (CGRectContainsPoint(CGRectInset(b.frame, -8, -8), p)) { self.drag = b; self.grab = CGPointMake(b.center.x - p.x, b.center.y - p.y); break; }
        }
        return;
    }
    if (self.stick.tracking) return;
    UITouch *t = ts.anyObject; CGPoint p = [t locationInView:self];
    CGFloat h = self.stick.bounds.size.width / 2;
    p.x = fmax(h, fmin(p.x, self.bounds.size.width - h)); p.y = fmax(h, fmin(p.y, self.bounds.size.height - h));
    self.stick.center = p; self.stick.alpha = 1;
    self.stick.tracking = t; [self.stick update:t];
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.editing) {
        if (!self.drag) return;
        CGPoint p = [ts.anyObject locationInView:self], c = CGPointMake(p.x + self.grab.x, p.y + self.grab.y);
        UIEdgeInsets in = self.safeAreaInsets; CGFloat W = self.bounds.size.width, H = self.bounds.size.height, h = self.drag.bounds.size.width / 2;
        c.x = fmax(in.left + h, fmin(c.x, W - in.right - h)); c.y = fmax(in.top + h, fmin(c.y, H - in.bottom - h));
        NSUInteger i = [self.buttons indexOfObject:self.drag];
        CGFloat k = [self scale];   // saved at design size
        self.offsets[i] = [NSValue valueWithCGPoint:CGPointMake((W - in.right - c.x) / k, (H - in.bottom - c.y) / k)];
        [self setNeedsLayout];
        return;
    }
    if (self.stick.tracking && [ts containsObject:self.stick.tracking]) [self.stick update:self.stick.tracking];
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.editing) { if (self.drag) [self save]; self.drag = nil; return; }
    if (!self.stick.tracking || ![ts containsObject:self.stick.tracking]) return;
    [self.stick end:ts];
    self.stick.alpha = 0.55; [self setNeedsLayout];   // back to the resting spot
}
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self touchesEnded:ts withEvent:e]; }
- (void)layoutSubviews {
    [super layoutSubviews];
    UIEdgeInsets in = self.safeAreaInsets; CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    CGFloat k = [self scale], sz = 150 * k;
    self.content.frame = self.bounds;
    self.gear.center = CGPointMake(W - in.right - 36, in.top + 30);
    self.panel.center = CGPointMake(W / 2, in.top + 16 + self.panel.bounds.size.height / 2);
    if (!self.stick.tracking) self.stick.frame = CGRectMake(in.left + 40 * k, H - in.bottom - sz - 30 * k, sz, sz);
    for (NSUInteger i = 0; i < self.buttons.count; i++) {       // offsets are from the bottom-right corner, at design size
        RTActionButton *b = self.buttons[i];
        CGFloat base = self.sizes[i].doubleValue, s = base * k;
        b.bounds = CGRectMake(0, 0, s, s);
        b.layer.cornerRadius = s / 2;
        b.titleLabel.font = [UIFont boldSystemFontOfSize:(base > 80 ? 20 : 11) * fmax(k, 0.8)];
        CGPoint o = self.offsets[i].CGPointValue;
        b.center = CGPointMake(W - in.right - o.x * k, H - in.bottom - o.y * k);
    }
}
@end
static void release_latched(void) {   // main thread: leaving gameplay lets go of a held ALT FIRE
    for (RTActionButton *b in ((RTControlsView *)g_controls).buttons) if (b.armed || b.downAt) { b.armed = NO; b.downAt = 0; mouse_button(atomic_load(&g_key_hwnd), 2, 0); }
}
// Controls show in gameplay. With a game controller connected only GYRO and SENS stay (the phone's gyro still aims, e.g. with the
// phone clipped to the controller); the stick, the other buttons and edit mode are hidden and the left half no longer catches touches.
static void update_controls_visibility(void) {
    RTControlsView *v = (RTControlsView *)g_controls;
    BOOL hide = atomic_load(&g_cursor_vis);
    v.hidden = hide;
    static int keep = -1; if (keep < 0) keep = [NSUserDefaults.standardUserDefaults boolForKey:@"pad_keep_gyro"];   // Settings
    for (RTActionButton *b in v.buttons) b.hidden = g_pad_present && (b.kind != ACT_CUSTOM || !keep);
    v.stick.hidden = g_pad_present;
    v.gear.hidden = g_pad_present || v.editing;
    if (hide || g_pad_present) release_latched();
}
static void build_controls(void) {
    RTControlsView *v = [RTControlsView new];
    v.translatesAutoresizingMaskIntoConstraints = NO; v.hidden = YES;
    { NSUserDefaults *d = NSUserDefaults.standardUserDefaults; if ([d objectForKey:@"ctlAlpha"]) g_ctl_alpha = fmax(0.15, fmin(1.0, [d doubleForKey:@"ctlAlpha"])); }
    v.content = [UIView new]; v.content.alpha = g_ctl_alpha; [v addSubview:v.content];
    v.stick = [[RTStick alloc] initWithFrame:CGRectMake(0, 0, 150, 150)];
    v.stick.userInteractionEnabled = NO; v.stick.alpha = 0.55;   // resting hint; the controls view drives it
    [v.content addSubview:v.stick];
    // mac virtual key codes: Space 49, Left Shift 56, Left Ctrl 59, E 14, C 8, R 15, F 3, G 5, Q 12
    // (Indiana Jones and the Great Circle's PC defaults: Fire LMB, Weapon Mod RMB, Switch Mod F, Jump Space, Dash Shift, Melee E, Chainsaw C,
    // Flame Belch R, Equipment Ctrl, Switch Equipment G, Weapon Wheel Q)
    struct { const char *t; ActKind k; int code, arg; CGFloat size, x, y; } defs[] = {
        {"FIRE", ACT_MOUSE, 1, 0, 104, 95, 95},
        {"MOD", ACT_MOUSE, 2, 0, 66, 60, 215},
        {"JUMP", ACT_KEY, 49, 0, 74, 205, 62},
        {"DASH", ACT_KEY, 56, 0, 66, 300, 62},
        {"MELEE", ACT_KEY, 14, 0, 58, 140, 215},
        {"SAW", ACT_KEY, 8, 0, 58, 175, 150},
        {"BELCH", ACT_KEY, 15, 0, 58, 245, 150},
        {"GRE\nNADE", ACT_KEY, 59, 0, 58, 315, 150},
        {"EQUIP\n\u21BB", ACT_KEY, 5, 0, 52, 385, 150},
        {"MOD\n\u21BB", ACT_KEY, 3, 0, 52, 385, 62},
        {"WHEEL", ACT_KEY, 12, 0, 58, 210, 215},
        {"WPN \u25B2", ACT_WHEEL, 0, 120, 52, 45, 305},
        {"WPN \u25BC", ACT_WHEEL, 0, -120, 52, 45, 365},
        {"SENS\n1.0x", ACT_CUSTOM, 0, 0, 52, 45, 425},
        {"GYRO\noff", ACT_CUSTOM, 1, 0, 52, 45, 485},
    };
    NSMutableArray *bs = [NSMutableArray array], *os = [NSMutableArray array], *ss = [NSMutableArray array];
    for (size_t i = 0; i < sizeof defs / sizeof *defs; i++) {
        RTActionButton *b = action([NSString stringWithUTF8String:defs[i].t], defs[i].k, defs[i].code, defs[i].arg, defs[i].size);
        b.titleLabel.numberOfLines = 2; b.titleLabel.textAlignment = NSTextAlignmentCenter;
        b.titleLabel.font = [UIFont boldSystemFontOfSize:defs[i].size > 80 ? 20 : 11];
        if (defs[i].k == ACT_CUSTOM) {
            if (defs[i].code == 0) {   // SENS: next step
                NSInteger idx = 2; for (NSInteger j = 0; j < 6; j++) if (fabs(kSensSteps[j] - g_sens) < 0.01) idx = j;
                void (^show)(RTActionButton *) = ^(RTActionButton *bb) { [bb setTitle:[NSString stringWithFormat:@"SENS\n%.2gx", g_sens] forState:UIControlStateNormal]; };
                show(b);
                b.tap = ^(RTActionButton *bb) {
                    NSInteger k = 2; for (NSInteger j = 0; j < 6; j++) if (fabs(kSensSteps[j] - g_sens) < 0.01) k = j;
                    g_sens = kSensSteps[(k + 1) % 6]; show(bb);
                    [NSUserDefaults.standardUserDefaults setDouble:g_sens forKey:@"sens"];
                };
                (void)idx;
            } else {                    // GYRO: toggle
                void (^show)(RTActionButton *) = ^(RTActionButton *bb) {
                    [bb setTitle:atomic_load(&g_gyro_on) ? @"GYRO\non" : @"GYRO\noff" forState:UIControlStateNormal];
                    bb.backgroundColor = [UIColor colorWithWhite:1 alpha:atomic_load(&g_gyro_on) ? 0.5 : 0.22];
                };
                show(b);
                b.tap = ^(RTActionButton *bb) {
                    atomic_store(&g_gyro_on, !atomic_load(&g_gyro_on)); show(bb); gyro_sync();
                    [NSUserDefaults.standardUserDefaults setBool:atomic_load(&g_gyro_on) forKey:@"gyro"];
                };
            }
        }
        [v.content addSubview:b]; [bs addObject:b]; [os addObject:[NSValue valueWithCGPoint:CGPointMake(defs[i].x, defs[i].y)]]; [ss addObject:@(defs[i].size)];
    }
    v.buttons = bs; v.defaultOffsets = os; v.offsets = [os mutableCopy]; v.sizes = ss;
    { NSMutableArray *ns = [NSMutableArray array];
      for (size_t i = 0; i < sizeof defs / sizeof *defs; i++) [ns addObject:[NSString stringWithUTF8String:defs[i].t]];
      v.names = ns; }
    { NSUserDefaults *d = NSUserDefaults.standardUserDefaults;   // layout from edit mode, by button name
      if ([d objectForKey:@"ctlOffsets"]) { [d removeObjectForKey:@"ctlOffsets"]; rt_log("[cocoa] controls: old saved layout (by list position) dropped: default spots\n"); }
      NSDictionary *saved = [d dictionaryForKey:@"ctlLayout"];
      for (NSUInteger i = 0; i < os.count; i++) {
          NSArray *xy = saved[v.names[i]];
          if ([xy isKindOfClass:NSArray.class] && xy.count == 2) v.offsets[i] = [NSValue valueWithCGPoint:CGPointMake([xy[0] doubleValue], [xy[1] doubleValue])]; } }
    [v makePanel];
    g_controls = v;
    [g_root.view addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [v.leadingAnchor constraintEqualToAnchor:g_root.view.leadingAnchor], [v.trailingAnchor constraintEqualToAnchor:g_root.view.trailingAnchor],
        [v.topAnchor constraintEqualToAnchor:g_root.view.topAnchor], [v.bottomAnchor constraintEqualToAnchor:g_root.view.bottomAnchor]]];
}


// ---------------- gyro aiming ----------------
// Turning the phone about the world's vertical axis turns the view; tilting it about the screen's horizontal axis
// looks up/down. Rotation rates come from CMDeviceMotion (gravity gives the vertical axis, so it works at any tilt).
static CMMotionManager *g_motion;
static void start_gyro(void) {
    if (!g_motion) g_motion = [CMMotionManager new];
    if (g_motion.deviceMotionActive) return;
    if (!g_motion.deviceMotionAvailable) { rt_log("[cocoa] no gyro\n"); return; }
    rt_log("[cocoa] gyro sensors on\n");
    g_motion.deviceMotionUpdateInterval = 1.0 / 120;
    static double accx, accy, lastT;
    [g_motion startDeviceMotionUpdatesToQueue:[NSOperationQueue new] withHandler:^(CMDeviceMotion *m, NSError *err) {
        if (!m) return;
        double dt = lastT ? m.timestamp - lastT : 0; lastT = m.timestamp;
        if (dt <= 0 || dt > 0.1 || !atomic_load(&g_gyro_on) || atomic_load(&g_cursor_vis)) return;
        uint64_t hwnd = atomic_load(&g_key_hwnd); if (!hwnd) return;
        CMRotationRate r = m.rotationRate; CMAcceleration g = m.gravity;
        { static double px, py, pz; static int cnt; static double gx, gy, gz;   // diagnostics: peak rate per axis every 0.5 s
          if (fabs(r.x) > fabs(px)) px = r.x; if (fabs(r.y) > fabs(py)) py = r.y; if (fabs(r.z) > fabs(pz)) pz = r.z;
          gx += g.x; gy += g.y; gz += g.z;
          if (++cnt >= 60) { rt_log("[gyro] peak rate x %+.2f y %+.2f z %+.2f rad/s | gravity x %+.2f y %+.2f z %+.2f\n", px, py, pz, gx / cnt, gy / cnt, gz / cnt); px = py = pz = gx = gy = gz = 0; cnt = 0; } }
        // Two orthogonal axes from gravity, whatever way the sensors are mounted: yaw about the world's vertical (up = -gravity),
        // pitch about the screen's horizontal axis = up x screen-normal (z), normalized. (On this phone gravity lies along
        // the device's y axis in play, not x: assuming a fixed axis for pitch gave none.)
        double ux = -g.x, uy = -g.y, uz = -g.z;
        double yaw = r.x * ux + r.y * uy + r.z * uz;       // + = turning left
        double rx = uy, ry = -ux, rn = sqrt(rx * rx + ry * ry);   // screen-right in device coordinates
        double pitchUp = rn > 0.3 ? (r.x * rx + r.y * ry) / rn : 0;   // + = looking up
        double pitch = -pitchUp;                           // mouse y grows downward
        double k = 450.0 * g_sens * dt;                            // mouse counts per rad/s
        accx += -yaw * k; accy += pitch * k;
        int dx = (int)accx, dy = (int)accy; accx -= dx; accy -= dy;
        if (dx || dy) mouse_motion(hwnd, dx, dy, clampi(atomic_load(&g_cx) + dx, 0, 4095), clampi(atomic_load(&g_cy) + dy, 0, 4095));
    }];
}

// Battery: the motion sensors (120 updates a second) run only while gyro aiming is on; with GYRO off they are stopped,
// not just ignored. Main thread (launch and the GYRO button).
static void gyro_sync(void) {
    if (atomic_load(&g_gyro_on)) start_gyro();
    else if (g_motion.deviceMotionActive) { [g_motion stopDeviceMotionUpdates]; rt_log("[cocoa] gyro sensors off\n"); }
}

// ProMotion: tell the system this app wants 60-120 Hz. Without a request iOS can settle the display at 30 Hz when
// frames arrive irregularly (a Metal layer alone does not ask for a rate). The link itself does nothing.
@interface RTRateHint : NSObject - (void)tick:(CADisplayLink *)l; @end
double cocoa_dl_interval_ms = 0; int cocoa_dl_count;   // measured display-link period (read by the perf log)
@implementation RTRateHint
- (void)tick:(CADisplayLink *)l {
    // the display's rate follows the frame rate cap (src/render rn_fps_cap: Settings, or 40 when hot): a 60 fps cap runs the
    // panel at 60 Hz instead of 120, which saves power; no cap asks for ProMotion's full 120
    static CFTimeInterval last; CFTimeInterval t = l.timestamp;
    { extern _Atomic int rn_fps_cap; static int applied = -1, ticks, near; static double sum; int cap = rn_fps_cap;
      if (cap != applied) { applied = cap; ticks = 0; near = 0; sum = 0;
          l.preferredFrameRateRange = cap > 0 ? CAFrameRateRangeMake(cap, cap, cap) : CAFrameRateRangeMake(60, 120, 120); }
      // Check the screen took the rate: iOS can run a 40 Hz request at 30 Hz, and then a quarter of the frames the game
      // draws at 40 fps never reach the screen (wasted power, uneven motion). Over ticks 20-140 after the change, almost no
      // interval near 1/cap means the screen runs slower (a main-thread stall only stretches a few intervals).
      else if (cap > 30 && last && ++ticks > 20 && ticks <= 140) {
          double dt = t - last; sum += dt;
          if (fabs(dt - 1.0 / cap) < 0.25 / cap) near++;
          if (ticks == 140 && near < 12) { int hz = (int)(120.0 / sum + 0.5);
              extern void cocoa_ios_fps_screen_denied(int, int); cocoa_ios_fps_screen_denied(cap, hz); } } }
    if (last) { cocoa_dl_interval_ms += (t - last) * 1000; cocoa_dl_count++; }
    last = t;
}
@end
static RTRateHint *g_hint; static CADisplayLink *g_link;
static void request_high_refresh(void) {
    g_hint = [RTRateHint new];
    g_link = [CADisplayLink displayLinkWithTarget:g_hint selector:@selector(tick:)];
    g_link.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
    [g_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

// ---------------- external display ----------------
// iOS gives an external display (cable or AirPlay) its own non-interactive scene. The game views move to a window there;
// the phone keeps the on-screen keys and gameplay controls, and a touch pad under them takes the game view's touches
// (drag to look or move the cursor, tap to select), the whole phone screen standing for the whole picture.
// Without that scene iOS would just mirror the phone. Plugged in mid-game, the picture keeps the resolution the game
// chose for the phone (letterboxed on the monitor) until the next launch, which reports the monitor's own resolution.
static RTView *key_view(void) {
    uint64_t h = atomic_load(&g_key_hwnd);
    for (RTView *v in g_views) if (v.hwnd == h) return v;
    return g_views.lastObject;
}
@interface RTTouchPad : UIView @end
@implementation RTTouchPad
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        self.backgroundColor = UIColor.blackColor; self.multipleTouchEnabled = NO;
        UILabel *l = [UILabel new];
        l.text = @"Playing on the external display\nDrag to look or move the cursor, tap to select";
        l.numberOfLines = 2; l.textAlignment = NSTextAlignmentCenter;
        l.textColor = [UIColor colorWithWhite:1 alpha:0.3]; l.font = [UIFont systemFontOfSize:15];
        l.translatesAutoresizingMaskIntoConstraints = NO; l.userInteractionEnabled = NO;
        [self addSubview:l];
        [NSLayoutConstraint activateConstraints:@[[l.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
                                                  [l.centerYAnchor constraintEqualToAnchor:self.centerYAnchor]]];
    }
    return self;
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [key_view() touchesBegan:ts withEvent:e]; }
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { for (RTView *v in g_views) [v touchesMoved:ts withEvent:e]; }
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { for (RTView *v in g_views) [v touchesEnded:ts withEvent:e]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { for (RTView *v in g_views) [v touchesCancelled:ts withEvent:e]; }
@end
@interface RTExternalViewController : UIViewController @end
@implementation RTExternalViewController
- (void)loadView { UIView *v = [UIView new]; v.backgroundColor = UIColor.blackColor; self.view = v; }
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; relayout_all(); }
@end
// The screen changed while the game runs (display attached or removed): the game's display becomes that screen
// (display_ios_refresh rebuilds its mode list at the new shape) and the game window is resized to the matching mode,
// with WM_SIZE and WM_DISPLAYCHANGE as Windows sends them when the desktop resolution changes. Experimental: the game
// decides whether to follow (it may rebuild its swapchain at the new size, or put its window back).
int display_ios_refresh(int sw, int sh, int shz, int *cw, int *ch);   // display_ios.c
enum { WM_DISPLAYCHANGE = 0x7E };
static void screen_changed(UIScreen *ext) {   // main thread; ext = the external display's screen, nil = back on the phone
    if (!atomic_load(&g_scr_read)) return;   // the game has not built its display yet: it reads the new size itself
    if (ext) use_screen_size(ext);
    else {
        UIScreen *s = UIScreen.mainScreen;
        phone_panel_px(&g_scr_w, &g_scr_h); g_panel_w = g_scr_w; g_panel_h = g_scr_h;
        g_scr_hz = (int)s.maximumFramesPerSecond; if (g_scr_hz < 30) g_scr_hz = 60;
        apply_resolution_share("phone screen");
    }
    int cw = 0, ch = 0;
    if (!display_ios_refresh(g_scr_w, g_scr_h, g_scr_hz, &cw, &ch) || cw < 1 || ch < 1) return;
    RTView *gv = nil;   // the game window: the largest view
    for (RTView *v in g_views) if (!gv || (long)v.gw * v.gh > (long)gv.gw * gv.gh) gv = v;
    if (gv && (gv.gw != cw || gv.gh != ch)) {
        rt_log("[display] resizing game window %llx from %dx%d to %dx%d for the %s\n", (unsigned long long)gv.hwnd,
               gv.gw, gv.gh, cw, ch, ext ? "external display" : "phone screen");
        gv.gw = cw; gv.gh = ch;
        layout_view(gv);
        win_from_cocoa(gv.hwnd, WM_SIZE, 0, pack_pos(cw, ch));
    }
    win_from_cocoa(0, WM_DISPLAYCHANGE, 32, pack_pos(g_scr_w, g_scr_h));
}
// The phone was folded or unfolded while the app runs (its window moved to the other panel): the game's display follows,
// as it does for an external display (screen_changed: a new mode list, WM_SIZE, WM_DISPLAYCHANGE).
static void phone_panel_check(void) {   // main thread
    if (g_host) return;   // the game is on an external display
    int w, h; phone_panel_px(&w, &h);
    if (w == g_panel_w && h == g_panel_h) return;
    rt_log("[screen] phone panel changed: %dx%d -> %dx%d px (folded or unfolded)\n", g_panel_w, g_panel_h, w, h);
    if (!atomic_load(&g_scr_read)) {   // the game hasn't read the screen yet: it reads the new size itself
        g_panel_w = w; g_panel_h = h; g_scr_w = w; g_scr_h = h;
        apply_resolution_share("phone screen");
        return;
    }
    screen_changed(nil);
}
static NSArray<RTView *> *game_views_in(UIView *parent) {   // in back-to-front order
    NSMutableArray *a = [NSMutableArray array];
    for (UIView *s in parent.subviews) if ([s isKindOfClass:[RTView class]]) [a addObject:s];
    return a;
}
void cocoa_ios_external_connect(UIWindowScene *scene) {   // main thread
    if (g_ext_window) return;   // one external display at a time
    (void)cocoa_ios_root().view;
    RTExternalViewController *vc = [RTExternalViewController new];
    g_ext_window = [[UIWindow alloc] initWithWindowScene:scene];
    g_ext_window.rootViewController = vc;
    g_ext_window.hidden = NO;
    NSArray<RTView *> *vs = game_views_in(g_root.view);
    g_host = vc.view;
    g_pad = [[RTTouchPad alloc] initWithFrame:g_root.view.bounds];
    g_pad.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [g_root.view insertSubview:g_pad atIndex:0];
    for (RTView *v in vs) { v.tracking = nil; [g_host addSubview:v]; }
    overlay_front();
    [vc.view setNeedsLayout]; [vc.view layoutIfNeeded]; relayout_all();
    CGSize px = scene.screen.currentMode.size;
    rt_log("[display] external display connected: %.0fx%.0f px, %.0fx%.0f pt; %lu game view(s) moved there\n",
           px.width, px.height, vc.view.bounds.size.width, vc.view.bounds.size.height, (unsigned long)vs.count);
    if (!atomic_load(&g_scr_read)) {   // before the game builds its mode list: give it the monitor's shape
        use_screen_size(scene.screen);
        rt_log("[display] game display set to the external display: %dx%d @ %d Hz\n", g_scr_w, g_scr_h, g_scr_hz);
    } else screen_changed(scene.screen);
    void (^go)(void) = g_ext_wait; g_ext_wait = nil;
    if (go) go();
}
// At launch: a screen that is already mirrored means a display is plugged in. Its scene arrives a moment after the app's,
// later than the game would read the display size, so the game waits for it (at most 3 s) and gets the monitor's shape.
void cocoa_ios_when_display_ready(void (^go)(void)) {   // main thread
    if (g_ext_window || !UIScreen.mainScreen.isCaptured) { go(); return; }
    rt_log("[display] screen mirrored at launch: waiting for the external display before starting the game\n");
    __block int done = 0;
    void (^once)(void) = ^{ if (done++) return; go(); };
    g_ext_wait = once;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (g_ext_wait) { rt_log("[display] no external display scene after 3 s: starting on the phone screen\n"); g_ext_wait = nil; }
        once();
    });
}
void cocoa_ios_external_disconnect(UIWindowScene *scene) {   // main thread
    if (!g_ext_window || g_ext_window.windowScene != scene) return;
    NSArray<RTView *> *vs = game_views_in(g_host);
    NSUInteger i = 0;
    for (RTView *v in vs) { v.tracking = nil; [g_root.view insertSubview:v atIndex:i++]; }   // below the controls
    [g_pad removeFromSuperview]; g_pad = nil;
    g_host = nil;
    g_ext_window.hidden = YES; g_ext_window = nil;
    overlay_front(); relayout_all();
    rt_log("[display] external display disconnected: %lu game view(s) back on the phone\n", (unsigned long)vs.count);
    screen_changed(nil);
}


// Memory readout at the top of the screen (Settings app > Indiana Jones and the Great Circle > "Show memory usage", default on): what iOS counts against the
// app's limit, and how much is left before iOS kills it. Updated every second.
static void show_memory_readout(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    UILabel *l = [UILabel new];
    g_mem_label = l;
    l.hidden = [d objectForKey:@"show_memory"] && ![d boolForKey:@"show_memory"];   // MEM button / Settings
    l.translatesAutoresizingMaskIntoConstraints = NO; l.userInteractionEnabled = NO;
    l.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55]; l.textAlignment = NSTextAlignmentCenter;
    l.layer.zPosition = 1000;   // above the game windows, which are added later
    [g_root.view addSubview:l];
    [NSLayoutConstraint activateConstraints:@[
        [l.topAnchor constraintEqualToAnchor:g_root.view.topAnchor constant:4],
        [l.centerXAnchor constraintEqualToAnchor:g_root.view.centerXAnchor]]];
    void (^update)(NSTimer *) = ^(NSTimer *t) {
        task_vm_info_data_t vi; mach_msg_type_number_t c = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &c) != KERN_SUCCESS) return;
        double used = vi.phys_footprint / 1048576.0, left = os_proc_available_memory() / 1048576.0;
        extern _Atomic uint64_t rn_capture_presents;   // src/render/rn_frame.m: frames presented, so the frame rate over the last second
        static uint64_t last_n; static double last_t; uint64_t n = rn_capture_presents; double now = CACurrentMediaTime();
        double fps = last_t > 0 && now > last_t ? (n - last_n) / (now - last_t) : 0; last_n = n; last_t = now;
        l.text = [NSString stringWithFormat:@"  FPS %.0f   MEM %.0f MB   FREE %.0f MB  ", fps, used, left];
        l.textColor = UIColor.whiteColor;   // (colour is for heat only: the background and the MEM button, below)
        // Heat: iOS's thermal state. At serious the frame rate is held to 30, at critical to 24 (boot_ios.m), so the readout
        // turns orange or red, and so does the MEM button's outline, which shows even with the readout off.
        NSProcessInfoThermalState th = NSProcessInfo.processInfo.thermalState;
        static NSString *const heat[] = { @"cool", @"warm", @"HOT", @"CRITICAL" };
        l.text = [l.text stringByAppendingFormat:@" HEAT %@  ", heat[th <= 3 ? th : 3]];
        UIColor *hc = th >= NSProcessInfoThermalStateCritical ? UIColor.systemRedColor
                    : th >= NSProcessInfoThermalStateSerious ? UIColor.systemOrangeColor : nil;
        l.backgroundColor = hc ? [hc colorWithAlphaComponent:0.6] : [UIColor colorWithWhite:0 alpha:0.55];
        if (g_mem_btn) {
            g_mem_btn.layer.borderColor = (hc ?: [UIColor colorWithWhite:1 alpha:0.35]).CGColor;
            g_mem_btn.layer.borderWidth = hc ? 2.5 : 1;
            [g_mem_btn setTitleColor:hc ?: UIColor.whiteColor forState:UIControlStateNormal];
        }
        static NSInteger said = -1;
        if (th != said) { if (said >= 0) rt_log("[cocoa] heat: %s\n", heat[th <= 3 ? th : 3].UTF8String); said = th; }
    };
    update(nil);
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:update];
}

// ---- How the last run ended. A game closed by iOS while suspended leaves nothing in its log, and not every such close
// writes a JetsamEvent, so: a breadcrumb file updated at each lifecycle change (read back at the next launch), and the
// exit counts iOS itself keeps for the app (MetricKit, delivered about once a day: memory, watchdog, locked file, ...).
static NSString *crumb_path(void) {
    NSString *c = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return [c stringByAppendingPathComponent:@"last_run_state.txt"];
}
static void crumb(const char *state) {
    task_vm_info_data_t vi; mach_msg_type_number_t c = TASK_VM_INFO_COUNT;
    double used = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &c) == KERN_SUCCESS ? vi.phys_footprint / 1048576.0 : -1;
    NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"HH:mm:ss";
    NSString *t = [NSString stringWithFormat:@"%s since %@ (footprint %.0f MB, free %.0f MB)", state, [f stringFromDate:NSDate.date],
                   used, os_proc_available_memory() / 1048576.0];
    [t writeToFile:crumb_path() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    if (strcmp(state, "running")) rt_log("[app] %s\n", t.UTF8String);
}
static void log_exit_data(MXAppExitMetric *m, const char *when) {
    MXBackgroundExitData *b = m.backgroundExitData; MXForegroundExitData *fg = m.foregroundExitData;
    rt_log("[app] iOS exit counts (%s): background: normal %lu, memory limit %lu, memory pressure %lu, watchdog %lu, CPU limit %lu, "
           "locked file %lu, background task timeout %lu, crash %lu, abnormal %lu, illegal instruction %lu | foreground: normal %lu, "
           "memory limit %lu, watchdog %lu, crash %lu, abnormal %lu\n", when,
           (unsigned long)b.cumulativeNormalAppExitCount, (unsigned long)b.cumulativeMemoryResourceLimitExitCount,
           (unsigned long)b.cumulativeMemoryPressureExitCount, (unsigned long)b.cumulativeAppWatchdogExitCount,
           (unsigned long)b.cumulativeCPUResourceLimitExitCount, (unsigned long)b.cumulativeSuspendedWithLockedFileExitCount,
           (unsigned long)b.cumulativeBackgroundTaskAssertionTimeoutExitCount, (unsigned long)b.cumulativeBadAccessExitCount,
           (unsigned long)b.cumulativeAbnormalExitCount, (unsigned long)b.cumulativeIllegalInstructionExitCount,
           (unsigned long)fg.cumulativeNormalAppExitCount, (unsigned long)fg.cumulativeMemoryResourceLimitExitCount,
           (unsigned long)fg.cumulativeAppWatchdogExitCount, (unsigned long)fg.cumulativeBadAccessExitCount,
           (unsigned long)fg.cumulativeAbnormalExitCount);
}
@interface RTMetrics : NSObject <MXMetricManagerSubscriber> @end
@implementation RTMetrics
- (void)didReceiveMetricPayloads:(NSArray<MXMetricPayload *> *)payloads {
    for (MXMetricPayload *p in payloads) if (p.applicationExitMetrics) log_exit_data(p.applicationExitMetrics, "new report");
}
@end
static void crumb_atexit(void) { crumb("exited by the game"); }
static void exit_reasons_start(void) {
    atexit(crumb_atexit);
    NSString *prev = [NSString stringWithContentsOfFile:crumb_path() encoding:NSUTF8StringEncoding error:nil];
    rt_log("[app] previous run: %s\n", prev ? ([prev hasPrefix:@"running"] ? [@"ended while in the foreground or crashed: " stringByAppendingString:prev].UTF8String
                                               : [@"ended while " stringByAppendingString:prev].UTF8String) : "no record");
    crumb("running");
    static RTMetrics *m; m = [RTMetrics new];
    [MXMetricManager.sharedManager addSubscriber:m];
    for (MXMetricPayload *p in MXMetricManager.sharedManager.pastPayloads) if (p.applicationExitMetrics) log_exit_data(p.applicationExitMetrics, "earlier report");
}

// ---- Where the paused game's memory went (logged on entering the background and on return): footprint is what iOS charges
// the app; resident is what is in RAM now; compressed is held by the memory compressor (in RAM, or written out to storage
// when iOS "freezes" the app); pageins since the background are pages read back, from storage for a frozen app.
typedef struct { double foot, resident, compressed; int64_t pageins, faults; } MemSnap;
void rt_ios_vm_census(const char *why);   // ios/runtime/vmcensus_ios.inc (in kernel32.c)
static MemSnap mem_snap(void) {
    MemSnap m = { -1, -1, -1, 0, 0 };
    task_vm_info_data_t vi; mach_msg_type_number_t c = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &c) == KERN_SUCCESS) {
        m.foot = vi.phys_footprint / 1048576.0; m.resident = vi.resident_size / 1048576.0; m.compressed = vi.compressed / 1048576.0;
    }
    task_events_info_data_t ev; mach_msg_type_number_t ce = TASK_EVENTS_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_EVENTS_INFO, (task_info_t)&ev, &ce) == KERN_SUCCESS) { m.pageins = ev.pageins; m.faults = ev.faults; }
    return m;
}
static MemSnap g_bg_snap; static double g_fg_t;
static void mem_log(const char *when, MemSnap now) {
    double back = (now.pageins - g_bg_snap.pageins) * (double)vm_page_size / 1048576.0;
    rt_log("[app] %s: footprint %.0f MB, in RAM %.0f MB, compressed %.0f MB, read back since the background %.0f MB (%lld page-ins, %lld faults)\n",
           when, now.foot, now.resident, now.compressed, back, (long long)(now.pageins - g_bg_snap.pageins), (long long)(now.faults - g_bg_snap.faults));
}
static void resume_watch(void) {   // (no frame counter here: the renderer logs the resume stall itself, as "[rn] hitch")
    g_fg_t = CACurrentMediaTime();
    mem_log("resumed (at once)", mem_snap());
    for (double s = 1; s <= 10; s += s < 3 ? 2 : 7) {
        double when = s;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            char w[64]; snprintf(w, sizeof w, "resumed + %.0f s", when); mem_log(w, mem_snap()); });
    }
}
// The background shrink (src/render/rn_image_native.m): 0.3 s after the app goes to the background (GPU work in
// flight has finished by then), the render targets' heaps are made purgeable and malloc gives its free pages back;
// iOS's limit for a background app is about 6 GB, and the game was over it. Undone before GPU work restarts.
#include <malloc/malloc.h>
uint64_t rn_own_heaps_purgeable(bool vol, uint32_t *count, uint32_t *emptied);
static bool g_shrunk;
// Settings > "Save GPU memory when switching apps" (src/render/rn_swapout.m; on unless turned off in this build): GPU
// work stops as the app goes inactive and the engine's GPU memory is copied to a file; in the background it is given
// back, and copied in again before GPU work restarts
void rn_swap_save(void); uint64_t rn_swap_empty(void); void rn_swap_restore(void);
static bool swap_on(void) { static int on = -1; if (on < 0) { NSUserDefaults *d = NSUserDefaults.standardUserDefaults; on = [d objectForKey:@"gpu_swap"] ? [d boolForKey:@"gpu_swap"] : 1; rt_log("[app] save GPU memory when switching apps: %s\n", on ? "on" : "off"); } return on; }
static dispatch_semaphore_t g_swap_done; static _Atomic int g_swap_running;
static void swap_start(void) {
    if (!swap_on() || atomic_exchange(&g_swap_running, 1)) return;
    if (!g_swap_done) g_swap_done = dispatch_semaphore_create(0);
    rt_ios_gpu_pause(1);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ rn_swap_save(); dispatch_semaphore_signal(g_swap_done); });
}
static void bg_shrink(void) {
    if (g_shrunk || UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) return;
    MemSnap a = mem_snap();
    if (atomic_load(&g_swap_running)) {   // the save first (it stops at the first copy the background refuses)
        if (dispatch_semaphore_wait(g_swap_done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) rt_log("[app] GPU memory save still running after 3 s\n");
        else { atomic_store(&g_swap_running, 0); rn_swap_empty(); }
    }
    uint32_t n = 0; uint64_t heaps = rn_own_heaps_purgeable(true, &n, NULL);
    size_t freed = malloc_zone_pressure_relief(NULL, 0);
    g_shrunk = true;
    MemSnap b = mem_snap();
    rt_log("[app] background shrink: %u render target heaps (%.0f MB) emptied, malloc gave back %.0f MB; footprint %.0f -> %.0f MB\n",
           n, heaps / 1048576.0, freed / 1048576.0, a.foot, b.foot);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{   // iOS may count it later
        if (g_shrunk) rt_log("[app] background shrink, 2 s later: footprint %.0f MB\n", mem_snap().foot); });
}
static void bg_restore(void) {
    if (!g_shrunk) return;
    g_shrunk = false;
    uint32_t n = 0, gone = 0; rn_own_heaps_purgeable(false, &n, &gone);
    rt_log("[app] background shrink undone: %u render target heaps back (%u had been taken by iOS: redrawn)\n", n, gone);
}
uint64_t rn_swap_pending(void);
// The memory given back in the background is taken again only once iOS allows it: coming back, the app is held to the
// background limit (about 6 GB) for a moment after "foreground", and copying 2.4 GB back then got it closed (IPA 39).
// Until there is room, GPU work stays paused and this tries again every 200 ms (for 20 s at most, then it goes ahead).
static void gpu_resume(void) {
    if (atomic_load(&g_swap_running)) { dispatch_semaphore_wait(g_swap_done, DISPATCH_TIME_FOREVER); atomic_store(&g_swap_running, 0); }
    uint64_t need = rn_swap_pending();
    if (need && UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;   // (back in the background meanwhile)
    if (need) {
        static double since; static bool retry;
        double now = CACurrentMediaTime(); if (!since) since = now;
        uint64_t room = os_proc_available_memory();
        if (room < need + (512ull << 20) && now - since < 20) {
            static int said; if (said++ % 10 == 0) rt_log("[app] GPU memory: %.0f MB to copy back, %.0f MB of room: waiting\n", need / 1048576.0, room / 1048576.0);
            if (!retry) { retry = true; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_main_queue(), ^{ retry = false; gpu_resume(); }); }
            return;
        }
        rt_log("[app] GPU memory: %.0f MB to copy back, %.0f MB of room after %.1f s: copying\n", need / 1048576.0, room / 1048576.0, now - since);
        since = 0;
    }
    bg_restore();
    rn_swap_restore();
    rt_ios_gpu_pause(0);
}
// Main thread, at launch: input devices, app activation.
void gamepad_start(void);
void cocoa_ios_start(void) {
    cocoa_ios_screen_init();
    build_overlay();
    overlay_autohide_start();
    request_high_refresh();
    { NSUserDefaults *d = NSUserDefaults.standardUserDefaults; if ([d objectForKey:@"sens"]) g_sens = [d doubleForKey:@"sens"]; atomic_store(&g_gyro_on, [d boolForKey:@"gyro"]); }
    build_controls();
    show_memory_readout();
    gyro_sync();
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    if (GCKeyboard.coalescedKeyboard) attach_keyboard(GCKeyboard.coalescedKeyboard);
    [nc addObserverForName:GCKeyboardDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { attach_keyboard(n.object); }];
    for (GCMouse *m in GCMouse.mice) attach_mouse(m);
    [nc addObserverForName:GCMouseDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { attach_mouse(n.object); }];
    // App lifecycle. The DOOM port paused GPU work whenever the app went inactive and resumed when it became active again; a
    // controller connecting (or Control Center, a notification banner) can make the app inactive briefly, and when the matching
    // "active" never came the game froze for good. Here GPU work stops only in the background, where iOS forbids it, and comes back
    // on any of the foreground / active notifications; a 1 s check also resumes it if the app is in the foreground while paused.
    // Inactive alone (still on screen) keeps rendering; the game is told through WM_ACTIVATEAPP as before.
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        rt_log("[app] active\n"); gpu_resume(); win_from_cocoa(0, WM_ACTIVATEAPP, 1, 0); }];
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        rt_log("[app] inactive\n"); release_latched(); win_from_cocoa(0, WM_ACTIVATEAPP, 0, 0); swap_start(); }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        rt_log("[app] background\n"); crumb("in the background"); g_bg_snap = mem_snap(); mem_log("entering the background", g_bg_snap); rt_ios_vm_census("entering the background"); rt_ios_gpu_pause(1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, swap_on() ? 0 : NSEC_PER_SEC * 3 / 10), dispatch_get_main_queue(), ^{ bg_shrink(); }); }];   // (with the save, the GPU is idle already)
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        rt_log("[app] foreground\n"); crumb("running"); gpu_resume(); resume_watch(); }];
    [nc addObserverForName:UIApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification *n) { rt_log("[app] will terminate\n"); crumb("terminated by iOS (will terminate)"); }];
    exit_reasons_start();
    [nc addObserverForName:UISceneDidActivateNotification object:nil queue:nil usingBlock:^(NSNotification *n) { gpu_resume(); }];
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
        UIApplicationState st = UIApplication.sharedApplication.applicationState;
        if (rt_ios_gpu_paused() && st != UIApplicationStateBackground && !(swap_on() && st == UIApplicationStateInactive)) {
            rt_log("[app] GPU work was paused while the app is on screen: resuming\n");
            gpu_resume();
        }
    }];
    // a controller connected or removed while the game runs: the device notification Windows sends (devnotify_ios.c),
    // a moment later so gamepad.m has given it its XInput slot first
    void devnotify_ios_device(int arrival);
    [nc addObserverForName:GCControllerDidConnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        pads_changed(); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_main_queue(), ^{ devnotify_ios_device(1); }); }];
    [nc addObserverForName:GCControllerDidDisconnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        pads_changed(); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_main_queue(), ^{ devnotify_ios_device(0); }); }];
    pads_changed();
    gamepad_start();
    {
        static NSHashTable *seen; seen = [NSHashTable weakObjectsHashTable];
        for (GCController *gc in GCController.controllers) [seen addObject:gc];
        void (^log_dev)(const char *, NSString *, NSString *) = ^(const char *kind, NSString *vendor, NSString *cat) {
            rt_log("[gamepad] iOS sees %s: %s (%s)\n", kind, vendor.UTF8String ?: "?", cat.UTF8String ?: "?"); };
        for (GCController *gc in GCController.controllers) log_dev(gc.extendedGamepad ? "controller" : "controller without a gamepad profile", gc.vendorName, gc.productCategory);
        [nc addObserverForName:GCKeyboardDidConnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            GCKeyboard *k = n.object; log_dev("keyboard", k.vendorName, k.productCategory); }];
        [nc addObserverForName:GCMouseDidConnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            GCMouse *m = n.object; log_dev("mouse", m.vendorName, m.productCategory); }];
        [nc addObserverForName:GCControllerDidConnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            GCController *gc = n.object; if (![seen containsObject:gc]) { [seen addObject:gc];
                log_dev(gc.extendedGamepad ? "controller" : "controller without a gamepad profile", gc.vendorName, gc.productCategory); } }];
        // a controller iOS lists without having sent its connect notice: sent here, so gamepad.m gives it a slot the
        // same way as one connected at launch (and the game is told, as above)
        // what the controller sends (GameController's own view, before XInput): the first press of each button, sticks
        // when they move, at most a line a second
        void (^watch)(GCController *) = ^(GCController *gc) {
            static NSHashTable *watched; if (!watched) watched = [NSHashTable weakObjectsHashTable];
            if (!gc.extendedGamepad || [watched containsObject:gc]) return;
            [watched addObject:gc];
            __weak GCController *wgc = gc;
            gc.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *g, GCControllerElement *e) {
                static double last; double now = CFAbsoluteTimeGetCurrent();
                if (now - last < 1) return; last = now;
                rt_log("[gamepad] input from %s: %s (A %d B %d X %d Y %d, left stick %.2f %.2f, right %.2f %.2f)\n",
                       wgc.vendorName.UTF8String ?: "?", e.localizedName.UTF8String ?: "?", g.buttonA.pressed, g.buttonB.pressed,
                       g.buttonX.pressed, g.buttonY.pressed, g.leftThumbstick.xAxis.value, g.leftThumbstick.yAxis.value,
                       g.rightThumbstick.xAxis.value, g.rightThumbstick.yAxis.value);
            };
            rt_log("[gamepad] watching %s's input\n", gc.vendorName.UTF8String ?: "?");
        };
        for (GCController *gc in GCController.controllers) watch(gc);
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
            int gamepad_has(GCController *gc);   // gamepad.m: the controller has an XInput slot
            for (GCController *gc in GCController.controllers) {
                watch(gc);
                if (gc.extendedGamepad && !gamepad_has(gc)) {
                    rt_log("[gamepad] %s has no XInput slot: connecting it again\n", gc.vendorName.UTF8String ?: "?");
                    [seen addObject:gc];
                    [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:gc];
                    continue;
                }
                if ([seen containsObject:gc]) continue;
                [seen addObject:gc];
                log_dev(gc.extendedGamepad ? "controller (found by the 1 s check)" : "controller without a gamepad profile (1 s check)", gc.vendorName, gc.productCategory);
                [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:gc];
            }
        }];
    }
}
