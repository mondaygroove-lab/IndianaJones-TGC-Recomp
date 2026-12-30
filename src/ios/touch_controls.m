// The on-screen controls, in place of the framework's host/ios/touch_controls.m (Makefile, PLATFORM=ios), which shows
// Apple's own set. Modelled on DOOM Eternal's iPhone controls: the left half of the screen is a stick that appears under
// the thumb, the empty part of the right half looks around, and every Xbox button is there under the letter the game's
// prompts use. Holding LT or RT and dragging the same finger looks too. The gear moves the buttons and sets how strongly
// they show. The mouse button beside it hands the empty parts of the screen to the game's mouse instead (a tap is a
// click), for menus, until it is pressed again. The keyboard button shows two rows from the DOOM and Wolfenstein ports:
// the keys menus need, and GYRO, SENS, RENDER, SCREEN, FX, FPS, COOL and MEM. The controls hide while a real controller is connected;
// the keyboard button and its rows stay.
#import <CoreMotion/CoreMotion.h>
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#include <mach/mach.h>
#include <os/proc.h>
#include "host/ios/app.h"
#include "host/window.h"
#include "touch_pad.h"
#include "screen_sizes.h"
#include "cooling.h"
#include "adventure_look.h"
static UIColor *look_color(double r, double g, double b) { return [UIColor colorWithRed:r green:g blue:b alpha:1]; }
#define CREAM look_color(LOOK_CREAM)
#define INK look_color(LOOK_INK)
static UIFont *look_font(CGFloat pt) { return [UIFont fontWithName:@LOOK_FONT size:pt] ?: [UIFont boldSystemFontOfSize:pt]; }
static UIImage *look_image(CGSize z, void (^draw)(CGContextRef)) {
    return [[[[UIGraphicsImageRenderer alloc] initWithSize:z] imageWithActions:^(UIGraphicsImageRendererContext *c) { draw(c.CGContext); }] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}
static UIImage *coin_image(BOOL down) {   // (one size for every button, scaled by the GPU)
    static UIImage *im[2]; if (!im[down]) im[down] = look_image(CGSizeMake(80, 80), ^(CGContextRef c) { look_coin(c, 80, down); });
    return im[down];
}
static UIImage *tag_image(BOOL on) {
    static UIImage *im[2];
    if (!im[on]) im[on] = [look_image(CGSizeMake(40, 38), ^(CGContextRef c) { look_tag(c, 40, 38, on); }) resizableImageWithCapInsets:UIEdgeInsetsMake(12, 12, 12, 12) resizingMode:UIImageResizingModeStretch];
    return im[on];
}

enum { XB_UP = 1, XB_DOWN = 2, XB_LEFT = 4, XB_RIGHT = 8, XB_MENU = 0x10, XB_VIEW = 0x20, XB_L3 = 0x40, XB_R3 = 0x80,
       XB_LB = 0x100, XB_RB = 0x200, XB_A = 0x1000, XB_B = 0x2000, XB_X = 0x4000, XB_Y = 0x8000, LT = 1 << 16, RT = 1 << 17 };
// Centres in points from the bottom corner on the button's side, inside the safe area, for an 874 x 402 screen (scaled)
static const struct { const char *name; int code; bool right; CGFloat x, y, size; } kButtons[] = {
    { "A", XB_A, true, 100, 45, 58 },     { "B", XB_B, true, 40, 100, 58 },   { "X", XB_X, true, 160, 100, 58 }, { "Y", XB_Y, true, 100, 155, 58 },
    { "RT", RT, true, 40, 225, 68 },      { "RB", XB_RB, true, 116, 222, 54 }, { "R3", XB_R3, true, 226, 45, 44 },
    { "LT", LT, false, 40, 225, 68 },     { "LB", XB_LB, false, 116, 222, 54 }, { "L3", XB_L3, false, 178, 168, 44 },
    { "\u25B2", XB_UP, false, 240, 116, 42 }, { "\u25BC", XB_DOWN, false, 240, 36, 42 },
    { "\u25C0", XB_LEFT, false, 200, 76, 42 }, { "\u25B6", XB_RIGHT, false, 280, 76, 42 },
    { "VIEW", XB_VIEW, false, 330, -26, 44 }, { "MENU", XB_MENU, true, 330, -26, 44 },   // (y below 0: from the top edge, beside the gear)
};
#define NBUTTONS ((int)(sizeof kButtons / sizeof *kButtons))
#define STICK 130.0
#define LOOK_REACH (70.0 / sens)   // points of drag for the look stick's full deflection
static double sens = 1; static _Atomic int gyro;

// A key for the game: through the front game window's own keyboard path (host/ios/window.m)
@protocol KeyWindow - (void)report:(HostKey)key; @end
static void send_key(int mac, uint16_t ch, BOOL down) {
    UIView *front = nil;
    for (UIView *v in host_ios_root_controller().view.subviews) if ([v isKindOfClass:NSClassFromString(@"HostView")] && !v.hidden) front = v;
    if (![front respondsToSelector:@selector(report:)]) return;
    HostKey k = { .keycode = (uint16_t)mac, .down = down, .text = &ch, .text_unmodified = &ch, .text_length = ch != 0, .text_unmodified_length = ch != 0 };
    [(id<KeyWindow>)front report:k];
}

// Turning the phone looks around. The turn is taken about the world's vertical and the tilt about the screen's horizontal,
// found from gravity, so it doesn't matter how the phone is held or which way up it is. The sensors run only while it is on.
static CMMotionManager *motion;
static void gyro_sync(void) {
    if (!gyro || !touch_pad.on) { [motion stopDeviceMotionUpdates]; touch_pad.gx = 0; touch_pad.gy = 0; return; }
    if (!motion) motion = [CMMotionManager new];
    if (motion.deviceMotionActive || !motion.deviceMotionAvailable) return;
    motion.deviceMotionUpdateInterval = 1.0 / 60;
    [motion startDeviceMotionUpdatesToQueue:[NSOperationQueue new] withHandler:^(CMDeviceMotion *m, NSError *e) {
        if (!m || !gyro) { touch_pad.gx = 0; touch_pad.gy = 0; return; }
        CMRotationRate r = m.rotationRate; CMAcceleration g = m.gravity;
        double left = -(r.x * g.x + r.y * g.y + r.z * g.z), n = hypot(g.x, g.y), up = n > 0.3 ? (r.y * g.x - r.x * g.y) / n : 0;
        if (hypot(left, up) < 0.02) left = up = 0;   // (a hand held still)
        touch_pad.gx = (float)fmax(-1, fmin(1, -left / 3 * sens)); touch_pad.gy = (float)fmax(-1, fmin(1, up / 3 * sens));
    }];
}

@interface KeyButton : UIButton
@property int mac; @property uint16_t ch; @property BOOL isDown;
@end
@implementation KeyButton
- (void)press { if (!self.isDown) { self.isDown = YES; send_key(self.mac, self.ch, YES); } }
- (void)release_ { if (self.isDown) { self.isDown = NO; send_key(self.mac, self.ch, NO); } }
@end

// The game ignores a stick near its centre: past a small dead zone of ours the stick starts just outside the game's.
static void set_stick(_Atomic float *x, _Atomic float *y, double dx, double dy, double reach) {
    double len = hypot(dx, dy), r = fmin(1, len / reach), out = r > 0.08 ? 0.27 + 0.73 * fmin(1, (r - 0.08) / 0.84) : 0;
    *x = len > 0 ? (float)(dx / len * out) : 0;
    *y = len > 0 ? (float)(-dy / len * out) : 0;
}

@interface PadButton : UIView
@property int code; @property(strong) UILabel *label; @property(strong) UITouch *held; @property CGPoint from;
@end
@implementation PadButton
- (void)show:(BOOL)down { self.layer.contents = (__bridge id)coin_image(down).CGImage; self.label.textColor = down ? INK : CREAM; }
- (void)press:(BOOL)down {
    if (self.code == LT) touch_pad.lt = down ? 255 : 0;
    else if (self.code == RT) touch_pad.rt = down ? 255 : 0;
    else if (down) atomic_fetch_or(&touch_pad.buttons, (uint32_t)self.code);
    else atomic_fetch_and(&touch_pad.buttons, ~(uint32_t)self.code);
    [self show:down];
}
- (void)letGo {
    if (!self.held) return;
    self.held = nil; [self press:NO];
    if (self.code == LT || self.code == RT) { touch_pad.rx = 0; touch_pad.ry = 0; }
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.held) return;
    self.held = ts.anyObject; self.from = [self.held locationInView:self.superview]; [self press:YES];
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (!self.held || ![ts containsObject:self.held] || !(self.code == LT || self.code == RT)) return;
    CGPoint p = [self.held locationInView:self.superview];
    set_stick(&touch_pad.rx, &touch_pad.ry, p.x - self.from.x, p.y - self.from.y, LOOK_REACH);
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { if (self.held && [ts containsObject:self.held]) [self letGo]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self touchesEnded:ts withEvent:e]; }
@end

