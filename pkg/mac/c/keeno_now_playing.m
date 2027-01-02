#include "keeno_now_playing.h"
#import <Foundation/Foundation.h>
#import <MediaPlayer/MediaPlayer.h>
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <unistd.h>

// One producer, the handlers on the main queue, and one consumer, the window's loop. Full, it drops what is
// pressed: thirty-one keys nobody answered won't be missed.
#define SLOTS 32u
static _Atomic uint32_t head, tail;
static _Atomic int32_t slots[SLOTS];
static _Atomic int wake_in = -1;
static int wake_out = -1;

static NSMutableArray<NSArray *> *targets; // pairs of a command and its handler's token

static void press(int32_t what) {
    uint32_t at = atomic_load_explicit(&tail, memory_order_relaxed);
    if (at - atomic_load_explicit(&head, memory_order_acquire) >= SLOTS) return;
    atomic_store_explicit(&slots[at % SLOTS], what, memory_order_relaxed);
    atomic_store_explicit(&tail, at + 1, memory_order_release);
    int fd = atomic_load(&wake_in);
    // A full pipe is readable already.
    if (fd >= 0) (void)!write(fd, "k", 1);
}

static void listen_for(MPRemoteCommand *command, int32_t what) {
    id token = [command addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        (void)event;
        press(what);
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    command.enabled = NO;
    if (token) [targets addObject:@[ command, token ]];
}

static void enable(BOOL on, BOOL follows) {
    for (NSArray *pair in targets) ((MPRemoteCommand *)pair[0]).enabled = on;
    if (on) MPRemoteCommandCenter.sharedCommandCenter.nextTrackCommand.enabled = follows;
}

static bool quiet_fd(int fd) {
    return fcntl(fd, F_SETFL, O_NONBLOCK) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0;
}

int32_t keeno_now_open(void) {
    if (wake_out >= 0) return wake_out;
    int ends[2];
    if (pipe(ends) != 0) return -1;
    if (!quiet_fd(ends[0]) || !quiet_fd(ends[1])) {
        close(ends[0]);
        close(ends[1]);
        return -1;
    }
    @autoreleasepool {
        wake_out = ends[0];
        atomic_store(&wake_in, ends[1]);
        targets = [NSMutableArray array];
        MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
        listen_for(center.playCommand, KEENO_NOW_PLAY);
        listen_for(center.pauseCommand, KEENO_NOW_PAUSE);
        listen_for(center.togglePlayPauseCommand, KEENO_NOW_TOGGLE);
        listen_for(center.nextTrackCommand, KEENO_NOW_NEXT);
        center.skipForwardCommand.preferredIntervals = @[ @10 ];
        center.skipBackwardCommand.preferredIntervals = @[ @10 ];
        listen_for(center.skipForwardCommand, KEENO_NOW_AHEAD);
        listen_for(center.skipBackwardCommand, KEENO_NOW_BACK);
    }
    return wake_out;
}

int32_t keeno_now_take(void) {
    if (wake_out < 0) return 0;
    uint32_t at = atomic_load_explicit(&head, memory_order_relaxed);
    if (at == atomic_load_explicit(&tail, memory_order_acquire)) {
        char gone[SLOTS];
        while (read(wake_out, gone, sizeof gone) > 0) {
        }
        // One pressed in between put its byte where it was just read.
        if (at == atomic_load_explicit(&tail, memory_order_acquire)) return 0;
    }
    int32_t what = atomic_load_explicit(&slots[at % SLOTS], memory_order_relaxed);
    atomic_store_explicit(&head, at + 1, memory_order_release);
    return what;
}

static NSString *text(const uint8_t *bytes, size_t len) {
    return len ? [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] : @"";
}

int32_t keeno_now_show(const uint8_t *title, size_t title_len, const uint8_t *artist, size_t artist_len,
                       double duration, double elapsed, double rate, uint32_t follows) {
    if (wake_out < 0) return 0;
    @autoreleasepool {
        NSString *name = text(title, title_len), *by = text(artist, artist_len);
        if (!name || !by) return 0;
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        info[MPMediaItemPropertyTitle] = name;
        if (by.length) info[MPMediaItemPropertyArtist] = by;
        if (isfinite(duration) && duration > 0) info[MPMediaItemPropertyPlaybackDuration] = @(duration);
        if (isfinite(elapsed) && elapsed >= 0) info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(elapsed);
        info[MPNowPlayingInfoPropertyPlaybackRate] = @(isfinite(rate) ? rate : 0.0);
        info[MPNowPlayingInfoPropertyMediaType] = @(MPNowPlayingInfoMediaTypeVideo);
        MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
        center.nowPlayingInfo = info;
        center.playbackState = rate > 0 ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
        enable(YES, follows != 0);
    }
    return 1;
}

int32_t keeno_now_clear(void) {
    if (wake_out < 0) return 0;
    @autoreleasepool {
        MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
        center.nowPlayingInfo = nil;
        center.playbackState = MPNowPlayingPlaybackStateStopped;
        enable(NO, NO);
    }
    return 1;
}

int32_t keeno_now_close(void) {
    if (wake_out < 0) return 0;
    keeno_now_clear();
    @autoreleasepool {
        for (NSArray *pair in targets) [(MPRemoteCommand *)pair[0] removeTarget:pair[1]];
        targets = nil;
    }
    int in = atomic_exchange(&wake_in, -1);
    if (in >= 0) close(in);
    close(wake_out);
    wake_out = -1;
    atomic_store(&head, 0);
    atomic_store(&tail, 0);
    return 1;
}
