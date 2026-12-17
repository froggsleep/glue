#pragma once
#include <stdint.h>
#include <stdbool.h>

// One client per window. Only cancellation can overlap a call.
// The caller owns the session and releases each reply with gc_drop.
void *gc_attach(int32_t pid, uint32_t window, const char *directory);
bool gc_prepare(const void *session, bool actions, bool foreground);
void gc_cancel(const void *session);
char *gc_call(const void *session, const char *json);
void gc_drop(char *reply);
void gc_close(void *session);
