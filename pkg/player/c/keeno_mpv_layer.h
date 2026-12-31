// Keeno's bridge between Blood and libmpv. See keeno_mpv_layer.m for how video gets behind the UI.
#ifndef KEENO_MPV_LAYER_H
#define KEENO_MPV_LAYER_H

#include <stddef.h>
#include <stdint.h>

// Players are named by id, never by pointer: an id that is 0, stale or already destroyed is refused
// with KEENO_MPV_E_HANDLE from any thread.
typedef uint64_t keeno_mpv_t;

// Results are >= 0, an MPV_ERROR_* (-1..-20), or one of these.
enum {
    KEENO_MPV_E_HANDLE = -1001,
    KEENO_MPV_E_ARGUMENT = -1002,
    KEENO_MPV_E_NO_WINDOW = -1003,
    KEENO_MPV_E_MAIN_THREAD = -1004,
    KEENO_MPV_E_TOO_MANY = -1005,
    KEENO_MPV_E_CREATE = -1006,
};

enum {
    KEENO_MPV_ATTACHED = 1u, // gpu-next video inside the app's window; otherwise vo=null
    KEENO_MPV_SILENT = 2u,   // ao=null
};

enum {
    KEENO_MPV_PAUSED = 1u << 0,
    KEENO_MPV_EOF = 1u << 1, // the film is over, and not only its stream: see end_error
    KEENO_MPV_SEEKING = 1u << 2,
    KEENO_MPV_BUFFERING = 1u << 3, // the viewer waits for the stream, or for it to be opened again
    KEENO_MPV_IDLE = 1u << 4,
    KEENO_MPV_MUTED = 1u << 5,
    KEENO_MPV_ON_SCREEN = 1u << 6, // mpv's video view is inside the app's window, or its PiP window
    KEENO_MPV_SUB_VISIBLE = 1u << 7, // the selected subtitle track, if any, is drawn
    KEENO_MPV_FULLSCREEN = 1u << 8,  // the app's window has its own full-screen space
};

// Doubles are NaN while mpv has no value for them; tracks are 0 when off.
typedef struct {
    double time_pos, duration, fps, volume, sub_delay, sub_scale, speed;
    double video_aspect; // width over height as shown, 0 while unknown
    int64_t width, height, cache_percent, audio_track, sub_track;
    uint64_t tracks_rev, chapters_rev;
    uint32_t flags, events_dropped;
    int32_t end_error, http_status; // why the film failed: an MPV_ERROR_*, and what the server said, or 0
} keeno_mpv_snapshot_t;

enum {
    KEENO_MPV_EV_FILE_LOADED = 1,
    KEENO_MPV_EV_END_FILE = 2, // detail: mpv_end_file_reason. ERROR also when a film was cut short
    KEENO_MPV_EV_PLAYBACK_RESTART = 3,
    KEENO_MPV_EV_PROPERTY_CHANGED = 4, // coalesced; never sent for time_pos alone
    KEENO_MPV_EV_REQUEST_FAILED = 5,   // a request made on the main thread failed later
    KEENO_MPV_EV_SHUTDOWN = 6,
    // The viewer left Picture in Picture with one of its own buttons; the video is already back.
    KEENO_MPV_EVENT_PIP_RETURNED = 7, // to go on watching: the app's window is in front again
    KEENO_MPV_EVENT_PIP_CLOSED = 8,   // to stop watching: playback goes on until the app stops it
    KEENO_MPV_EV_NEARLY_OVER = 9,     // the last 90 s began; again only after going back a minute more
};

typedef struct {
    uint32_t kind;
    int32_t detail, error;
} keeno_mpv_event_t;

enum { KEENO_MPV_TEXT_TRACKS = 0, KEENO_MPV_TEXT_HWDEC, KEENO_MPV_TEXT_VO, KEENO_MPV_TEXT_AF, KEENO_MPV_TEXT_SUB_ASS, KEENO_MPV_TEXT_CHAPTERS, KEENO_MPV_TEXT_COUNT };

// Attached players must be created on the main thread, once the app's window exists.
int32_t keeno_mpv_create(uint32_t mode, uint64_t *id);
// Stops playback, removes the video view and frees mpv. Repeating it is a no-op.
void keeno_mpv_destroy(keeno_mpv_t id);