@interface PadView : UIView
@property(strong) UIView *content, *base, *knob, *panel; @property(strong) UIButton *gear, *mouse; @property(nonatomic) BOOL pointer;   // pointer: the mouse button is on
@property(strong) UISlider *slider; @property(strong) UIButton *keys; @property(strong) UIStackView *rows; @property(strong) UILabel *mem;
@property(nonatomic) BOOL quiet; @property CGSize was;   // quiet: a real controller is connected
@property(strong) NSArray<UIButton *> *options; @property uint32_t screenNow; @property(strong) UILabel *hint; @property NSInteger hintTurn, screenTurn;
@property(strong) NSArray<PadButton *> *buttons; @property(strong) NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *moved;
@property(strong) UITouch *move, *look; @property CGPoint moveFrom, lookFrom, grab; @property(nonatomic) BOOL editing; @property(weak) PadButton *drag;
@end
@implementation PadView
- (instancetype)initWithFrame:(CGRect)f {
    if (!(self = [super initWithFrame:f])) return nil;
    self.multipleTouchEnabled = YES;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    self.moved = [([d dictionaryForKey:@"padLayout"] ?: @{}) mutableCopy];
    double alpha = [d objectForKey:@"padAlpha"] ? fmax(0.15, fmin(1, [d doubleForKey:@"padAlpha"])) : 0.8;
    self.content = [UIView new]; self.content.alpha = alpha; [self addSubview:self.content];
    self.content.multipleTouchEnabled = YES;
    self.base = [UIView new]; self.base.userInteractionEnabled = NO; self.base.layer.contents = (__bridge id)look_image(CGSizeMake(182, 182), ^(CGContextRef c) { look_compass(c, 182); }).CGImage;
    self.knob = [UIView new]; self.knob.userInteractionEnabled = NO; self.knob.layer.contents = (__bridge id)look_image(CGSizeMake(80, 80), ^(CGContextRef c) { look_hat(c, 80); }).CGImage;
    [self.content addSubview:self.base]; [self.content addSubview:self.knob];
    NSMutableArray *all = [NSMutableArray array];
    for (int i = 0; i < NBUTTONS; i++) {
        PadButton *b = [PadButton new]; b.code = kButtons[i].code;
        b.label = [UILabel new]; b.label.text = @(kButtons[i].name); b.label.textAlignment = NSTextAlignmentCenter; [b show:NO];
        [b addSubview:b.label]; [self.content addSubview:b]; [all addObject:b];
    }
    self.buttons = all;
    self.gear = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.gear setImage:[UIImage systemImageNamed:@"gearshape.fill"] forState:UIControlStateNormal];
    self.gear.tintColor = CREAM; self.gear.alpha = 0.8; [self.gear setBackgroundImage:coin_image(NO) forState:UIControlStateNormal]; self.gear.bounds = CGRectMake(0, 0, 44, 44);
    [self.gear addTarget:self action:@selector(edit) forControlEvents:UIControlEventTouchUpInside]; [self addSubview:self.gear];
    self.mouse = [UIButton buttonWithType:UIButtonTypeSystem];
    self.mouse.bounds = CGRectMake(0, 0, 44, 44); self.mouse.layer.cornerRadius = 22; self.mouse.accessibilityLabel = @"Mouse";
    [self.mouse addTarget:self action:@selector(togglePointer) forControlEvents:UIControlEventTouchUpInside]; [self addSubview:self.mouse];
    self.pointer = [d boolForKey:@"padMouse"];
    [self makeRows];
    [self makePanel:alpha];
    return self;
}
static UIButton *row_button(UIButton *b, NSString *title) {
    [b setTitle:title forState:UIControlStateNormal]; [b setTitleColor:INK forState:UIControlStateNormal];
    b.titleLabel.font = look_font(14); [b setBackgroundImage:tag_image(NO) forState:UIControlStateNormal];
    return b;
}
- (void)makeRows {
    static const struct { const char *label; int mac; uint16_t ch; } keys[] = {
        {"Esc", 53, 0x1B}, {"Enter", 36, '\r'}, {"Space", 49, ' '}, {"Tab", 48, '\t'}, {"\u25C0", 123, 0}, {"\u25B2", 126, 0},
        {"\u25BC", 125, 0}, {"\u25B6", 124, 0}, {"E", 14, 'e'}, {"Y", 16, 'y'}, {"N", 45, 'n'} };
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    double s = [d doubleForKey:@"sens"]; sens = s >= 0.5 && s <= 3 ? s : 1;
    gyro = [d boolForKey:@"gyro"];
    NSInteger r = [d integerForKey:@"renderPct"]; ind_render_pct = r >= 50 && r <= 100 ? (int)r : 0;
    NSInteger f = [d integerForKey:@"fpsCap"]; ind_fps_cap = f == 30 || f == 40 || f == 60 ? (int)f : 0;
    { NSInteger k = [d integerForKey:@"shadowSteps"]; ind_shadows = k == 1 || k == 2 ? (int)k : 0; }   // (3 was IPA 49's "off")
    ind_rays_on = [d boolForKey:@"rays"]; ind_fx_on = [d boolForKey:@"metalfx"]; ind_cool_on = [d objectForKey:@"cool"] ? [d boolForKey:@"cool"] : 1; [self findScreens];
    self.keys = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.keys setImage:[UIImage systemImageNamed:@"keyboard"] forState:UIControlStateNormal]; self.keys.accessibilityLabel = @"Keys and options";
    self.keys.tintColor = CREAM; self.keys.alpha = 0.8; [self.keys setBackgroundImage:coin_image(NO) forState:UIControlStateNormal]; self.keys.bounds = CGRectMake(0, 0, 44, 44);
    [self.keys addTarget:self action:@selector(toggleRows) forControlEvents:UIControlEventTouchUpInside]; [self addSubview:self.keys];
    UIStackView *top = [UIStackView new], *low = [UIStackView new];   // keys, options
    for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) {
        KeyButton *b = (KeyButton *)row_button([KeyButton buttonWithType:UIButtonTypeSystem], @(keys[i].label)); b.mac = keys[i].mac; b.ch = keys[i].ch;
        [b addTarget:b action:@selector(press) forControlEvents:UIControlEventTouchDown];
        [b addTarget:b action:@selector(release_) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [b.widthAnchor constraintGreaterThanOrEqualToConstant:48].active = YES; [top addArrangedSubview:b];
    }
    NSMutableArray *all = [NSMutableArray array];
    for (NSInteger i = 0; i < 11; i++) {
        UIButton *b = row_button([UIButton buttonWithType:UIButtonTypeSystem], @""); b.tag = i;
        [b addTarget:self action:@selector(option:) forControlEvents:UIControlEventTouchUpInside];
        [b.widthAnchor constraintGreaterThanOrEqualToConstant:i == 3 ? 166 : i == 2 ? 158 : i == 8 ? 124 : i == 6 ? 92 : i == 9 ? 104 : i == 10 ? 124 : 84].active = YES; [all addObject:b];
    }
    for (UIButton *b in all) [b.tag >= 9 ? top : low addArrangedSubview:b];   // (MEASURE on the shorter row)
    self.options = all;
    self.rows = [[UIStackView alloc] initWithArrangedSubviews:@[ top, low ]]; self.rows.axis = UILayoutConstraintAxisVertical;
    self.rows.spacing = 6; self.rows.alignment = UIStackViewAlignmentCenter; self.rows.hidden = YES; [self addSubview:self.rows];
    for (UIStackView *row in @[ top, low ]) { row.spacing = 6; [row.heightAnchor constraintEqualToConstant:38].active = YES; }
    self.mem = [UILabel new]; self.mem.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold]; self.mem.textColor = UIColor.whiteColor;
    self.mem.numberOfLines = 2; self.mem.userInteractionEnabled = NO; self.mem.hidden = ![d boolForKey:@"showMem"]; [self addSubview:self.mem];
    self.hint = [UILabel new]; self.hint.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]; self.hint.textColor = CREAM;
    self.hint.backgroundColor = [UIColor colorWithRed:0.15 green:0.08 blue:0.04 alpha:0.88]; self.hint.layer.borderWidth = 1.5; self.hint.layer.borderColor = look_rgb(0.80, 0.58, 0.24, 1); self.hint.numberOfLines = 0; self.hint.textAlignment = NSTextAlignmentCenter;
    self.hint.layer.cornerRadius = 8; self.hint.clipsToBounds = YES; self.hint.hidden = YES; [self addSubview:self.hint];
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { [self showMem]; [self menuPick]; if ([self findScreens]) [self showOptions]; [self coolDown]; }];
    [self showOptions];
}
// The sizes for the screen the phone shows now (the other one after a Duo is folded or opened), and the screen the game
// started on (galaxy_steam.c), whose sizes it can change between until it is opened again
static uint32_t screens[SCREEN_SIZES][2], screen_px[2], start_px[2]; static int nscreens;
static NSString *screen_key(const uint32_t px[2]) { return [NSString stringWithFormat:@SCREEN_KEY, px[0], px[1]]; }
- (int)screenPick {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults; NSInteger w = [d integerForKey:screen_key(screen_px)];
    return screen_pick(screens, nscreens, (uint32_t)MAX(0, w ? w : [d integerForKey:@"screenW"]));
}
- (BOOL)findScreens {   // whether the screen is another one than before
    double w, h, k, hz; host_ios_screen(&w, &h, &k, &hz);   // (as it was at launch)
    UIScreen *s = self.window.windowScene.screen;
    if (s && s.nativeScale > 0) { CGSize z = s.bounds.size; w = MAX(z.width, z.height); h = MIN(z.width, z.height); k = s.nativeScale; }
    uint32_t W = (uint32_t)(w * k + 0.5), H = (uint32_t)(h * k + 0.5);
    if (!W || !H || (W == screen_px[0] && H == screen_px[1])) return NO;
    screen_px[0] = W; screen_px[1] = H; nscreens = screen_sizes(W, H, screens);
    if (!start_px[0]) { start_px[0] = W; start_px[1] = H; self.screenNow = nscreens ? screens[[self screenPick]][0] : 0; }
    return YES;
}
- (void)menuPick {   // a size picked in the game's own menu, which has the sizes of the screen it started on
    uint32_t w = atomic_exchange(&ind_menu_w, 0), s[SCREEN_SIZES][2]; BOOL ours = NO;
    for (int i = 0, n = w ? screen_sizes(start_px[0], start_px[1], s) : 0; i < n; i++) ours |= s[i][0] == w;
    int sw, sh, pct; ind_render_now(&sw, &sh, &pct);   // the size in use, after a change
    if (sw && (uint32_t)sw != self.screenNow) { self.screenNow = (uint32_t)sw; [self showOptions]; }
    int said = atomic_exchange(&ind_screen_said, 0);
    if (said < 0) [self say:said == -1 ? @"Saved for the next start: too little memory to change it here. The main menu has more room."
                                       : @"Saved for the next start: close the game and open it again to fill this screen."];
    if (ours) { [NSUserDefaults.standardUserDefaults setInteger:w forKey:screen_key(start_px)]; [self showOptions]; }
}
- (void)coolDown {   // cooling.h; kept going while COOL is off, so it is right at once when it is turned on
    static Cooling c; static double last; double now = CACurrentMediaTime(), dt = last ? fmin(now - last, 5) : 1; last = now;
    int w, h, pct, heat = (int)NSProcessInfo.processInfo.thermalState; ind_render_now(&w, &h, &pct);
    cooling_tick(&c, heat, dt); ind_cool_fps = cooling_fps(heat);
    int most = cooling_scale(&c, heat, w); if (most != ind_cool_pct) { ind_cool_pct = most; [self showOptions]; }
}
- (void)showOptions {
    int pick = [self screenPick], sw, sh, pct; ind_render_now(&sw, &sh, &pct);
    uint32_t w = nscreens ? screens[pick][0] : 0, h = nscreens ? screens[pick][1] : 0;
    BOOL same = w == self.screenNow && screen_px[0] == start_px[0] && screen_px[1] == start_px[1];
    int held = ind_render_pct, most = ind_cool_on ? ind_cool_pct : 0; if (most && (!held || held > most)) held = most;
    NSString *t[11] = { gyro ? @"GYRO on" : @"GYRO off", [NSString stringWithFormat:@"SENS %gx", sens],
        !held ? @"RENDER auto" : sw ? [NSString stringWithFormat:@"RENDER %dx%d", sw * held / 100, sh * held / 100] : @"RENDER",   // (no picture yet)
        [NSString stringWithFormat:same ? @"SCREEN %ux%u" : @"SCREEN %ux%u *", w, h],
        !ind_fx_on ? @"FX off" : ind_fx_state == -2 ? @"FX stopped" : ind_fx_state < 0 ? @"FX n/a" : @"FX on",
        ind_fps_cap ? [NSString stringWithFormat:@"FPS %d", ind_fps_cap] : @"FPS auto", !ind_cool_on ? @"COOL off" : most ? @"COOLING" : @"COOL on", self.mem.hidden ? @"MEM off" : @"MEM on",
        !ind_rays_on ? @"RAYS off" : ind_rays_state == -2 ? @"RAYS stopped" : ind_rays_state < 0 ? @"RAYS n/a" : ind_rays_state == 1 ? @"RAYS on" : ind_rays_state == 3 ? @"RAYS building" : ind_rays_state == 4 ? @"RAYS waiting" : @"RAYS ...",
        ind_measure == 1 || ind_measure == 2 ? @"MEASURING" : @"MEASURE",
        ind_shadows == 2 ? @"SHADOWS third" : ind_shadows ? @"SHADOWS half" : @"SHADOWS full" };
    BOOL lit[11] = { gyro, sens != 1, ind_render_pct != 0, !same, ind_fx_on, ind_fps_cap != 0, ind_cool_on, !self.mem.hidden, ind_rays_on, ind_measure == 1 || ind_measure == 2, ind_shadows != 0 };
    for (NSUInteger i = 0; i < 11; i++) {
        [self.options[i] setTitle:t[i] forState:UIControlStateNormal];
        [self.options[i] setBackgroundImage:tag_image(lit[i]) forState:UIControlStateNormal];
    }
    [self setNeedsLayout];
}
- (void)say:(NSString *)text {   // what the button just pressed does, for a few seconds
    self.hint.text = text; self.hint.hidden = NO; NSInteger turn = ++self.hintTurn; [self setNeedsLayout];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (turn == self.hintTurn) self.hint.hidden = YES; });
}
- (NSString *)renderSay {   // in sizes, as on the button
    int sw, sh, pct, own = ind_render_pct, cool = ind_cool_on ? ind_cool_pct : 0; ind_render_now(&sw, &sh, &pct);
    NSString *size = own && sw ? [NSString stringWithFormat:@"%dx%d", sw * own / 100, sh * own / 100] : own ? @"This size" : @"Auto";
    if (cool && sw && (!own || own > cool)) return [NSString stringWithFormat:@"%@ is chosen, but COOL holds the 3D at %dx%d while the phone is hot.", size, sw * cool / 100, sh * cool / 100];
    if (!own) return @"The game picks the size the 3D is drawn at, smaller when it is slow.";
    return [NSString stringWithFormat:own == 100 ? @"3D drawn at %@, the same as SCREEN: the sharpest." : @"3D drawn at %@, changes now. Smaller is faster and cooler.", size];
}
static int after(const int *list, int n, int now) { int i = 0; while (i < n && list[i] != now) i++; return list[(i + 1) % n]; }
- (void)option:(UIButton *)b {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults; NSString *say = nil;
    switch (b.tag) {
        case 0: gyro = !gyro; [d setBool:gyro forKey:@"gyro"]; gyro_sync(); say = @"Turn the phone to look around."; break;
        case 1: sens = after((const int[]){50, 75, 100, 150, 200, 300}, 6, (int)(sens * 100 + 0.5)) / 100.0; [d setDouble:sens forKey:@"sens"]; say = @"How fast you look around."; break;
        case 2: ind_render_pct = after((const int[]){0, 50, 60, 70, 85, 100}, 6, ind_render_pct); [d setInteger:ind_render_pct forKey:@"renderPct"];
            say = [self renderSay]; break;
        case 3: { if (nscreens) [d setInteger:screens[([self screenPick] + 1) % nscreens][0] forKey:screen_key(screen_px)];
            say = @"Resolution of the whole picture, menus too. Changes a moment after the last tap. Higher needs more memory.";
            NSInteger turn = ++self.screenTurn;   // (not at each size on the way to the one wanted)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (turn != self.screenTurn || !nscreens) return;
                uint32_t *s = screens[[self screenPick]]; ind_screen_want = (uint64_t)s[0] << 32 | s[1];
            }); break; }
        case 4: ind_fx_on = !ind_fx_on; [d setBool:ind_fx_on forKey:@"metalfx"]; say = @"MetalFX: sharpens the picture up to the screen's full size."; break;
        case 5: ind_fps_cap = after((const int[]){0, 60, 40, 30}, 4, ind_fps_cap); [d setInteger:ind_fps_cap forKey:@"fpsCap"]; say = ind_fps_cap || !ind_cool_on ? @"Most frames a second. Lower is cooler." : @"Auto: 30 frames a second while COOL is on."; break;
        case 6: ind_cool_on = !ind_cool_on; [d setBool:ind_cool_on forKey:@"cool"];
            say = ind_cool_on ? @"30 frames a second unless FPS says otherwise, and less sharp 3D when the phone is hot." : @"No cooling: sharper, but hotter, and a hot phone gets slower."; break;
        case 7: self.mem.hidden = !self.mem.hidden; [d setBool:!self.mem.hidden forKey:@"showMem"]; [self showMem]; say = @"Frame rate, memory, heat and resolution."; break;
        case 8: ind_rays_on = !ind_rays_on; [d setBool:ind_rays_on forKey:@"rays"];
            say = ind_rays_on ? @"Ray tracing: the first time, its shaders are built in a level: \"building\" until then. Much slower and hotter, and needs a lot of memory." : @"Ray tracing off: faster and cooler."; break;
        case 9: if (ind_measure != 1 && ind_measure != 2) ind_measure = 1;
            say = @"Stand still for about 40 seconds. Effects go off and on, their names show here."; break;
        case 10: ind_shadows = (ind_shadows + 1) % 3; [d setInteger:ind_shadows forKey:@"shadowSteps"];
            say = ind_shadows ? @"Shadows of moving things are drawn less often: cooler, but they move in steps." : @"Shadows as the game draws them: the smoothest."; break;
    }
    [self showOptions]; [self say:say];
}
- (void)toggleRows { self.rows.hidden = !self.rows.hidden; if (self.rows.hidden) { [self keysUp]; self.hint.hidden = YES; } else [self showOptions]; [self setNeedsLayout]; }
- (void)keysUp { for (UIView *b in self.rows.arrangedSubviews.firstObject.subviews) if ([b isKindOfClass:KeyButton.class]) [(KeyButton *)b release_]; }
- (void)showMem {
    { static const char *shown; const char *n = ind_measure == 1 || ind_measure == 2 ? ind_measure_name : NULL; if (n != shown) { shown = n; if (n) [self say:[NSString stringWithFormat:@"MEASURE: %s", n]]; } }
    { static int ms; if (ms != ind_measure) { int was = ms; ms = ind_measure; [self showOptions]; if (ms == 3) [self say:@"Measured. The log has the results."]; else if (!ms && was) [self say:@"MEASURE works in a level only."]; } }
    { static int fxs; if (fxs != ind_fx_state) { fxs = ind_fx_state; [self showOptions]; if (fxs == -2) [self say:@"MetalFX stopped: the graphics froze with it. Tap FX off and on to try again."]; } }
    { static int rs; if (rs != ind_rays_state) { int was = rs; rs = ind_rays_state; [self showOptions];
        if (was == 3 && rs == 1) [self say:@"Ray tracing is on now."];
        if (rs == -1) [self say:@"No ray tracing: this phone could not build its shaders. Tap RAYS off and on to try again."];
        if (rs == -2) [self say:@"Ray tracing stopped: too little memory left. Tap RAYS off and on to try again."]; } }
    static uint64_t last_n; static double last_t; extern _Atomic uint64_t rn_capture_presents;   // (rn_frame.m: frames presented)
    if (self.mem.hidden) { last_t = 0; return; }
    uint64_t n = rn_capture_presents; double now = CACurrentMediaTime(), fps = last_t ? (n - last_n) / (now - last_t) : 0; last_n = n; last_t = now;
    task_vm_info_data_t vi; mach_msg_type_number_t c = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &c) != KERN_SUCCESS) return;
    static NSString *const heat[] = { @"cool", @"warm", @"HOT", @"CRITICAL" }; NSInteger th = NSProcessInfo.processInfo.thermalState;
    int w, h, pct; ind_render_now(&w, &h, &pct);
    self.mem.text = [NSString stringWithFormat:@"  FPS %.0f  MEM %llu  FREE %zu MB  \n  %@  SCREEN %dx%d%@%s  ", fps, vi.phys_footprint >> 20,
                     os_proc_available_memory() >> 20, heat[th < 0 || th > 3 ? 3 : th], w, h, pct ? [NSString stringWithFormat:@"  3D %dx%d", w * pct / 100, h * pct / 100] : @"", ind_fx_state > 0 ? " FX" : ""];
    self.mem.backgroundColor = th >= 3 ? [UIColor.systemRedColor colorWithAlphaComponent:0.6] : th == 2 ? [UIColor.systemOrangeColor colorWithAlphaComponent:0.6]
                                                                                             : [UIColor colorWithWhite:0 alpha:0.55];
    [self setNeedsLayout];
}
- (void)setQuiet:(BOOL)on { _quiet = on; self.content.hidden = self.gear.hidden = self.mouse.hidden = on; }
- (void)makePanel:(double)alpha {
    UIView *p = self.panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 340, 136)];
    p.backgroundColor = [UIColor colorWithRed:0.15 green:0.08 blue:0.04 alpha:0.9]; p.layer.cornerRadius = 14; p.layer.borderWidth = 2; p.layer.borderColor = look_rgb(0.80, 0.58, 0.24, 1); p.hidden = YES;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(10, 8, 320, 24)];
    l.text = @"Drag the buttons to move them"; l.textColor = UIColor.whiteColor; l.textAlignment = NSTextAlignmentCenter; l.font = [UIFont boldSystemFontOfSize:14];
    UILabel *o = [[UILabel alloc] initWithFrame:CGRectMake(16, 42, 70, 30)]; o.text = @"Opacity"; o.textColor = UIColor.whiteColor; o.font = [UIFont systemFontOfSize:14];
    UISlider *s = self.slider = [[UISlider alloc] initWithFrame:CGRectMake(90, 42, 234, 30)]; s.minimumValue = 0.15; s.maximumValue = 1; s.value = (float)alpha;
    [s addTarget:self action:@selector(opacity) forControlEvents:UIControlEventValueChanged];
    [p addSubview:l]; [p addSubview:o]; [p addSubview:s];
    for (int i = 0; i < 2; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem]; b.frame = CGRectMake(i ? 178 : 16, 86, 146, 38);
        [b setTitle:i ? @"Done" : @"Reset" forState:UIControlStateNormal]; [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.2]; b.layer.cornerRadius = 10;
        [b addTarget:self action:i ? @selector(done) : @selector(reset) forControlEvents:UIControlEventTouchUpInside]; [p addSubview:b];
    }
    [self addSubview:p];
}
- (void)save { NSUserDefaults *d = NSUserDefaults.standardUserDefaults; [d setObject:self.moved forKey:@"padLayout"]; [d setDouble:self.slider.value forKey:@"padAlpha"]; }
- (void)opacity { self.content.alpha = self.slider.value; }
- (void)setPointer:(BOOL)on {
    _pointer = on;
    [self.mouse setImage:[UIImage systemImageNamed:on ? @"computermouse.fill" : @"computermouse"] forState:UIControlStateNormal];
    self.mouse.tintColor = on ? INK : CREAM; [self.mouse setBackgroundImage:coin_image(on) forState:UIControlStateNormal]; self.mouse.alpha = on ? 1 : 0.8;
    self.base.hidden = self.knob.hidden = on;   // (its half of the screen is the mouse's now)
}
- (void)togglePointer { [self letGo]; self.pointer = !self.pointer; [NSUserDefaults.standardUserDefaults setBool:self.pointer forKey:@"padMouse"]; }
- (void)edit { [self letGo]; self.editing = YES; }
- (void)done { self.editing = NO; [self save]; }
- (void)reset { [self.moved removeAllObjects]; self.slider.value = 0.8f; [self opacity]; [self save]; [self setNeedsLayout]; }
- (void)setEditing:(BOOL)on {
    _editing = on; self.panel.hidden = !on; self.gear.hidden = self.mouse.hidden = on || self.quiet; self.keys.hidden = on; if (on) { self.rows.hidden = self.hint.hidden = YES; [self keysUp]; } self.drag = nil;
    for (PadButton *b in self.buttons) {
        b.userInteractionEnabled = !on;
        b.layer.borderColor = UIColor.systemYellowColor.CGColor; b.layer.borderWidth = on ? 3 : 0;
    }
}
- (void)letGo {   // everything released
    for (PadButton *b in self.buttons) [b letGo];
    self.move = self.look = nil;
    touch_pad.lx = touch_pad.ly = touch_pad.rx = touch_pad.ry = 0;
    touch_pad.buttons = 0; touch_pad.lt = touch_pad.rt = 0;
    [self setNeedsLayout];
}
- (CGFloat)scale { return fmax(0.7, fmin(1.4, fmin(self.bounds.size.width / 874, self.bounds.size.height / 402))); }
- (void)placeStick:(CGPoint)at knob:(CGPoint)knob {
    CGFloat s = STICK * [self scale], n = s * 0.46;
    self.base.bounds = CGRectMake(0, 0, s, s); self.base.layer.cornerRadius = s / 2; self.base.center = at;
    self.knob.bounds = CGRectMake(0, 0, n, n); self.knob.layer.cornerRadius = n / 2; self.knob.center = knob;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height, k = [self scale]; UIEdgeInsets in = self.safeAreaInsets;
    if (!CGSizeEqualToSize(self.was, self.bounds.size)) {   // folded or unfolded: nothing stays held from the other screen
        BOOL first = self.was.width == 0; self.was = self.bounds.size; if (!first) [self letGo];
    }
    self.content.frame = self.bounds;
    self.keys.center = CGPointMake(W - in.right - 130, in.top + 26);
    if (!self.rows.hidden) {   // under the corner buttons, made smaller where the screen is too narrow for it (a folded Duo)
        self.rows.transform = CGAffineTransformIdentity;
        CGSize z = [self.rows systemLayoutSizeFittingSize:UILayoutFittingCompressedSize]; CGFloat f = fmin(1, (W - in.left - in.right - 16) / fmax(1, z.width));
        self.rows.bounds = CGRectMake(0, 0, z.width, z.height); self.rows.transform = CGAffineTransformMakeScale(f, f);
        self.rows.center = CGPointMake(in.left + (W - in.left - in.right) / 2, in.top + 56 + z.height * f / 2);
    }
    {   CGFloat k = self.window.windowScene.screen.nativeScale; if (k > 0) { ind_view_w = (uint32_t)(W * k + 0.5); ind_view_h = (uint32_t)(H * k + 0.5); } }
    if (!self.hint.hidden) {
        CGSize z = [self.hint sizeThatFits:CGSizeMake(320, 80)]; CGFloat y = CGRectGetMaxY(self.rows.frame) + 8;
        self.hint.frame = CGRectMake(in.left + (W - in.left - in.right - z.width - 20) / 2, y, z.width + 20, z.height + 10);
    }
    CGSize m = [self.mem sizeThatFits:CGSizeMake(W, 60)]; CGFloat room = fmax(1, self.keys.center.x - 26 - in.left - 8);
    self.mem.transform = CGAffineTransformIdentity; self.mem.adjustsFontSizeToFitWidth = YES; self.mem.frame = CGRectMake(in.left + 8, in.top + 8, fmin(m.width, room), m.height + 4);   // the empty corner
    self.gear.center = CGPointMake(W - in.right - 26, in.top + 26);
    self.mouse.center = CGPointMake(W - in.right - 78, in.top + 26);
    self.panel.center = CGPointMake(W / 2, H / 2 - 32);   // (clear of the direction pad and of VIEW and MENU)
    if (!self.move) { CGPoint rest = CGPointMake(in.left + 88 * k, H - in.bottom - 92 * k); [self placeStick:rest knob:rest]; }
    for (int i = 0; i < NBUTTONS; i++) {
        PadButton *b = self.buttons[(NSUInteger)i]; CGFloat s = kButtons[i].size * k, x = kButtons[i].x, y = kButtons[i].y;
        NSArray<NSNumber *> *m = self.moved[@(kButtons[i].name)];
        if ([m isKindOfClass:NSArray.class] && m.count == 2) { x = m[0].doubleValue; y = m[1].doubleValue; }
        else if (y < 0) y = (H - in.bottom - in.top + y) / k;   // (an open Duo is much taller than a phone: 372 from the bottom was mid-screen there)
        CGPoint c = CGPointMake(kButtons[i].right ? W - in.right - x * k : in.left + x * k, H - in.bottom - y * k);
        c.x = fmax(s / 2, fmin(c.x, W - s / 2)); c.y = fmax(s / 2, fmin(c.y, H - s / 2));
        b.bounds = CGRectMake(0, 0, s, s); b.center = c; b.layer.cornerRadius = s / 2;
        CGRect mem = self.mem.frame;   // (the MEM text ends before a button in its row: VIEW, on a folded Duo)
        if (!b.hidden && c.y - s / 2 < CGRectGetMaxY(mem) && c.x - s / 2 > mem.origin.x + 80 && c.x - s / 2 - 6 < CGRectGetMaxX(mem)) {
            CGFloat f = (c.x - s / 2 - 6 - mem.origin.x) / mem.size.width; self.mem.transform = CGAffineTransformMakeScale(f, f);
            self.mem.center = CGPointMake(mem.origin.x + mem.size.width * f / 2, mem.origin.y + mem.size.height * f / 2);
        }
        b.label.frame = b.bounds; b.label.font = look_font((strlen(kButtons[i].name) > 3 ? 9.5 : 18) * k);
    }
}
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    if (self.hidden) return nil;
    UIView *v = [super hitTest:p withEvent:e];
    if (v && v != self && v != self.content) return v;
    if (self.quiet) return nil;   // (with a real controller, touches are the game's mouse)
    return self.pointer && !self.editing ? nil : self;   // (an empty spot: the game window's, as its mouse, or the stick's and the look's)
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    for (UITouch *t in ts) {
        CGPoint p = [t locationInView:self];
        if (self.editing) {
            if (self.drag) continue;
            for (PadButton *b in self.buttons) if (CGRectContainsPoint(CGRectInset(b.frame, -6, -6), p)) { self.drag = b; self.move = t; self.grab = CGPointMake(b.center.x - p.x, b.center.y - p.y); break; }
        } else if (p.x < self.bounds.size.width / 2) {
            if (!self.move) { self.move = t; self.moveFrom = p; [self placeStick:p knob:p]; }
        } else if (!self.look) { self.look = t; self.lookFrom = p; }
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.move && [ts containsObject:self.move]) {
        CGPoint p = [self.move locationInView:self];
        if (self.editing) {
            CGFloat W = self.bounds.size.width, H = self.bounds.size.height, k = [self scale]; UIEdgeInsets in = self.safeAreaInsets;
            NSUInteger i = self.drag ? [self.buttons indexOfObject:self.drag] : NSNotFound;
            if (i != NSNotFound) {
                CGFloat x = p.x + self.grab.x, y = p.y + self.grab.y, h = self.drag.bounds.size.width / 2;
                x = fmax(h, fmin(x, W - h)); y = fmax(h, fmin(y, H - h));
                self.moved[@(kButtons[i].name)] = @[ @((kButtons[i].right ? W - in.right - x : x - in.left) / k), @((H - in.bottom - y) / k) ];
                [self setNeedsLayout];
            }
        } else {
            double dx = p.x - self.moveFrom.x, dy = p.y - self.moveFrom.y, R = STICK / 2 * [self scale], len = hypot(dx, dy), f = len > R ? R / len : 1;
            self.knob.center = CGPointMake(self.moveFrom.x + dx * f, self.moveFrom.y + dy * f);
            set_stick(&touch_pad.lx, &touch_pad.ly, dx, dy, R);
        }
    }
    if (self.look && [ts containsObject:self.look]) {
        CGPoint p = [self.look locationInView:self];
        set_stick(&touch_pad.rx, &touch_pad.ry, p.x - self.lookFrom.x, p.y - self.lookFrom.y, LOOK_REACH);
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.move && [ts containsObject:self.move]) { self.move = nil; self.drag = nil; touch_pad.lx = 0; touch_pad.ly = 0; [self setNeedsLayout]; }
    if (self.look && [ts containsObject:self.look]) { self.look = nil; touch_pad.rx = 0; touch_pad.ry = 0; }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self touchesEnded:ts withEvent:e]; }
@end

static PadView *view; static BOOL always;   // RT_TOUCH_CONTROLS=1: beside a real controller too
static void update(void) {
    BOOL other = NO;
    if (!always) for (GCController *c in GCController.controllers) other |= c.extendedGamepad != nil;
    if (view.quiet == other && touch_pad.on == !other) return;
    [view letGo]; view.quiet = other; view.editing = NO; touch_pad.on = !other;
    gyro_sync(); touch_pad_changed();
}
void host_ios_touch_controls_start(void) {
    const char *set = getenv("RT_TOUCH_CONTROLS");
    if (set && *set ? !atoi(set) : ![[NSBundle.mainBundle objectForInfoDictionaryKey:@"RecompTouchControls"] boolValue]) return;
    always = set && *set;
    UIView *root = host_ios_root_controller().view;
    view = [[PadView alloc] initWithFrame:root.bounds];
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root addSubview:view];
    NSNotificationCenter *n = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[ GCControllerDidConnectNotification, GCControllerDidDisconnectNotification ])
        [n addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *x) { update(); }];
    [n addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *x) { [view letGo]; [view keysUp]; }];
    update();
}
void host_ios_touch_controls_to_front(void) { if (view) [view.superview bringSubviewToFront:view]; }
