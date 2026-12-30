// The on-screen controls' state (touch_controls.m, main thread), read as an Xbox controller by gamepad.m (game threads).
#include <stdatomic.h>
#include <stdint.h>
typedef struct {
    _Atomic int on;               // the controls are shown: they are the first player's controller
    _Atomic uint32_t buttons;     // XINPUT_GAMEPAD wButtons
    _Atomic uint8_t lt, rt;
    _Atomic float lx, ly, rx, ry; // -1..1, up is +y
    _Atomic float gx, gy;         // turning the phone (GYRO), added to the right stick: -1..1 with no dead zone skipped
} TouchPad;
extern TouchPad touch_pad;
// The options row's choices for the renderer (src/render/rn_vk_indy.m)
extern _Atomic int ind_render_pct;   // the render scale held, in %: 50 to 100, 0 the game's own (it changes it as it goes)
extern _Atomic int ind_fps_cap;      // frames a second at most, 0 none
extern _Atomic int ind_cool_on;      // COOL: the two limits below, and 30 frames a second in the menu and with FPS on auto (60 while loading)
extern _Atomic int ind_cool_pct;     // the largest render scale while the phone is hot, 0 any
extern _Atomic int ind_cool_fps;     // and frames a second, 0 any
extern _Atomic int ind_fx_on;        // MetalFX: the finished picture upscaled to the screen's own pixels (rn_swap.m)
extern _Atomic int ind_fx_state;     // 1 upscaling, 0 off or nothing to upscale, -1 not possible here, -2 stopped: the GPU froze with it
extern _Atomic int ind_rays_on;      // RAYS: ray tracing (rn_rt.m)
extern _Atomic int ind_rays_state;   // 1 on, 0 off, 2 turning on or off, 3 making its shaders, 4 waiting for a level, -1 not possible in this launch, -2 stopped: too little memory left
extern _Atomic int ind_measure;      // MEASURE: what each effect costs: 1 asked for, 2 running, 3 done, 0 no (rn_vk_indy.m)
extern _Atomic int ind_shadows;      // SHADOWS: how often moving ones are drawn again: 0 the game's, 1 half, 2 a third (rn_vk_indy.m)
extern const char *_Atomic ind_measure_name;   // what it leaves out now
extern _Atomic uint32_t ind_view_w, ind_view_h;   // the game view's size in the screen's pixels
extern _Atomic uint32_t ind_menu_w;  // the width picked in the game's own Resolution menu, 0 none
extern _Atomic uint64_t ind_screen_want;   // the SCREEN button's size to change to now: width << 32 | height, 0 none
extern _Atomic int ind_screen_said;  // what became of it: 1 changing, -1 too little memory left, -2 not a size of the screen the game started on
void ind_render_now(int *w, int *h, int *pct);   // the picture's size and the scale it is rendered at now
void touch_pad_changed(void);     // shown or hidden: the game looks for controllers again
