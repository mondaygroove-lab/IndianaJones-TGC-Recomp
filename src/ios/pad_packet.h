// XINPUT_STATE.dwPacketNumber for a player whose state comes from the on-screen controls or a real controller in turn. The
// game takes a state only when its number is higher than the last one it took (F_14072b3a0), and the framework counts from 0
// for each controller: one switched on during a game did nothing until it had caught up with the on-screen controls' count.
// So one count per player, over whatever the state comes from.
#pragma once
#include <stdint.h>
#include <string.h>
typedef struct { uint32_t packet; uint8_t last[12]; } PadPacket;
static inline void pad_packet(PadPacket *p, uint8_t state[16]) {   // state: XINPUT_STATE, its number written here
    if (memcmp(p->last, state + 4, 12)) { memcpy(p->last, state + 4, 12); p->packet++; }
    memcpy(state, &p->packet, 4);
}
