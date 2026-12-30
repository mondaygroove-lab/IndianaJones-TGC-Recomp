// Device notifications and controller diagnostics for iOS (game controllers connected after launch).
//
// The game reads controllers through XInput (framework/runtime/input.c, gamepad.m). A controller connected before launch
// works; one connected later did nothing. gamepad.m sends WM_DEVICECHANGE DBT_DEVNODES_CHANGED on a connect, which is not
// enough for id Tech 7: on Windows a window that registered with RegisterDeviceNotification gets DBT_DEVICEARRIVAL with a
// DEV_BROADCAST_DEVICEINTERFACE for the new HID device. Here:
//   - RegisterDeviceNotificationA (the game imports the A version; the framework only has W) records the window and filter;
//   - devnotify_ios_device(1/0), called by cocoa_ios.m after a controller connects/disconnects, sends DBT_DEVICEARRIVAL /
//     DBT_DEVICEREMOVECOMPLETE with an HID device interface to the registered windows (or the game window);
//   - ios_xinput_poll counts the game's XInputGetState calls per slot and logs them every 5 s ([xinput] polls/s);
//   - ios_pad_always: Settings > Indiana Jones and the Great Circle > "Keep controller slot 1 connected" (RT_PAD_ALWAYS=1) reports an idle
//     controller in slot 1 when none is there, so the game takes it at startup and later input reaches it.
#include "rt.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

void win_from_cocoa(uint64_t h, uint32_t msg, uint64_t wp, uint64_t lp);
extern uint64_t rt_last_surface_hwnd;

enum { WM_DEVICECHANGE = 0x0219, DBT_DEVICEARRIVAL = 0x8000, DBT_DEVICEREMOVECOMPLETE = 0x8004, DBT_DEVTYP_DEVICEINTERFACE = 5 };
// GUID_DEVINTERFACE_HID {4D1E55B2-F16F-11CF-88CB-001111000030}
static const uint8_t guid_hid[16] = { 0xB2, 0x55, 0x1E, 0x4D, 0x6F, 0xF1, 0xCF, 0x11, 0x88, 0xCB, 0x00, 0x11, 0x11, 0x00, 0x00, 0x30 };

#define MAXREG 8
static struct { uint64_t hwnd; uint32_t type; uint8_t guid[16]; int all; } regs[MAXREG];
static int nregs;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

// RegisterDeviceNotificationA(hRecipient, NotificationFilter, Flags) -> HDEVNOTIFY
void I_user32_dll_RegisterDeviceNotificationA(CPU *c) {
    uint64_t hwnd = A0, f = A1; uint32_t flags = (uint32_t)A2;
    uint32_t type = f ? rd32(f + 4) : 0;
    pthread_mutex_lock(&mu);
    int i = nregs < MAXREG ? nregs++ : MAXREG - 1;
    regs[i].hwnd = hwnd; regs[i].type = type; regs[i].all = (flags & 4) != 0;   // DEVICE_NOTIFY_ALL_INTERFACE_CLASSES
    if (f && type == DBT_DEVTYP_DEVICEINTERFACE) memcpy(regs[i].guid, PTR(f + 12), 16); else memcpy(regs[i].guid, guid_hid, 16);
    const uint8_t *g = regs[i].guid;
    rt_log("[devnotify] RegisterDeviceNotificationA hwnd 0x%llx type %u flags 0x%x guid %02X%02X%02X%02X-...-%02X%02X\n",
           (unsigned long long)hwnd, type, flags, g[3], g[2], g[1], g[0], g[14], g[15]);
    pthread_mutex_unlock(&mu);
    RET(0xDE7000100ull + (uint64_t)i);
}

