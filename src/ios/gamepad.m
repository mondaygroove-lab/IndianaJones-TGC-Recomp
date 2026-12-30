// The framework's gamepad.m with the on-screen controls (touch_controls.m) as player 1 while no real controller is.
// Compiled in its place (Makefile, PLATFORM=ios): the framework itself stays as it is.
#define gamepad_state fw_gamepad_state
#define gamepad_connected fw_gamepad_connected
#define gamepad_rumble fw_gamepad_rumble
#include "../../framework/win64/runtime/gamepad.m"
#undef gamepad_state
#undef gamepad_connected
#undef gamepad_rumble
#include "touch_pad.h"
#include "pad_packet.h"
TouchPad touch_pad;
void touch_pad_changed(void) { device_change(); }
static pthread_mutex_t packet_mu = PTHREAD_MUTEX_INITIALIZER; static PadPacket packets[MAX_PADS];
static int numbered(int user, uint8_t out[16]) { pthread_mutex_lock(&packet_mu); pad_packet(&packets[user], out); pthread_mutex_unlock(&packet_mu); return 1; }
int gamepad_state(int user, uint8_t out[16], int guide) {
    if (fw_gamepad_state(user, out, guide)) return numbered(user, out);
    if (user != 0 || !touch_pad.on) return 0;
    static _Atomic int said;
    uint8_t s[12]; uint16_t b = (uint16_t)touch_pad.buttons;
    float rx = touch_pad.rx, ry = touch_pad.ry, gx = touch_pad.gx, gy = touch_pad.gy, turn = hypotf(gx, gy);
    if (turn > 0.004f) {   // (the game ignores a stick near its centre: with no finger on it, a turn starts just outside that)
        float k = rx || ry ? 1 : (0.24f + 0.76f * fminf(turn, 1)) / turn;
        rx = fmaxf(-1, fminf(1, rx + gx * k)); ry = fmaxf(-1, fminf(1, ry + gy * k));
    }
    int16_t axes[4] = { thumbstick_axis(touch_pad.lx), thumbstick_axis(touch_pad.ly), thumbstick_axis(rx), thumbstick_axis(ry) };
    memcpy(s, &b, 2); s[2] = touch_pad.lt; s[3] = touch_pad.rt; memcpy(s + 4, axes, 8);
    if (!said++) rt_log("[touch] on-screen controls in use as player 1 (built " __DATE__ " " __TIME__ ")\n");
    memcpy(out + 4, s, 12);
    return numbered(user, out);
}
int gamepad_connected(int user) { return fw_gamepad_connected(user) || (user == 0 && touch_pad.on); }
// Vibration on a queue of its own. The runtime's does it on the game's thread, with the pads locked, and where iOS gives no
// haptic engine it asked for one again at every call: a game thread spent 2/3 of its time there, and reading the sticks waited
// for it too (log 43, Xbox controller). Only the last strength asked for counts. After a failure, one more try each minute.
static _Atomic uint32_t rumble_want[MAX_PADS]; static _Atomic bool rumble_busy[MAX_PADS];
static void rumble_now(int user) {
    static struct { __weak GCController *of; CHHapticEngine *engine; id<CHHapticAdvancedPatternPlayer> player; float level; double failed; bool never; } r[MAX_PADS];
    pthread_mutex_lock(&pads_mutex); GCController *gc = pads[user].controller; pthread_mutex_unlock(&pads_mutex);
    float level = rumble_want[user] / 65535.0f; double now = CFAbsoluteTimeGetCurrent(); NSError *e = nil;
    if (r[user].of != gc) { [r[user].engine stopWithCompletionHandler:nil]; r[user].engine = nil; r[user].player = nil; r[user].level = 0; r[user].failed = 0; r[user].never = false; r[user].of = gc; }
    if (r[user].never || !gc.haptics || level == r[user].level || (r[user].failed && now - r[user].failed < 60)) return;
    if (!r[user].player) {
        CHHapticEngine *en = [gc.haptics createEngineWithLocality:GCHapticsLocalityDefault]; id<CHHapticAdvancedPatternPlayer> pl = nil;
        en.playsHapticsOnly = YES; en.autoShutdownEnabled = NO;
        if (en && [en startAndReturnError:&e]) {
            CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous parameters:@[ [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f] ] relativeTime:0 duration:3600];
            CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ ev ] parameters:@[] error:&e];
            pl = pat ? [en createAdvancedPlayerWithPattern:pat error:&e] : nil;
            if (!pl) [en stopWithCompletionHandler:nil];
        }
        static int said; if (said++ < 10) rt_log("[gamepad] vibration: %s%s\n", pl ? "ready" : "not available: ", pl ? "" : e ? e.localizedDescription.UTF8String : "no haptic engine");
        double took = CFAbsoluteTimeGetCurrent() - now;
        if (took > 1) { r[user].never = true; [en stopWithCompletionHandler:nil]; rt_log("[gamepad] vibration: off for this controller, iOS took %.1f s to start it\n", took); return; }   // (it is busy all that time)
        r[user].failed = pl ? 0 : now; if (!pl) return;
        r[user].engine = en; r[user].player = pl;
    }
    id<CHHapticAdvancedPatternPlayer> pl = r[user].player; bool ok;
    if (level <= 0) ok = [pl pauseAtTime:CHHapticTimeImmediate error:&e];
    else {
        ok = [pl sendParameters:@[ [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:level relativeTime:0] ] atTime:CHHapticTimeImmediate error:&e];
        if (r[user].level <= 0) ok = [pl resumeAtTime:CHHapticTimeImmediate error:&e] || [pl startAtTime:CHHapticTimeImmediate error:&e];
    }
    r[user].level = level;
    if (!ok) { [r[user].engine stopWithCompletionHandler:nil]; r[user].engine = nil; r[user].player = nil; r[user].level = 0; r[user].failed = now; }   // (iOS stops it when the app leaves the front)
}
int gamepad_rumble(int user, uint16_t left, uint16_t right) {
    if (!fw_gamepad_connected(user)) return user == 0 && touch_pad.on;
    uint32_t v = left > right ? left : right;
    if (haptics_off() || atomic_exchange(&rumble_want[user], v) == v || atomic_exchange(&rumble_busy[user], true)) return 1;
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("rumble", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    dispatch_async(q, ^{ rumble_busy[user] = false; @try { rumble_now(user); } @catch (NSException *x) {} });   // (free first: a strength set meanwhile comes again)
    return 1;
}
