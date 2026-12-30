// Battery drain logging: once a minute a [battery] line with the charge, whether the phone is charging, the drain over
// the last minute and since the phone was last unplugged (in % an hour, for comparing games and apps), the thermal
// state and Low Power Mode. Starts by itself when the app loads (constructor), on a thread of its own; it costs one
// wakeup a minute. The charge iOS reports moves in 1% steps, so a rate needs several minutes to mean much.
#import <UIKit/UIKit.h>
#include <pthread.h>
#include <unistd.h>
#include "rt.h"

static float battery_level(void) {
    __block float v = -1;
    dispatch_sync(dispatch_get_main_queue(), ^{ v = UIDevice.currentDevice.batteryLevel; });
    return v;
}
static UIDeviceBatteryState battery_state(void) {
    __block UIDeviceBatteryState s = UIDeviceBatteryStateUnknown;
    dispatch_sync(dispatch_get_main_queue(), ^{ s = UIDevice.currentDevice.batteryState; });
    return s;
}

static void *battery_thread(void *arg) {
    (void)arg;
    pthread_setname_np("battery log");
    sleep(5);   // (after the log is open and the main run loop is going)
    dispatch_sync(dispatch_get_main_queue(), ^{ UIDevice.currentDevice.batteryMonitoringEnabled = YES; });
    sleep(1);
    static const char *sn[] = { "unknown", "on battery", "charging", "full" };
    double t_start = 0, t_prev = 0; float l_start = -1, l_prev = -1;
    for (;;) {
        double now = CFAbsoluteTimeGetCurrent();
        float l = battery_level(); UIDeviceBatteryState s = battery_state();
        bool unplugged = s == UIDeviceBatteryStateUnplugged;
        NSProcessInfo *pi = NSProcessInfo.processInfo;
        static const char *tn[] = { "normal", "fair", "serious", "critical" };
        int th = (int)pi.thermalState;
        char rate[160] = "";
        if (!unplugged || l < 0) { t_start = 0; l_start = -1; }   // plugged in: start over when unplugged
        else if (l_start < 0) { t_start = now; l_start = l; snprintf(rate, sizeof rate, ", measuring from now"); }
        else {
            double h = (now - t_start) / 3600, hp = (now - t_prev) / 3600;
            double total = (l_start - l) * 100, last = l_prev >= 0 ? (l_prev - l) * 100 : 0;
            snprintf(rate, sizeof rate, ", %.0f%% used in %.0f min since unplugged: %.1f%% an hour (last minute %.0f%%)",
                     total, h * 60, h > 0 ? total / h : 0, hp > 0 ? last : 0);
        }
        rt_log("[battery] %.0f%% %s%s | thermal=%s lowPower=%d\n", l * 100, (int)s >= 0 && (int)s < 4 ? sn[s] : "?",
               rate, th >= 0 && th < 4 ? tn[th] : "?", (int)pi.lowPowerModeEnabled);
        t_prev = now; l_prev = l;
        sleep(60);
    }
    return NULL;
}

__attribute__((constructor)) static void battery_log_start(void) {
    pthread_t t; pthread_attr_t a; pthread_attr_init(&a);
    pthread_attr_set_qos_class_np(&a, QOS_CLASS_UTILITY, 0);
    pthread_create(&t, &a, battery_thread, NULL);
    pthread_attr_destroy(&a); pthread_detach(t);
}
