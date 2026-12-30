// How much memory the game's streamed textures get, in MB: 512 or 1024 (it is made of 512 MB heaps, and the game takes
// one more or gives one back when the setting changes: F_140d75270, every frame). Asked twice a second.
//   state   the game's: 0 main menu, 1 loading, 2 in a level       left   MB the app may still use before iOS closes it
//   give    the SCREEN button needs the room now
// The second heap is taken while a level loads, so that what the level starts with has room (its textures were all there in
// 0.5 to 4.5 s, and never within the game's 20 s without it), but only with room for the level too: from there to the level's
// first minute a Duo used 2200 to 2500 MB more, the heap included, and IPA 24 to 26, which asked for 1700, were closed by iOS
// as the level opened. Otherwise once the level has settled and left has been enough for 5 s. It is asked back when left gets
// low, then not again for a minute, and in the menu, but do not count on it: a Duo's memory did not go down for minutes after.
#pragma once
#include <stdint.h>
#include <stdbool.h>
typedef struct { int size; uint32_t level_for, room_for, low_for, not_for; } PoolPolicy;   // the counts: half seconds
enum { POOL_ONE = 512, POOL_TWO = 1024, POOL_LOAD_LEFT = 2800, POOL_GROW_LEFT = 1200, POOL_LOW = 220, POOL_VERY_LOW = 120 };
static inline int pool_policy(PoolPolicy *p, int state, uint32_t left, bool give) {
    if (!p->size) p->size = POOL_ONE;
    if (p->not_for) p->not_for--;
    p->level_for = state == 2 ? p->level_for + 1 : 0;
    p->room_for = left >= POOL_GROW_LEFT ? p->room_for + 1 : 0;
    p->low_for = left < POOL_LOW ? p->low_for + 1 : 0;
    if (p->size == POOL_ONE) {
        if (!give && !p->not_for && (state == 1 ? left >= POOL_LOAD_LEFT : p->level_for >= 16 && p->room_for >= 10)) p->size = POOL_TWO;
    } else if (!state || give || left < POOL_VERY_LOW || p->low_for >= 2) {
        p->size = POOL_ONE;
        p->not_for = !state ? 0 : give ? 20 : 120;
    }
    return p->size;
}
