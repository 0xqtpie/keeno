// Forces what the seek tests can't from outside. Built and run by a test in mpv_tests.blood, never
// part of the player. Usage: seek_check FILM, 8 s long and with no keyframe but its first frame.
// Says what went wrong, and exits with 1.
#include <client.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

static dispatch_semaphore_t following, go;
static bool hold;

// Stops the player between its decision to go on from a keyframe and the request itself.
static int held_command(mpv_handle *m, uint64_t id, const char **args) {
    if (hold && !strcmp(args[0], "seek") && !strcmp(args[2], "absolute+exact")) {
        hold = false;
        dispatch_semaphore_signal(following);
        dispatch_semaphore_wait(go, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2));
    }
    return mpv_command_async(m, id, args);
}

static mpv_event *next_event(mpv_handle *m, double wait);
#define mpv_command_async held_command
#define mpv_wait_event next_event
#include "keeno_mpv_layer.m"
#undef mpv_command_async
#undef mpv_wait_event

static _Atomic keeno_mpv_t moves_on; // this player's viewer goes on to 6 s
static int pictures;                 // when that many have come, and before the player sees the last

static mpv_event *next_event(mpv_handle *m, double wait) {
    mpv_event *e = mpv_wait_event(m, wait);
    if (moves_on && e->event_id == MPV_EVENT_PLAYBACK_RESTART && !--pictures) {
        keeno_mpv_seek(moves_on, 6, KEENO_MPV_SEEK_SCRUB);
        moves_on = 0;
    }
    return e;
}

#define TEXT(s) (const uint8_t *)(s), strlen(s)

static keeno_mpv_snapshot_t now(keeno_mpv_t id) {
    keeno_mpv_snapshot_t s;
    keeno_mpv_snapshot(id, &s);
    return s;
}

static bool sees(keeno_mpv_t id, uint32_t kind) {
    for (int i = 0; i < 500; i++, usleep(10000)) {
        keeno_mpv_event_t e;
        while (keeno_mpv_next_event(id, &e) == 1) if (e.kind == kind) return true;
    }
    return false;
}

static keeno_mpv_t play(const char *film) {
    keeno_mpv_t id = 0;
    keeno_mpv_create(2, &id);
    keeno_mpv_command(id, TEXT("loadfile"), TEXT(film), TEXT(""));
    if (!sees(id, KEENO_MPV_EV_PLAYBACK_RESTART)) exit((puts("the film doesn't start"), 1));
    keeno_mpv_set_flag(id, TEXT("pause"), 1); // not sooner: mpv shows no picture of half a stream then
    return id;
}

// Whatever is asked for while the player goes on from a keyframe wins.
static bool later_wins(const char *film, double seconds, uint32_t how, double want) {
    keeno_mpv_t id = play(film);
    hold = true;
    keeno_mpv_seek(id, 5, KEENO_MPV_SEEK_SCRUB);
    dispatch_semaphore_wait(following, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    keeno_mpv_seek(id, seconds, how);
    dispatch_semaphore_signal(go);
    usleep(800000);
    dispatch_semaphore_wait(go, DISPATCH_TIME_NOW); // if nobody took it
    keeno_mpv_snapshot_t s = now(id);
    keeno_mpv_destroy(id);
    bool good = fabs(s.time_pos - want) < 0.1 && !(s.flags & KEENO_MPV_SEEKING);
    if (!good) printf("asked for %.1f, at %.2f, seeking %d\n", want, s.time_pos, (s.flags & KEENO_MPV_SEEKING) != 0);
    return good;
}

// A skip right behind a scrub doesn't overtake it.
static bool in_order(const char *film) {
    keeno_mpv_t id = play(film);
    bool good = true;
    for (int i = 0; i < 40 && good; i++) {
        keeno_mpv_seek(id, 5, KEENO_MPV_SEEK_SCRUB);
        keeno_mpv_seek(id, -2, KEENO_MPV_SEEK_BY);
        good = false;
        for (int k = 0; k < 200 && !good; k++, usleep(10000)) {
            keeno_mpv_snapshot_t s = now(id);
            good = fabs(s.time_pos - 3) < 0.1 && !(s.flags & KEENO_MPV_SEEKING);
        }
    }
    if (!good) printf("skipped to 3.0, at %.2f\n", now(id).time_pos);
    keeno_mpv_destroy(id);
    return good;
}

// The picture at 5 s is not the one at 6 s, near as it is.
static bool old_picture_ignored(const char *film) {
    keeno_mpv_t id = play(film);
    pictures = 2; // the keyframe, and 5 s
    moves_on = id;
    keeno_mpv_seek(id, 5, KEENO_MPV_SEEK_SCRUB);
    usleep(800000);
    keeno_mpv_snapshot_t s = now(id);
    keeno_mpv_destroy(id);
    if (!moves_on && fabs(s.time_pos - 6) < 0.1) return true;
    printf("moved on to 6.0, at %.2f\n", s.time_pos);
    return false;
}

// A stream that can only be played on, of which half has come.
static bool stays_put(const char *film) {
    NSData *all = [NSData dataWithContentsOfFile:@(film)];
    int ends[2];
    if (pipe(ends)) return false;
    int in = ends[1];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        (void)write(in, all.bytes, all.length / 2);
    });
    char path[32];
    snprintf(path, sizeof path, "fd://%d", ends[0]);
    keeno_mpv_t id = play(path);
    bool good = true;
    // The second time as if the player had taken it for a film it can go anywhere in.
    for (int blind = 0; blind < 2; blind++) {
        if (blind) lookup(id, false)->can_scrub = true;
        keeno_mpv_event_t e;
        while (keeno_mpv_next_event(id, &e) == 1) {}
        keeno_mpv_seek(id, 7.5, KEENO_MPV_SEEK_SCRUB);
        if (!blind && now(id).time_pos > 5) good = (puts("says it goes where it can't"), false);
        if (blind && !sees(id, KEENO_MPV_EV_PLAYBACK_RESTART)) good = (puts("the app never hears that a scrub failed"), false);
        usleep(500000);
        keeno_mpv_snapshot_t s = now(id);
        if (s.time_pos > 5 || s.flags & KEENO_MPV_SEEKING) good = (printf("can't go to 7.5, but says %.2f, seeking %d\n", s.time_pos, (s.flags & KEENO_MPV_SEEKING) != 0), false);
    }
    keeno_mpv_destroy(id);
    return good;
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    following = dispatch_semaphore_create(0);
    go = dispatch_semaphore_create(0);
    bool good = later_wins(argv[1], -2, KEENO_MPV_SEEK_BY, 3);
    good = later_wins(argv[1], 2, KEENO_MPV_SEEK_TO, 2) && good;
    good = later_wins(argv[1], 6.5, KEENO_MPV_SEEK_SCRUB, 6.5) && good;
    good = in_order(argv[1]) && good;
    good = old_picture_ignored(argv[1]) && good;
    good = stays_put(argv[1]) && good;
    return !good;
}
