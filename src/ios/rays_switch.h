// The RAYS button while the game runs. The rays need the structures of everything around the player, and with rays off none
// are built (they are 100 to 200 MB). The game builds each one once and keeps it, so a switch has to make it start over:
// r_accelerationStructurePoolFlush, its own setting, makes it want none of them, frame by frame (F_140b8acb0), so it lets
// them all go; back at 0 it asks again for all there is around the player, some 32 a frame.
//   want    the button              kernel   the ray tracing kernel: 1 ready, 0 not yet, -1 there is none
//   state   the game's: 2 in a level (the structures are only looked after there: a switch in the menu waits for it)
//   left    MB the app may still use       skipped   a build was left out since the last call
// Called once a frame. live: rays are traced and structures built. flush: what the game's setting has to be.
#pragma once
#include <stdint.h>
#include <stdbool.h>
typedef struct { bool live, flush, stopped; uint32_t dirty, low_for; } RaysSwitch;
enum { RAYS_HOLD = 10, RAYS_LOW = 40, RAYS_LOW_FOR = 5 };   // frames, MB, frames
static inline int rays_tick(RaysSwitch *r, bool want, int kernel, int state, uint32_t left, bool skipped) {
    if (!want) r->stopped = false;   // (tapped off: the next tap tries again)
    r->low_for = r->live && left < RAYS_LOW ? r->low_for + 1 : 0;
    if (r->low_for >= RAYS_LOW_FOR) r->stopped = true;   // rays off beats iOS closing the game
    bool go = want && kernel == 1 && !r->stopped;
    if (go != r->live) { r->live = go; if (!go) r->dirty = RAYS_HOLD; }
    if (go && skipped) r->dirty = RAYS_HOLD;   // (the game thinks it has that one)
    r->flush = r->dirty && state == 2;
    if (r->flush) r->dirty--;
    return r->stopped ? -2 : !want ? 0 : kernel < 0 ? -1 : r->live && !r->dirty ? 1 : 2;   // ind_rays_state
}