static void send_one(uint64_t hwnd, int arrival, const uint8_t guid[16]) {
    static const char name[] = "\\\\?\\HID#VID_045E&PID_028E&IG_00#7&1a2b3c4d&0&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}";
    // DEV_BROADCAST_DEVICEINTERFACE_A: dbcc_size, dbcc_devicetype, dbcc_reserved, dbcc_classguid, dbcc_name[]. The message
    // is queued, so the block stays allocated (a few per connect).
    uint32_t size = 28 + (uint32_t)sizeof name;
    uint8_t *b = calloc(1, size);
    memcpy(b, &size, 4); uint32_t t = DBT_DEVTYP_DEVICEINTERFACE; memcpy(b + 4, &t, 4);
    memcpy(b + 12, guid, 16); memcpy(b + 28, name, sizeof name);
    win_from_cocoa(hwnd, WM_DEVICECHANGE, arrival ? DBT_DEVICEARRIVAL : DBT_DEVICEREMOVECOMPLETE, (uint64_t)(uintptr_t)b);
    rt_log("[devnotify] WM_DEVICECHANGE %s sent to hwnd 0x%llx\n", arrival ? "DBT_DEVICEARRIVAL" : "DBT_DEVICEREMOVECOMPLETE", (unsigned long long)hwnd);
}
void devnotify_ios_device(int arrival) {   // main thread, after gamepad.m has (un)assigned the controller
    pthread_mutex_lock(&mu);
    int n = nregs; uint64_t h[MAXREG]; uint8_t g[MAXREG][16];
    for (int i = 0; i < n; i++) { h[i] = regs[i].hwnd; memcpy(g[i], regs[i].guid, 16); }
    pthread_mutex_unlock(&mu);
    if (n) for (int i = 0; i < n; i++) send_one(h[i], arrival, g[i]);
    else if (rt_last_surface_hwnd) send_one(rt_last_surface_hwnd, arrival, guid_hid);
    else rt_log("[devnotify] controller %s before the game window exists\n", arrival ? "connected" : "disconnected");
}

// what the game gets from XInputGetState for slot 0, every 5 s: connected, buttons, sticks, packet number
void ios_xinput_state(uint32_t user, int ok, const uint8_t st[16]) {
    static _Atomic uint64_t last; struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    if (user) return;
    uint64_t now = (uint64_t)ts.tv_sec, l = last;
    if (now - l < 5 || !atomic_compare_exchange_strong(&last, &l, now)) return;
    uint32_t pk; uint16_t b; int16_t ax[4]; memcpy(&pk, st, 4); memcpy(&b, st + 4, 2); memcpy(ax, st + 8, 8);
    if (!ok) rt_log("[xinput] slot 0: not connected\n");
    else rt_log("[xinput] slot 0: packet %u buttons 0x%04x triggers %u %u sticks %d %d %d %d\n", pk, b, st[6], st[7], ax[0], ax[1], ax[2], ax[3]);
}
// [xinput] polls/s: how often the game asks each slot (does it keep polling an empty slot?)
void ios_xinput_poll(uint32_t user) {
    static _Atomic uint32_t polls[4]; static _Atomic uint64_t last;
    if (user < 4) polls[user]++;
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t now = (uint64_t)ts.tv_sec, l = last;
    if (!l) { last = now; return; }
    if (now - l >= 5 && atomic_compare_exchange_strong(&last, &l, now)) {
        uint32_t p[4]; for (int i = 0; i < 4; i++) p[i] = atomic_exchange(&polls[i], 0);
        double dt = (double)(now - l);
        rt_log("[xinput] polls/s: user0 %.0f user1 %.0f user2 %.0f user3 %.0f\n", p[0] / dt, p[1] / dt, p[2] / dt, p[3] / dt);
    }
}
// RT_PAD_ALWAYS=1: slot 0 reports an idle controller when none is connected (XINPUT_STATE, 16 bytes)
int ios_pad_always(uint32_t user, uint8_t st[16]) {
    static int on = -1; if (on < 0) { const char *e = getenv("RT_PAD_ALWAYS"); on = e && *e == '1'; if (on) rt_log("[xinput] slot 1 kept connected (Settings)\n"); }
    if (!on || user != 0) return 0;
    memset(st, 0, 16);
    return 1;
}
