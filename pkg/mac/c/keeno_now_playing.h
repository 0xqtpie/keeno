#pragma once
#include <stddef.h>
#include <stdint.h>

// Keyboard media keys, AirPods and Control Center, by way of MediaPlayer.framework. Nothing is registered
// before `keeno_now_open`, and until then (as in tests and headless renders) every other call does nothing.

// What was pressed. 0 is nothing.
enum {
    KEENO_NOW_PLAY = 1,
    KEENO_NOW_PAUSE = 2,
    KEENO_NOW_TOGGLE = 3,
    KEENO_NOW_NEXT = 4,
    KEENO_NOW_AHEAD = 5,
    KEENO_NOW_BACK = 6,
};

// Registers for the keys. Returns a descriptor that is readable while something pressed waits to be taken,
// or -1. It belongs to this file, and stays valid until `keeno_now_close`.
int32_t keeno_now_open(void);

// The next thing pressed, oldest first, or 0.
int32_t keeno_now_take(void);

// Says what plays. Borrowed UTF-8; `artist` may be empty. `rate` is 0 while it stands still, and `follows`
// whether something comes after it. Returns 1, or 0 when closed or for text that isn't UTF-8.
int32_t keeno_now_show(const uint8_t *title, size_t title_len, const uint8_t *artist, size_t artist_len,
                       double duration, double elapsed, double rate, uint32_t follows);

// Nothing plays any more: the keys are somebody else's again.
int32_t keeno_now_clear(void);

// Unregisters everything.
int32_t keeno_now_close(void);