// Setters and commands report failure directly, except on an attached player's main thread: there
// they return at once and a failure arrives as KEENO_MPV_EV_REQUEST_FAILED (waiting could deadlock).
int32_t keeno_mpv_command(keeno_mpv_t id, const uint8_t *a, size_t an, const uint8_t *b, size_t bn, const uint8_t *c, size_t cn);
int32_t keeno_mpv_set_text(keeno_mpv_t id, const uint8_t *name, size_t name_n, const uint8_t *value, size_t value_n);
int32_t keeno_mpv_set_number(keeno_mpv_t id, const uint8_t *name, size_t name_n, double value);
int32_t keeno_mpv_set_flag(keeno_mpv_t id, const uint8_t *name, size_t name_n, uint32_t on);
// Replaces the audio filters with `graph` ("lavfi=[...]", or empty for none) without interrupting
// playback. Say so if the graph looks ahead, that is, buffers audio before it plays.
int32_t keeno_mpv_set_audio(keeno_mpv_t id, const uint8_t *graph, size_t graph_n, uint32_t looks_ahead);
int32_t keeno_mpv_toggle_pause(keeno_mpv_t id);
// Decoding from a keyframe to an exact place can take seconds, so where a rough place will do, or will
// do for a moment, say so.
enum {
    KEENO_MPV_SEEK_BY = 0,     // exactly `seconds` further, or back when negative
    KEENO_MPV_SEEK_TO = 1,     // exactly `seconds` from the start
    KEENO_MPV_SEEK_SCRUB = 2,  // the keyframe before `seconds` if it is within 2 s, else as SEEK_TO, with
                               // that keyframe on screen until the exact place is ready. As SEEK_TO in a
                               // stream that can only be played on
    KEENO_MPV_SEEK_RESUME = 3, // the keyframe before `seconds`, or on it
};
int32_t keeno_mpv_seek(keeno_mpv_t id, double seconds, uint32_t how);
int32_t keeno_mpv_set_sub_scale(keeno_mpv_t id, double scale);
int32_t keeno_mpv_set_ass_override(keeno_mpv_t id, uint32_t on);

// A web film whose connection stays open but sends nothing for this long, 10 s at first, while the
// viewer waits for it is opened again: same place, tracks, speed and pause. Each further try waits
// longer, and after the last KEENO_MPV_EV_END_FILE says that the film failed. For tests.
int32_t keeno_mpv_set_patience(keeno_mpv_t id, double seconds);

// These read cached state and never wait for mpv.
int32_t keeno_mpv_snapshot(keeno_mpv_t id, keeno_mpv_snapshot_t *out);
int32_t keeno_mpv_next_event(keeno_mpv_t id, keeno_mpv_event_t *out); // 1 = wrote one, 0 = none
// Copies up to cap bytes of UTF-8 without a NUL and returns the full length.
int64_t keeno_mpv_text(keeno_mpv_t id, uint32_t which, uint8_t *buf, size_t cap);
int64_t keeno_mpv_error_text(int32_t code, uint8_t *buf, size_t cap);

// Readable while keeno_mpv_next_event has something to return, so an app can sleep until then. It
// belongs to the player: only wait on it.
int32_t keeno_mpv_event_fd(keeno_mpv_t id);

// Points from the top left of the window's content. A width or height <= 0 fills the window, behind
// the UI. Any other frame floats over the UI and keeps its distance to the nearest corner.
int32_t keeno_mpv_set_frame(keeno_mpv_t id, double x, double y, double w, double h, double corner_radius, uint32_t animated);
// Fades a blur of the video in or out inside one rectangle, behind the UI. When the window resizes it
// keeps its distance to the left, right and bottom edges.
int32_t keeno_mpv_set_frost(keeno_mpv_t id, double x, double y, double w, double h, double corner_radius, uint32_t shown);

// Moves the video to a small window that floats over every app and space, or back, without
// interrupting playback. Its buttons work while the app is in the background; the ones that end it
// send KEENO_MPV_EVENT_PIP_*, this call does not. The window reopens where the viewer last left it.
// Headless players have no video to move: KEENO_MPV_E_NO_WINDOW.
int32_t keeno_mpv_set_pip(keeno_mpv_t id, uint32_t enabled);
// Takes the app's window into or out of its own full-screen space, after the caller returns. Does
// nothing, successfully, for a headless player or once the window is gone.
int32_t keeno_mpv_toggle_fullscreen(keeno_mpv_t id);

// The screen that the app's window is on, or else the main one.
typedef struct {
    double headroom; // how much brighter than SDR white it can get: 1 on an SDR screen
    uint32_t width, height; // in pixels
} keeno_mpv_screen_t;

// 1 = wrote one, 0 = there is no screen. Main thread only.
int32_t keeno_mpv_screen(keeno_mpv_screen_t *out);

#endif
