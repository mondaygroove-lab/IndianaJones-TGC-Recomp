#pragma once
#include <stddef.h>
#include <stdint.h>
void unpack_total(uint64_t *bytes, uint64_t *again, uint64_t *ns);   // all of it so far; again: the same data as less than a minute before
void unpack_line(char *out, size_t size, double seconds);
