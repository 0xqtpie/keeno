// Checks what the player learns from the app's window. Built and run by a test in mpv_tests.blood, never
// part of the player. Shows nothing: the window stays off screen, and is only said to go full screen.
#include "keeno_mpv_layer.m"

static bool full_screen(keeno_mpv_t id) {
    keeno_mpv_snapshot_t s;
    keeno_mpv_snapshot(id, &s);
    return (s.flags & KEENO_MPV_FULLSCREEN) != 0;
}

int main(void) {
    @autoreleasepool {
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 320, 180) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
        NSWindow *other = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 320, 180) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
        window.releasedWhenClosed = other.releasedWhenClosed = NO;
        keeno_mpv_t id = 0;
        if (keeno_mpv_create(KEENO_MPV_SILENT, &id) < 0) return 2;
        KeenoPlayer *p = lookup(id, false);
        KeenoStage *stage = [[KeenoStage alloc] initWithHost:window];
        stage.onFullScreen = ^(BOOL full) { went_full_screen(p, full); };
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        bool good = !full_screen(id);
        [center postNotificationName:NSWindowDidEnterFullScreenNotification object:other];
        good = good && !full_screen(id);
        [center postNotificationName:NSWindowDidEnterFullScreenNotification object:window];
        good = good && full_screen(id);
        [center postNotificationName:NSWindowDidExitFullScreenNotification object:window];
        good = good && !full_screen(id);
        // Nobody listens any more once the player is gone.
        [stage detach];
        [center postNotificationName:NSWindowDidEnterFullScreenNotification object:window];
        good = good && !full_screen(id);
        [stage finish];
        keeno_mpv_destroy(id);
        if (!good) puts("the player got full screen wrong");
        return !good;
    }
}
