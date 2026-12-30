
// ---- iOS additions (ios/Makefile appends this to gamepad.m) ----
// the controller has an XInput slot (cocoa_ios.m's 1 s check); slots whose controller iOS no longer lists are freed
int gamepad_has(GCController *gc) {
    NSArray *now = GCController.controllers;
    pthread_mutex_lock(&pmu);
    int r = 0;
    for (int i = 0; i < 4; i++) {
        if (pads[i].gc && ![now containsObject:pads[i].gc]) {
            rt_log("[gamepad] player %d's controller is gone (replaced by iOS?): slot freed\n", i + 1);
            [pads[i].engine stopWithCompletionHandler:nil]; pads[i] = (Pad){ 0 };
        }
        if (pads[i].gc == gc) r = 1;
    }
    pthread_mutex_unlock(&pmu);
    return r;
}
