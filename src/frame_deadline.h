#pragma once
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
extern _Atomic bool frame_deadline_on;
void frame_deadline_set(bool on);
void frame_deadline_self(void);
void frame_deadline_end(void); void frame_deadline_begin(uint64_t due_ns);
int frame_deadline_threads(void);   // how many belong to it
