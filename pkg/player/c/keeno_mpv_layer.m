// libmpv for Blood: one mpv core per player, an event thread that caches its state, and, for
// attached players, mpv's own Metal view placed behind the app's UI.
//
// How video gets behind the UI. mpv 0.42 ignores `wid` on macOS: vo=gpu-next always opens its own
// NSWindow, whose content holds a view backed by the CAMetalLayer that libplacebo draws into. So we
// let it, then move that view into `KeenoVideoView`, a clipped container below pkg/ui's transparent
// Metal view. mpv sizes its swapchain and picks its display from its window, so the emptied window
// stays alive: invisible, click-through, a child of the app's window, and exactly as big as the
// container. The window comes from mpv's documented `window-id` property.
//
// Picture in Picture moves mpv's view on, into a second `KeenoVideoView` in a floating panel of ours,
// and mpv's window with it: mpv stops drawing whenever that window is covered or on another space.
//
// Threads. mpv's video thread runs blocks on the main thread and waits for them while the core waits
// for it. The main thread must therefore never wait for an attached core: there, requests are
// asynchronous and state is read from the cache that the event thread fills.
#import "keeno_mpv_layer.h"

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <math.h>
#include <client.h> // libmpv
#include <objc/runtime.h>
#include <fcntl.h>
#include <libproc.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define MAX_PLAYERS 8
#define MAX_EVENTS 64
static const NSSize kMinMpvWindow = {160, 90}; // mpv ignores smaller frames
static const double kTeardownWaitS = 2.0;
static const double kPatienceS = 10.0; // how long a stream may be silent while the viewer waits for it

// ---------------------------------------------------------------- stream check

// What the address must still lead to for the film to go on.
typedef struct {
    bool playlist; // HLS or DASH: a small text that names the film's parts
    bool ranges;   // a server that can start in the middle of the film
    int64_t size;  // the film's in bytes, 0 if unknown
} Expected;

// Asks a film's address for its first bytes, to learn whether opening it again would work. It writes
// nothing down: the address may carry a token.
@interface KeenoCheck : NSObject <NSURLSessionDataDelegate> {
  @public
    _Atomic int answer; // 0 until known, then CHECK_GOOD or CHECK_BAD
  @private
    NSURLSession *_session;
    Expected _expected;
    NSMutableData *_heard; // on the session's queue only
}
@end

enum { CHECK_GOOD = 1, CHECK_BAD = 2 };
#define CHECK_BYTES 1024 // no film is shorter, and hardly an error message longer
static const NSUInteger kMostPlaylist = 64 * 1024; // it has said what it is long before

// Whether a 206 with this Content-Range has the bytes we asked for, out of something as big as the film.
static bool has_our_range(const char *range, int64_t size) {
    long long first = -1, last = -1, whole = -1;
    if (!range || strncasecmp(range, "bytes ", 6) || sscanf(range + 6, "%18lld-%18lld/%18lld", &first, &last, &whole) < 2) return false;
    if (first != 0 || last != CHECK_BYTES - 1) return false;
    // A server may leave the whole open, as "*", but not if it told us before.
    return whole < 0 ? size <= 0 && strchr(range, '*') : whole > last && whole >= size / 2;
}

@implementation KeenoCheck

- (instancetype)initWithAddress:(const char *)address expected:(Expected)expected seconds:(double)seconds {
    if (!(self = [super init])) return nil;
    _expected = expected;
    _heard = [NSMutableData new];
    NSURL *url = [NSURL URLWithString:@(address) ?: @""];
    if (!url) {
        answer = CHECK_BAD;
        return self;
    }
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.URLCache = nil;
    config.timeoutIntervalForRequest = config.timeoutIntervalForResource = seconds;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    if (!expected.playlist) [request setValue:[NSString stringWithFormat:@"bytes=0-%d", CHECK_BYTES - 1] forHTTPHeaderField:@"Range"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [request setValue:@"libmpv" forHTTPHeaderField:@"User-Agent"]; // as mpv will ask
    _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
    [[_session dataTaskWithRequest:request] resume];
    return self;
}

// Hangs up. The session keeps its delegate until then.
- (void)cancel { [_session invalidateAndCancel]; }

- (void)settle:(int)found {
    int none = 0;
    atomic_compare_exchange_strong(&answer, &none, found);
    [self cancel];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response
    completionHandler:(void (^)(NSURLSessionResponseDisposition))go_on {
    NSHTTPURLResponse *reply = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
    const NSInteger status = reply.statusCode;
    bool good = status == 200 || status == 206;
    if (!_expected.playlist) {
        // A page or a line of text that says why there is no film may come with a 200.
        NSString *kind = reply.MIMEType.lowercaseString;
        good = good && ![kind hasPrefix:@"text/"] && ![kind hasSuffix:@"json"] && ![kind hasSuffix:@"xml"];
        if (_expected.ranges) good = good && status == 206 && has_our_range([reply valueForHTTPHeaderField:@"Content-Range"].UTF8String, _expected.size);
        else if (status == 200 && reply.expectedContentLength >= 0) good = good && reply.expectedContentLength >= _expected.size / 2;
    }
    go_on(good ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
    if (!good) [self settle:CHECK_BAD];
}

// The rest, if the server sends the whole film, is not waited for. One that ends too soon is no film.
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    [_heard appendData:data];
    if (!_expected.playlist) {
        if (_heard.length >= CHECK_BYTES) [self settle:CHECK_GOOD];
        return;
    }
    // Playlists go by many types, also by text/plain, but each says what it is.
    if ((_heard.length >= 7 && !memcmp(_heard.bytes, "#EXTM3U", 7)) || memmem(_heard.bytes, _heard.length, "<MPD", 4)) [self settle:CHECK_GOOD];
    else if (_heard.length > kMostPlaylist) [self settle:CHECK_BAD];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error { [self settle:CHECK_BAD]; }

@end

static const double kNearS = 2.0; // on the scrub bar of a long film one point is more than this
static const double kNearlyOverS = 90; // enough to find the next episode, and for leaving during the credits
static const double kLeapS = 5; // no picture is this much later than the one before, or than the place asked for

// ------------------------------------------------------------------ video view

@interface KeenoVideoView : NSView
@property(nonatomic, copy) void (^onResize)(void);
@property(nonatomic, copy) void (^onLiveResize)(BOOL started);
@end

@implementation KeenoVideoView
- (NSView *)hitTest:(NSPoint)point { return nil; } // clicks belong to the UI above
- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    if (self.onResize) self.onResize();
}
- (void)viewWillStartLiveResize {
    [super viewWillStartLiveResize];
    if (self.onLiveResize) self.onLiveResize(YES);
}
- (void)viewDidEndLiveResize {
    [super viewDidEndLiveResize];
    if (self.onLiveResize) self.onLiveResize(NO);
}
@end

static bool is_mpv_window(NSWindow *window) {
    static const char *mpv_image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        if (dladdr((const void *)mpv_create, &info)) mpv_image = info.dli_fname;
    });
    for (Class c = object_getClass(window); mpv_image && c && c != NSWindow.class; c = class_getSuperclass(c)) {
        const char *image = class_getImageName(c);
        if (image && strcmp(image, mpv_image) == 0) return true;
    }
    return false;
}

static NSView *metal_subview(NSView *root) {
    for (NSView *v in root.subviews)
        if ([v.layer isKindOfClass:CAMetalLayer.class]) return v;
    return nil;
}

// The app window to play in: the first one whose content is drawn by a Metal view, as pkg/ui's is.
static NSWindow *find_host_window(void) {
    for (NSWindow *w in NSApp.windows)
        if (!is_mpv_window(w) && ![w isKindOfClass:NSPanel.class] && metal_subview(w.contentView)) return w;
    return nil;
}

// ---------------------------------------------------------- picture in picture

typedef enum { PipClose, PipReturn, PipTogglePause } PipAction;

static const NSWindowCollectionBehavior kPipSpaces =
    NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
static const CGFloat kPipWidth = 400, kPipMinWidth = 260, kPipMaxWidth = 720, kPipMargin = 20;

// Works on the first click, while another app is in front.
@interface KeenoPipButton : NSButton
@end

@implementation KeenoPipButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
@end

// Covers the floating window: drags it from anywhere, and shows its buttons while the pointer is inside.
@interface KeenoPipOverlay : NSView
@property(nonatomic, copy) void (^onAction)(PipAction action);
@property(nonatomic) BOOL paused;
@end

@implementation KeenoPipOverlay {
    NSView *_controls;
    KeenoPipButton *_playButton;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _controls = [[NSView alloc] initWithFrame:self.bounds];
    _controls.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _controls.wantsLayer = YES;
    _controls.layer.backgroundColor = [NSColor colorWithSRGBRed:0.043 green:0.039 blue:0.047 alpha:0.32].CGColor;
    _controls.alphaValue = 0;
    [self addSubview:_controls];
    CGFloat w = frame.size.width, h = frame.size.height, corner = 28, play = 44, inset = 10;
    [self addButton:PipClose size:corner at:NSMakePoint(inset, h - inset - corner) hold:NSViewMaxXMargin | NSViewMinYMargin];
    [self addButton:PipReturn size:corner at:NSMakePoint(w - inset - corner, h - inset - corner) hold:NSViewMinXMargin | NSViewMinYMargin];
    _playButton = [self addButton:PipTogglePause size:play at:NSMakePoint((w - play) / 2, (h - play) / 2)
                             hold:NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin];
    [self label:_playButton symbol:@"pause.fill" text:@"Pause" points:18];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                      options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                                        owner:self userInfo:nil]];
    return self;
}

- (KeenoPipButton *)addButton:(PipAction)action size:(CGFloat)size at:(NSPoint)origin hold:(NSAutoresizingMaskOptions)hold {
    KeenoPipButton *b = [[KeenoPipButton alloc] initWithFrame:NSMakeRect(origin.x, origin.y, size, size)];
    b.tag = action;
    b.target = self; // not retained
    b.action = @selector(pressed:);
    b.bordered = NO;
    b.imagePosition = NSImageOnly;
    b.contentTintColor = [NSColor colorWithWhite:1 alpha:0.92];
    b.autoresizingMask = hold;
    b.wantsLayer = YES;
    b.layer.cornerRadius = size / 2;
    b.layer.backgroundColor = [NSColor colorWithSRGBRed:0.043 green:0.039 blue:0.047 alpha:0.72].CGColor;
    b.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
    b.layer.borderWidth = 0.5;
    if (action == PipClose) [self label:b symbol:@"xmark" text:@"Close" points:12];
    if (action == PipReturn) [self label:b symbol:@"pip.exit" text:@"Return to Keeno" points:13];
    [_controls addSubview:b];
    return b;
}

- (void)label:(NSButton *)b symbol:(NSString *)symbol text:(NSString *)text points:(CGFloat)points {
    NSImageSymbolConfiguration *size = [NSImageSymbolConfiguration configurationWithPointSize:points weight:NSFontWeightSemibold];
    b.image = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:text] imageWithSymbolConfiguration:size];
    b.accessibilityLabel = text;
}

- (void)setPaused:(BOOL)paused {
    if (_paused == paused) return;
    _paused = paused;
    [self label:_playButton symbol:paused ? @"play.fill" : @"pause.fill" text:paused ? @"Play" : @"Pause" points:18];
}

- (void)pressed:(NSButton *)sender {
    if (self.onAction) self.onAction((PipAction)sender.tag);
}

- (void)showControls:(BOOL)shown {
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = shown ? 0.12 : 0.25;
        self->_controls.animator.alphaValue = shown ? 1 : 0;
    }];
}
- (void)mouseEntered:(NSEvent *)event { (void)event; [self showControls:YES]; }
- (void)mouseExited:(NSEvent *)event { (void)event; [self showControls:NO]; }

- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];
    return !hit || [hit isKindOfClass:KeenoPipButton.class] ? hit : self;
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
- (void)mouseDown:(NSEvent *)event { [self.window performWindowDragWithEvent:event]; }
@end

// Floats over every app and space, and never takes the keyboard. Being a panel, it is never mistaken
// for the app's window.
@interface KeenoPipWindow : NSPanel
@property(nonatomic, readonly) KeenoVideoView *box;
@property(nonatomic, readonly) KeenoPipOverlay *overlay;
@end

@implementation KeenoPipWindow
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithContentRect:frame
                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskResizable | NSWindowStyleMaskNonactivatingPanel
                              backing:NSBackingStoreBuffered defer:NO];
    if (!self) return nil;
    self.releasedWhenClosed = NO;
    self.title = @"Keeno";
    self.level = NSFloatingWindowLevel;
    self.collectionBehavior = kPipSpaces;
    self.hidesOnDeactivate = NO;
    self.canHide = NO; // hiding Keeno keeps the film
    self.excludedFromWindowsMenu = YES;
    self.restorable = NO;
    self.animationBehavior = NSWindowAnimationBehaviorNone;
    self.opaque = NO; // for the rounded corners
    self.backgroundColor = NSColor.clearColor;
    self.hasShadow = YES;

    NSView *root = self.contentView;
    root.wantsLayer = YES;
    root.layer.backgroundColor = [NSColor colorWithSRGBRed:0.043 green:0.039 blue:0.047 alpha:1].CGColor; // #0b0a0c
    root.layer.cornerRadius = 12;
    root.layer.cornerCurve = kCACornerCurveContinuous;
    root.layer.masksToBounds = YES;
    root.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
    root.layer.borderWidth = 0.5;
    _box = [[KeenoVideoView alloc] initWithFrame:root.bounds];
    _box.wantsLayer = YES;
    _box.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
    _box.layer.masksToBounds = YES;
    _box.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [root addSubview:_box];
    _overlay = [[KeenoPipOverlay alloc] initWithFrame:root.bounds];
    _overlay.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [root addSubview:_overlay];
    return self;
}
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Where the viewer last left the floating window, for every player until the app quits. Empty until
// they move or resize it. Main thread only.
static NSRect g_pip_frame;

// Gives `from` the film's shape, holding the corner nearest to the edge of `area` and staying inside it.
// It is at most `most` wide.
static NSRect pip_frame(NSRect from, CGFloat aspect, NSRect area, CGFloat most) {
    CGFloat w = round(MAX(kPipMinWidth, MIN(from.size.width, most))), h = round(w / aspect);
    CGFloat x = NSMidX(from) > NSMidX(area) ? NSMaxX(from) - w : NSMinX(from);
    CGFloat y = NSMidY(from) > NSMidY(area) ? NSMaxY(from) - h : NSMinY(from);
    return NSMakeRect(MAX(NSMinX(area), MIN(x, NSMaxX(area) - w)), MAX(NSMinY(area), MIN(y, NSMaxY(area) - h)), w, h);
}

// The screen that shows the middle of `frame`, or nil.
static NSScreen *screen_under(NSRect frame) {
    for (NSScreen *s in NSScreen.screens)
        if (NSPointInRect(NSMakePoint(NSMidX(frame), NSMidY(frame)), s.frame)) return s;
    return nil;
}

// Main thread only.
@interface KeenoStage : NSObject
@property(nonatomic, readonly) BOOL onScreen;
@property(nonatomic, copy) void (^onPip)(PipAction action); // after the stage has acted on it
@property(nonatomic, copy) void (^onFullScreen)(BOOL full); // however the window got there
@end

@implementation KeenoStage {
    __weak NSWindow *_host;
    __weak NSWindow *_previousKey;
    KeenoVideoView *_container; // in the app's window
    KeenoVideoView *_box;       // where the video is: `_container`, or the one in `_pip`
    KeenoPipWindow *_pip;       // nil unless in Picture in Picture
    NSRect _pipPlaced;          // where we last put `_pip`; anywhere else, the viewer did
    CGFloat _pipAspect;
    BOOL _pipResizing;
    NSVisualEffectView *_frost; // behind the app's controls, over the video
    NSWindow *_mpvWindow;
    NSWindowCollectionBehavior _mpvSpaces; // its own, for when it is in the app's window
    __weak NSWindow *_stray; // hidden, and not adopted yet
    NSView *_video; // mpv's view, backed by its Metal layer
    NSImage *_appIcon;
    NSMutableArray *_observers;
    NSUInteger _animation; // of the newest move still running, else 0
    NSUInteger _moves;
    NSUInteger _frostChanges;
    NSSize _moveSize;
    CGFloat _aspect;
    BOOL _playing, _paused, _frostShown;
    BOOL _closed;
}

- (instancetype)initWithHost:(NSWindow *)host {
    if (!(self = [super init])) return nil;
    _host = host;
    _appIcon = NSApp.applicationIconImage;
    NSView *root = host.contentView;
    _container = [[KeenoVideoView alloc] initWithFrame:root.bounds];
    _container.wantsLayer = YES;
    _container.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
    _container.layer.backgroundColor = NSColor.blackColor.CGColor;
    _container.layer.cornerCurve = kCACornerCurveContinuous;
    _container.layer.masksToBounds = YES;
    _container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _container.hidden = YES; // until a file plays
    __weak KeenoStage *weak = self;
    _container.onResize = ^{ [weak layoutVideo]; };
    [root addSubview:_container positioned:NSWindowBelow relativeTo:metal_subview(root)];
    _box = _container;

    // mpv resizes and updates its window before ordering it in, so it is never seen.
    _observers = [NSMutableArray array];
    for (NSNotificationName name in @[ NSWindowDidResizeNotification, NSWindowDidUpdateNotification ]) {
        [_observers addObject:[NSNotificationCenter.defaultCenter
                                  addObserverForName:name object:nil queue:nil
                                          usingBlock:^(NSNotification *n) { [weak hideStray:n.object]; }]];
    }
    for (NSNotificationName name in @[ NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification ]) {
        const BOOL full = [name isEqualToString:NSWindowDidEnterFullScreenNotification];
        [_observers addObject:[NSNotificationCenter.defaultCenter
                                  addObserverForName:name object:host queue:nil
                                          usingBlock:^(NSNotification *n) { (void)n; [weak wentFullScreen:full]; }]];
    }
    return self;
}

- (BOOL)onScreen { return _mpvWindow != nil; }

- (void)hideStray:(NSWindow *)window {
    if (window == _host || window == _mpvWindow || window.alphaValue == 0.0 || !is_mpv_window(window)) return;
    _stray = window;
    _previousKey = NSApp.keyWindow;
    window.alphaValue = 0.0;
    window.ignoresMouseEvents = YES;
    window.hasShadow = NO;
    window.excludedFromWindowsMenu = YES;
    window.collectionBehavior |= NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorTransient;
}

// `wid` is only compared: mpv may already have closed that window.
- (void)adoptWindowId:(int64_t)wid {
    NSWindow *host = _host;
    if (_closed || !host) return;
    if ((int64_t)(__bridge void *)_mpvWindow != wid) {
        NSWindow *found = nil;
        for (NSWindow *w in NSApp.windows)
            if ((int64_t)(__bridge void *)w == wid) found = w;
        NSView *video = found ? metal_subview(found.contentView) : nil;
        if (!video) return;
        [self hideStray:found];
        [self releaseMpvWindow];
        _mpvWindow = found;
        _mpvSpaces = found.collectionBehavior;
        _video = video;
        ((CAMetalLayer *)video.layer).wantsExtendedDynamicRangeContent = YES;
        video.autoresizingMask = NSViewNotSizable; // -layoutVideo places it
        [_box addSubview:video];
        [self tieMpvWindow];
        if (found.isKeyWindow) [(_previousKey ?: host) makeKeyWindow];
    }
    // mpv puts its own icon in the Dock each time it configures video.
    if (NSApp.applicationIconImage != _appIcon) NSApp.applicationIconImage = _appIcon;
    [self layoutVideo];
}

// mpv's window follows the video, at the same level and on the same spaces.
- (void)tieMpvWindow {
    NSWindow *home = _box.window;
    if (!_mpvWindow || !home) return;
    if (_mpvWindow.parentWindow != home) {
        [_mpvWindow.parentWindow removeChildWindow:_mpvWindow];
        [home addChildWindow:_mpvWindow ordered:NSWindowAbove];
    }
    _mpvWindow.level = home.level;
    _mpvWindow.canHide = home.canHide;
    _mpvWindow.collectionBehavior = _pip ? kPipSpaces : _mpvSpaces;
}

- (void)setPlaying:(BOOL)playing {
    _playing = playing;
    [self showBox];
}

- (void)showBox {
    _container.hidden = !_playing || _pip;
    _pip.box.hidden = !_playing;
    if (_frost) _frost.hidden = !_frostShown || _pip;
}

- (void)setPaused:(BOOL)paused {
    _paused = paused;
    _pip.overlay.paused = paused;
}

- (NSRect)fromTopLeft:(NSRect)r {
    NSView *root = _host.contentView;
    if (!root.isFlipped) r.origin.y = root.bounds.size.height - r.origin.y - r.size.height;
    return r;
}

// Keeps a view's distance to the window edges it is nearest to.
- (NSAutoresizingMaskOptions)holdNearestCorner:(NSRect)frame {
    NSRect all = _host.contentView.bounds;
    return (NSMidX(frame) > NSMidX(all) ? NSViewMinXMargin : NSViewMaxXMargin) |
           (NSMidY(frame) > NSMidY(all) ? NSViewMinYMargin : NSViewMaxYMargin);
}

// pkg/ui can only blur what it drew itself, so AppKit blurs the video for it.
- (void)frost:(NSRect)topLeft radius:(CGFloat)radius shown:(BOOL)shown {
    NSView *root = _host.contentView;
    if (!root || _closed || (!shown && !_frost)) return;
    if (!_frost) {
        _frost = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
        _frost.material = NSVisualEffectMaterialHUDWindow;
        _frost.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        _frost.state = NSVisualEffectStateActive;
        _frost.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
        _frost.autoresizingMask = NSViewWidthSizable | (root.isFlipped ? NSViewMinYMargin : NSViewMaxYMargin);
        _frost.wantsLayer = YES;
        _frost.layer.cornerCurve = kCACornerCurveContinuous;
        _frost.layer.masksToBounds = YES;
        _frost.alphaValue = 0;
        [root addSubview:_frost positioned:NSWindowAbove relativeTo:_container];
    }
    _frostShown = shown;
    if (shown) {
        _frost.frame = [self fromTopLeft:topLeft];
        _frost.layer.cornerRadius = radius;
        _frost.hidden = _pip != nil; // nothing to blur while the video is elsewhere
    }
    NSUInteger change = ++_frostChanges;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = shown ? 0.12 : 0.2;
        self->_frost.animator.alphaValue = shown ? 1 : 0;
    } completionHandler:^{
        // A hidden view costs the window server nothing; a transparent one still blurs.
        if (!shown && self->_frostChanges == change) self->_frost.hidden = YES;
    }];
}

// At rest, video and swapchain are exactly the size of their box. While the box changes size they stay
// at `_moveSize` and are scaled instead: changing the layer's size under a running swapchain shows
// cropped frames. Scaling follows the picture inside the black bars, so neither end jumps.
- (void)layoutVideo {
    NSSize box = _box.bounds.size;
    CATransform3D scale = CATransform3DIdentity;
    if (!_animation && !_pipResizing) {
        [self fitMpvWindowTo:_box.frame];
        _video.frame = _box.bounds;
    } else {
        NSSize full = _moveSize;
        _video.frame = NSMakeRect(0, 0, full.width, full.height);
        CGFloat aspect = _aspect > 0 ? _aspect : full.width / full.height;
        CGFloat pw = MIN(full.width, full.height * aspect), ph = pw / aspect;
        CGFloat k = MIN(box.width / pw, box.height / ph);
        scale = CATransform3DMakeAffineTransform(
            CGAffineTransformMake(k, 0, 0, k, (box.width - k * full.width) / 2, (box.height - k * full.height) / 2));
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _box.layer.sublayerTransform = scale;
    [CATransaction commit];
}

// `frame` is one for the box.
- (void)fitMpvWindowTo:(NSRect)frame {
    NSWindow *home = _box.window;
    if (!home || !_mpvWindow || _closed) return;
    NSRect r = [home convertRectToScreen:[_box.superview convertRect:frame toView:nil]];
    r.size.width = MAX(r.size.width, kMinMpvWindow.width);
    r.size.height = MAX(r.size.height, kMinMpvWindow.height);
    if (!NSEqualRects(r, _mpvWindow.frame)) [_mpvWindow setFrame:r display:NO];
}

// `aspect` is the film's width over height, or 0.
- (void)moveTo:(NSRect)topLeft radius:(CGFloat)radius aspect:(CGFloat)aspect animated:(BOOL)animated {
    NSView *root = _host.contentView;
    if (!root || _closed) return;
    BOOL fills = topLeft.size.width <= 0 || topLeft.size.height <= 0;
    NSRect to = root.bounds;
    if (!fills) to = [self fromTopLeft:topLeft];
    _container.autoresizingMask = fills ? NSViewWidthSizable | NSViewHeightSizable : [self holdNearestCorner:to];
    CALayer *layer = _container.layer;
    layer.zPosition = fills ? 0 : 1; // a Mini-Player floats over the UI, which still gets its clicks
    NSUInteger move = ++_moves;
    if (!animated || _container.hidden) {
        _animation = 0;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _container.frame = to;
        layer.cornerRadius = radius;
        [CATransaction commit];
        [self layoutVideo];
        return;
    }
    // Resize the swapchain once, at whichever end is larger, so video is only ever scaled down.
    NSSize now = _animation ? _moveSize : _container.frame.size;
    _animation = move;
    _aspect = aspect;
    _moveSize = now;
    if (to.size.width * to.size.height > now.width * now.height) {
        _moveSize = to.size;
        [self fitMpvWindowTo:to];
    }
    [self layoutVideo];
    CAMediaTimingFunction *ease = [CAMediaTimingFunction functionWithControlPoints:0.2:0.8:0.2:1.0];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.32;
        ctx.timingFunction = ease;
        self->_container.animator.frame = to;
        CABasicAnimation *round = [CABasicAnimation animationWithKeyPath:@"cornerRadius"];
        round.fromValue = @(layer.presentationLayer ? layer.presentationLayer.cornerRadius : layer.cornerRadius);
        round.duration = ctx.duration;
        round.timingFunction = ease;
        layer.cornerRadius = radius;
        [layer addAnimation:round forKey:@"cornerRadius"];
    } completionHandler:^{
        if (self->_animation != move) return; // a newer move took over
        self->_animation = 0;
        [self layoutVideo];
    }];
}

// ---- Picture in Picture. `aspect` is the film's width over height, or 0 while unknown.

- (void)enterPip:(CGFloat)aspect {
    NSWindow *host = _host;
    if (_closed || !host) return;
    if (_pip) {
        [_pip orderFrontRegardless];
        return;
    }
    NSScreen *screen = NSIsEmptyRect(g_pip_frame) ? nil : screen_under(g_pip_frame);
    NSRect from = g_pip_frame;
    if (!screen) {
        screen = host.screen ?: NSScreen.mainScreen;
        NSRect area = screen.visibleFrame;
        from = NSMakeRect(NSMaxX(area) - kPipMargin - kPipWidth, NSMinY(area) + kPipMargin, kPipWidth, 0);
    }
    _pip = [[KeenoPipWindow alloc] initWithFrame:from];
    __weak KeenoStage *weak = self;
    _pip.box.onResize = ^{ [weak layoutVideo]; };
    _pip.box.onLiveResize = ^(BOOL started) { [weak pipResizing:started]; };
    _pip.overlay.onAction = ^(PipAction action) { [weak pipPressed:action]; };
    _pip.overlay.paused = _paused;
    _pipAspect = 0;
    [self shapePip:aspect > 0 ? aspect : 16.0 / 9.0 from:from on:screen];

    // A window must be on screen before mpv's can be its child.
    _pip.alphaValue = 0;
    [_pip orderFrontRegardless];
    [self moveVideoTo:_pip.box];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.18;
        self->_pip.animator.alphaValue = 1;
    }];
}

- (void)leavePip {
    KeenoPipWindow *pip = _pip;
    if (!pip) return;
    [self rememberPip];
    _pip = nil;
    _pipResizing = NO;
    [self moveVideoTo:_container];
    [pip orderOut:nil];
    // One of its buttons may still be handling the click that led here.
    dispatch_async(dispatch_get_main_queue(), ^{ [pip close]; });
}

- (void)moveVideoTo:(KeenoVideoView *)box {
    _moves++; // a Mini-Player move still running ends without us
    _animation = 0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _box = box;
    if (_video) [box addSubview:_video];
    [self tieMpvWindow];
    [self showBox];
    [self layoutVideo];
    [CATransaction commit];
}

- (void)rememberPip {
    if (!NSEqualRects(_pip.frame, _pipPlaced)) g_pip_frame = _pip.frame;
}

- (void)shapePip:(CGFloat)aspect from:(NSRect)from on:(NSScreen *)screen {
    aspect = MAX(0.5, MIN(aspect, 2.8)); // beyond these the buttons no longer fit, so there are bars
    if (fabs(aspect - _pipAspect) < 0.001) return;
    _pipAspect = aspect;
    NSRect area = screen ? screen.visibleFrame : from;
    CGFloat most = MAX(kPipMinWidth, MIN(kPipMaxWidth, area.size.height * 0.8 * aspect));
    _pipPlaced = pip_frame(from, aspect, area, most);
    _pip.minSize = NSMakeSize(kPipMinWidth, kPipMinWidth / aspect);
    _pip.maxSize = NSMakeSize(most, most / aspect);
    _pip.aspectRatio = NSMakeSize(aspect, 1);
    [_pip setFrame:_pipPlaced display:YES];
    _pipPlaced = _pip.frame;
}

// The next film may have another shape.
- (void)fitPipToAspect:(CGFloat)aspect {
    if (!_pip || !(aspect > 0)) return;
    [self rememberPip];
    [self shapePip:aspect from:_pip.frame on:_pip.screen ?: _host.screen];
}

// Scales the picture while an edge is dragged, and resizes the swapchain once at the end.
- (void)pipResizing:(BOOL)started {
    if (!_pip) return;
    _moveSize = _box.bounds.size;
    _aspect = _pipAspect;
    _pipResizing = started;
    [self layoutVideo];
}

- (void)pipPressed:(PipAction)action {
    if (action != PipTogglePause) [self leavePip];
    if (action == PipReturn) {
        NSWindow *host = _host;
        [NSApp activate];
        if (host.miniaturized) [host deminiaturize:nil];
        [host makeKeyAndOrderFront:nil];
    }
    if (self.onPip) self.onPip(action);
}

- (void)wentFullScreen:(BOOL)full {
    if (!_closed && self.onFullScreen) self.onFullScreen(full);
}

- (void)toggleFullScreen {
    if (!_closed) [_host toggleFullScreen:nil];
}

// First half of closing: the app's window is clean at once, while mpv still owns its view.
- (void)detach {
    [self leavePip];
    _closed = YES;
    [_container removeFromSuperview];
    [_frost removeFromSuperview];
    _frost = nil;
    [_mpvWindow.parentWindow removeChildWindow:_mpvWindow];
}

// Second half, once mpv has closed its window. Leaves nothing that must be freed on the main thread.
- (void)finish {
    for (id o in _observers) [NSNotificationCenter.defaultCenter removeObserver:o];
    _observers = nil;
    if (!_mpvWindow && (_mpvWindow = _stray)) _video = metal_subview(_mpvWindow.contentView);
    [self releaseMpvWindow];
    _container = _box = nil;
}

// mpv 0.42 never frees its Window, View or Metal layer:
// they and the object that owns them retain each other. Taking the layer off frees its frame buffers
// (about 200 MB at 4K HDR); what stays behind is under 2 KB.
- (void)releaseMpvWindow {
    NSWindow *window = _mpvWindow;
    NSView *video = _video;
    _mpvWindow = nil;
    _video = nil;
    if (!window) return;
    Ivar ivar = class_getInstanceVariable(object_getClass(window), "common");
    id owner = ivar ? object_getIvar(window, ivar) : nil;
    [video removeFromSuperview];
    video.layer = nil;
    video.wantsLayer = NO;
    for (NSString *setter in @[ @"setLayer:", @"setWindow:" ]) {
        SEL clear = NSSelectorFromString(setter);
        if ([owner respondsToSelector:clear]) ((void (*)(id, SEL, id))[owner methodForSelector:clear])(owner, clear, nil);
    }
}
@end

// --------------------------------------------------------------------- players

@interface KeenoPlayer : NSObject {
  @public
    mpv_handle *mpv;
    KeenoStage *stage; // nil when headless
    pthread_t event_thread;

    pthread_mutex_t mu; // guards everything below
    pthread_cond_t idle;
    unsigned calls; // API calls using `mpv` right now
    bool closing;
    keeno_mpv_snapshot_t state;
    char *text[KEENO_MPV_TEXT_COUNT];
    keeno_mpv_event_t events[MAX_EVENTS];
    unsigned event_head, event_n;
    int wake[2]; // a pipe that holds one byte while events are unread
    bool nearly_over; // announced for this file
    double sub_scale;
    bool ass_override;
    char *audio;      // the filter graph asked for, NULL when none
    char *look_ahead; // the switchable look-ahead graph still in mpv's chain, or NULL
    bool look_ahead_on;
    char *chain; // the `af` value last sent, NULL when none

    // Bringing back a stream that went silent: see "silent streams".
    char *url;       // the film, NULL when there is none
    bool web;        // it comes over the web
    double patience; // seconds
    bool loaded;     // mpv has opened the file it was last given
    bool replacing;  // we asked for the film again, and the old file hasn't ended yet
    bool recovering; // the film was asked for again, and doesn't play yet
    bool lost;       // that was refused, and the next try is due later
    bool now;        // the viewer wants the next try at once
    bool given_up;   // until the viewer does something
    bool late;       // the viewer has waited long enough to be told
    bool told;       // the app was told that the film failed
    bool seen;       // the app knows that the film opened
    bool checked;    // `cannot_move` is known for this opening
    bool cannot_move; // the server can't start in the middle of the film
    bool playlist;    // the film is HLS or DASH; known with `cannot_move`, as is the next
    int64_t size;     // the film's in bytes, 0 if mpv doesn't know
    KeenoCheck *check; // while we ask whether opening the film again would work, else nil
    double length;    // the film's when it opened, NaN if mpv didn't know
    unsigned tries;
    double tried_at;    // where in the film the last one was
    double stuck_since; // on `clock_now`, as the next two; 0 while nothing is waited for
    double heard_at, looked_at;
    uint64_t heard; // `bytes_received` at `heard_at`
    // Going where the viewer dragged. In a film where that is possible all seeks are sent under the
    // lock, and to mpv's queue: a call that waits for mpv could overtake them. So the last one wins.
    double scrub_to;     // from KEENO_MPV_SEEK_SCRUB until it shows, else NaN
    bool exact_due;      // only its keyframe was asked for so far
    uint64_t scrub;      // number of the last one, which its requests carry
    unsigned unanswered; // how many of them mpv still has to read
    bool begun;          // mpv has set off for the last of them: the next picture is from there
    bool idle_seen;      // the last time we looked, mpv was going nowhere
    double left_behind;  // the place asked for, which mpv may still report once after arriving elsewhere, else NaN
    bool can_scrub;      // mpv can go anywhere in this film, and not only within its cache
    // Telling the film's end from a failure that mpv takes for it: see "false ends".
    double place;     // where the film last played
    double goal;      // where it was asked to go, until it has played there for a second, else NaN
    double goal_from; // since where it has played on without a leap, NaN if it hasn't
    bool stream_error; // mpv complained about the stream since the film was opened
    bool ending;       // mpv says the film is over, which is still to be judged
    bool ended;        // it was, and rightly so
    bool cut;          // it wasn't: the film is to be opened again before it can go on
    bool resume;       // and the viewer wants it to play then, though mpv has paused it
}
@end

@implementation KeenoPlayer
- (instancetype)init {
    if (!(self = [super init])) return nil;
    pthread_mutex_init(&mu, NULL);
    pthread_cond_init(&idle, NULL);
    if (pipe(wake) != 0) return nil;
    for (int i = 0; i < 2; i++) {
        fcntl(wake[i], F_SETFD, FD_CLOEXEC);
        fcntl(wake[i], F_SETFL, O_NONBLOCK);
    }
    sub_scale = 1.0;
    patience = kPatienceS;
    scrub_to = left_behind = goal = goal_from = NAN;
    state = (keeno_mpv_snapshot_t){.time_pos = NAN, .duration = NAN, .fps = NAN, .volume = NAN,
                                   .sub_delay = 0, .sub_scale = 1, .speed = 1, .cache_percent = 100,
                                   .flags = KEENO_MPV_IDLE | KEENO_MPV_SUB_VISIBLE};
    return self;
}
- (void)dealloc {
    for (int i = 0; i < KEENO_MPV_TEXT_COUNT; i++) free(text[i]);
    free(audio);
    free(look_ahead);
    free(chain);
    free(url);
    for (int i = 0; i < 2; i++) if (wake[i] > 0) close(wake[i]);
    pthread_cond_destroy(&idle);
    pthread_mutex_destroy(&mu);
}
@end

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static KeenoPlayer *g_players[MAX_PLAYERS];
static uint32_t g_generation[MAX_PLAYERS];

static KeenoPlayer *lookup(keeno_mpv_t id, bool take) {
    uint64_t slot = (id & 0xff) - 1;
    if (slot >= MAX_PLAYERS) return nil;
    pthread_mutex_lock(&g_mu);
    KeenoPlayer *p = g_generation[slot] == (uint32_t)(id >> 8) ? g_players[slot] : nil;
    if (p && take) g_players[slot] = nil;
    pthread_mutex_unlock(&g_mu);
    return p;
}

static keeno_mpv_t enroll(KeenoPlayer *p) {
    keeno_mpv_t id = 0;
    pthread_mutex_lock(&g_mu);
    for (uint64_t i = 0; i < MAX_PLAYERS && !id; i++) {
        if (g_players[i]) continue;
        g_players[i] = p;
        id = (uint64_t)++g_generation[i] << 8 | (i + 1);
    }
    pthread_mutex_unlock(&g_mu);
    return id;
}

// Keeps `mpv` alive until end_call. Nil when `p` is nil or closing.
static KeenoPlayer *begin_call_on(KeenoPlayer *p) {
    if (!p) return nil;
    pthread_mutex_lock(&p->mu);
    bool ok = !p->closing;
    if (ok) p->calls++;
    pthread_mutex_unlock(&p->mu);
    return ok ? p : nil;
}

static KeenoPlayer *begin_call(keeno_mpv_t id) { return begin_call_on(lookup(id, false)); }

static int32_t end_call(KeenoPlayer *p, int32_t result) {
    pthread_mutex_lock(&p->mu);
    if (--p->calls == 0) pthread_cond_broadcast(&p->idle);
    pthread_mutex_unlock(&p->mu);
    return result;
}

// Failures of these requests are expected and not reported.
#define QUIET_REQUEST 1
#define FIRST_SCRUB 2 // from here on they belong to scrubs, see `scrub`

// Routes a look-ahead graph's output from its filters or from its untouched input. Fails harmlessly
// while no audio plays; mpv reports MPV_EVENT_AUDIO_RECONFIG once it does, and we ask again.
static void route_look_ahead(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    bool held = p->look_ahead != NULL, on = p->look_ahead_on;
    pthread_mutex_unlock(&p->mu);
    const char *args[] = {"af-command", "keeno", "map", on ? "1" : "0", "astreamselect", NULL};
    if (held) (void)mpv_command_async(p->mpv, QUIET_REQUEST, args);
}

static bool must_not_wait(KeenoPlayer *p) { return p->stage && pthread_main_np(); }

static void on_main(dispatch_block_t block) {
    if (pthread_main_np()) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

// ---------------------------------------------------------------- event thread

enum { AS_DOUBLE, AS_INT, AS_FLAG, AS_TRACK, AS_TEXT };

static const struct {
    const char *name;
    int kind;
    size_t at; // offset in the snapshot, flag bit, or text index
    double missing;
} kWatched[] = {
#define FIELD(f) offsetof(keeno_mpv_snapshot_t, f)
    {"time-pos", AS_DOUBLE, FIELD(time_pos), NAN},
    {"duration", AS_DOUBLE, FIELD(duration), NAN},
    {"container-fps", AS_DOUBLE, FIELD(fps), NAN},
    {"volume", AS_DOUBLE, FIELD(volume), NAN},
    {"sub-delay", AS_DOUBLE, FIELD(sub_delay), 0},
    {"sub-scale", AS_DOUBLE, FIELD(sub_scale), 1},
    {"speed", AS_DOUBLE, FIELD(speed), 1},
    {"video-params/aspect", AS_DOUBLE, FIELD(video_aspect), 0},
    {"video-params/dw", AS_INT, FIELD(width), 0},
    {"video-params/dh", AS_INT, FIELD(height), 0},
    {"cache-buffering-state", AS_INT, FIELD(cache_percent), 100},
    {"current-tracks/audio/id", AS_INT, FIELD(audio_track), 0},
    {"current-tracks/sub/id", AS_INT, FIELD(sub_track), 0},
    {"pause", AS_FLAG, KEENO_MPV_PAUSED, 0},
    {"eof-reached", AS_FLAG, KEENO_MPV_EOF, 0},
    {"seeking", AS_FLAG, KEENO_MPV_SEEKING, 0},
    {"paused-for-cache", AS_FLAG, KEENO_MPV_BUFFERING, 0},
    {"idle-active", AS_FLAG, KEENO_MPV_IDLE, 0},
    {"mute", AS_FLAG, KEENO_MPV_MUTED, 0},
    {"sub-visibility", AS_FLAG, KEENO_MPV_SUB_VISIBLE, 1},
    {"track-list", AS_TEXT, KEENO_MPV_TEXT_TRACKS, 0},
    {"hwdec-current", AS_TEXT, KEENO_MPV_TEXT_HWDEC, 0},
    {"current-vo", AS_TEXT, KEENO_MPV_TEXT_VO, 0},
    {"af", AS_TEXT, KEENO_MPV_TEXT_AF, 0},
    {"chapter-list", AS_TEXT, KEENO_MPV_TEXT_CHAPTERS, 0},
    {"sub-ass-override", AS_TEXT, KEENO_MPV_TEXT_SUB_ASS, 0},
#undef FIELD
};
#define WATCHED_N (sizeof kWatched / sizeof *kWatched)

static mpv_format watch_format(int kind) {
    return kind == AS_DOUBLE ? MPV_FORMAT_DOUBLE : kind == AS_INT ? MPV_FORMAT_INT64
         : kind == AS_FLAG   ? MPV_FORMAT_FLAG   : MPV_FORMAT_STRING;
}

static void push_event_locked(KeenoPlayer *p, uint32_t kind, int32_t detail, int32_t error) {
    if (kind == KEENO_MPV_EV_PROPERTY_CHANGED) {
        for (unsigned i = 0; i < p->event_n; i++)
            if (p->events[(p->event_head + i) % MAX_EVENTS].kind == kind) return;
    }
    if (p->event_n == MAX_EVENTS) {
        p->event_head = (p->event_head + 1) % MAX_EVENTS;
        p->event_n--;
        p->state.events_dropped++;
    }
    if (p->event_n == 0) (void)write(p->wake[1], "", 1);
    p->events[(p->event_head + p->event_n++) % MAX_EVENTS] = (keeno_mpv_event_t){kind, detail, error};
}

static void push_event(KeenoPlayer *p, uint32_t kind, int32_t detail, int32_t error) {
    pthread_mutex_lock(&p->mu);
    push_event_locked(p, kind, detail, error);
    pthread_mutex_unlock(&p->mu);
}

// Values that belong to the open file rather than to the player.
static bool of_the_film(int kind, size_t at) {
    return kind == AS_INT || (kind == AS_TEXT && (at == KEENO_MPV_TEXT_TRACKS || at == KEENO_MPV_TEXT_CHAPTERS)) ||
           (kind == AS_DOUBLE && (at == offsetof(keeno_mpv_snapshot_t, time_pos) || at == offsetof(keeno_mpv_snapshot_t, duration) ||
                                  at == offsetof(keeno_mpv_snapshot_t, fps) || at == offsetof(keeno_mpv_snapshot_t, video_aspect)));
}

static void try_afresh_locked(KeenoPlayer *p);
static uint32_t shown_flags_locked(KeenoPlayer *p);

// Rides on the position updates that come anyway, so that nobody needs a timer. A live stream's end
// moves along with it: without the extra minute one could announce its end again and again.
static void watch_for_end_locked(KeenoPlayer *p) {
    const double left = p->state.duration - (isnan(p->goal) ? p->state.time_pos : p->goal); // NaN, which changes nothing, while either is unknown
    if (left > kNearlyOverS + 60) p->nearly_over = false;
    if (left > kNearlyOverS || isnan(left) || p->nearly_over) return;
    p->nearly_over = true;
    push_event_locked(p, KEENO_MPV_EV_NEARLY_OVER, 0, 0);
}

// Takes note of a new position, and returns whether to believe it: after a seek that failed mpv goes to
// the film's last picture.
static bool follow_locked(KeenoPlayer *p, double at) {
    const bool late = fabs(at - p->left_behind) < 0.001;
    p->left_behind = NAN;
    if (late) return false;
    if (!p->ending && !(p->state.flags & (KEENO_MPV_EOF | KEENO_MPV_SEEKING))) {
        const double played = at - p->goal_from;
        if (played > 1 && played < kLeapS) p->goal = NAN;
        else if (!(played >= 0 && played < kLeapS)) p->goal_from = at;
        if (isnan(p->goal)) p->place = at;
    }
    return isnan(p->goal) || at <= p->goal + kLeapS;
}

static void property_changed(KeenoPlayer *p, uint64_t index, const mpv_event_property *prop) {
    if (index >= WATCHED_N) return;
    const size_t at = kWatched[index].at;
    const int kind = kWatched[index].kind;
    const void *data = prop->format == watch_format(kind) ? prop->data : NULL;
    char *field = (char *)&p->state + at;
    pthread_mutex_lock(&p->mu);
    // Between two openings of one film, and after the last, mpv knows nothing about it, but the viewer's
    // place, its length and its tracks are what they were.
    if ((p->recovering || p->told) && of_the_film(kind, at) && (!data || !p->loaded)) {
        pthread_mutex_unlock(&p->mu);
        return;
    }
    if (field == (char *)&p->state.time_pos && kind == AS_DOUBLE && data && !follow_locked(p, *(const double *)data)) {
        pthread_mutex_unlock(&p->mu);
        return;
    }
    if (kind == AS_DOUBLE) {
        *(double *)field = data ? *(const double *)data : kWatched[index].missing;
        if (field == (char *)&p->state.time_pos) watch_for_end_locked(p);
    } else if (kind == AS_INT) {
        *(int64_t *)field = data ? *(const int64_t *)data : (int64_t)kWatched[index].missing;
    } else if (kind == AS_FLAG) {
        bool on = data ? *(const int *)data != 0 : kWatched[index].missing != 0;
        p->state.flags = on ? p->state.flags | (uint32_t)at : p->state.flags & ~(uint32_t)at;
        if (at == KEENO_MPV_EOF) {
            p->ending = on;
            if (!on) p->ended = false;
        }
    } else {
        free(p->text[at]);
        p->text[at] = data ? strdup(*(char *const *)data) : NULL;
        if (at == KEENO_MPV_TEXT_TRACKS) p->state.tracks_rev++;
        if (at == KEENO_MPV_TEXT_CHAPTERS) p->state.chapters_rev++;
    }
    if (field != (char *)&p->state.time_pos || kind != AS_DOUBLE) push_event_locked(p, KEENO_MPV_EV_PROPERTY_CHANGED, 0, 0);
    if (kind == AS_FLAG && at == KEENO_MPV_PAUSED && !(p->state.flags & KEENO_MPV_PAUSED)) try_afresh_locked(p);
    uint32_t flags = shown_flags_locked(p);
    pthread_mutex_unlock(&p->mu);
    if (p->stage && kind == AS_FLAG && (at == KEENO_MPV_IDLE || at == KEENO_MPV_PAUSED)) {
        KeenoStage *stage = p->stage;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (at == KEENO_MPV_IDLE) [stage setPlaying:!(flags & KEENO_MPV_IDLE)];
            else [stage setPaused:(flags & KEENO_MPV_PAUSED) != 0];
        });
    }
}

// ------------------------------------------------------------- silent streams
//
// libcurl, which mpv 0.42 streams through, waits for ever on a connection that stays open but sends
// nothing. So while the viewer waits for a web film we watch whether anything arrives, and if nothing
// does, ask for the same film again at the same place. A slow stream is left alone however slow it is.
//
// Opening the film again gives up the old connection, which may still wake up. So first we check on a
// connection of our own that its address still leads to a film: links expire. Until one answers, the
// old connection stays, also after we have told the viewer that the film can't be played. The check also
// makes sure that the server can still start in the middle: mpv would play the film from its beginning.
//
// mpv can't tell slow from silent: its input rate stands still while a read is blocked, and before a
// file is open there is none. The kernel can, so we ask it what our TCP connections received.
//
// Nothing here runs unless the viewer waits: until then the event thread sleeps without a timeout.

// How long each try may be silent, in units of `patience`. After the last one we give up.
static const double kWaits[] = {1, 1.5, 3, 6};
#define LAST_TRY (sizeof kWaits / sizeof *kWaits - 1)
// A film that isn't open yet gets at least this: the brain may need 20 s to get a link for it.
static const double kOpeningWait = 2.5;
// A stream that brought this much further, again in units of `patience`, has all its tries back.
static const double kFreshAfter = 3;
// Less than this is no film but a heartbeat, such as the brain's event feed sends.
static const uint64_t kSomeBytes = 1024;

// Stands still while the Mac sleeps.
static double clock_now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

// What every open TCP connection of this process has received so far.
static uint64_t bytes_received(void) {
    pid_t pid = getpid();
    uint64_t sum = 0;
    int room = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    struct proc_fdinfo *fds = room > 0 ? malloc((size_t)room) : NULL;
    int n = fds ? proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, room) / (int)sizeof *fds : 0;
    for (int i = 0; i < n; i++) {
        struct tcp_connection_info info;
        socklen_t size = sizeof info;
        if (fds[i].proc_fdtype == PROX_FDTYPE_SOCKET && getsockopt(fds[i].proc_fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &size) == 0)
            sum += info.tcpi_rxbytes;
    }
    free(fds);
    return sum;
}

static void end_check_locked(KeenoPlayer *p) {
    [p->check cancel];
    p->check = nil;
}

// The film is opened, at `place`, and hasn't failed yet.
static void forget_end_locked(KeenoPlayer *p, double place) {
    p->ending = p->ended = p->cut = p->stream_error = false;
    p->state.end_error = p->state.http_status = 0;
    p->place = place;
}

static void film_changed_locked(KeenoPlayer *p, const char *url) {
    bool web = url && (!strncasecmp(url, "http://", 7) || !strncasecmp(url, "https://", 8));
    free(p->url);
    p->url = url ? strdup(url) : NULL;
    p->web = web;
    end_check_locked(p);
    forget_end_locked(p, 0);
    p->goal = NAN;
    p->resume = false;
    p->loaded = p->replacing = p->recovering = p->lost = p->now = p->given_up = p->late = p->told = p->seen = p->checked = p->cannot_move = p->playlist = false;
    p->size = 0;
    p->tries = 0;
    p->stuck_since = 0;
}

// The viewer did something: whatever failed before is worth trying again.
static void try_afresh_locked(KeenoPlayer *p) {
    p->tries = 0;
    if (p->given_up) {
        p->now = true;
        p->state.end_error = 0;
    }
    p->given_up = false;
}

// What the app is told: a film on its way back is buffering, whatever mpv is doing about it.
static uint32_t shown_flags_locked(KeenoPlayer *p) {
    uint32_t flags = p->state.flags;
    if (p->recovering) flags &= ~(uint32_t)(KEENO_MPV_IDLE | KEENO_MPV_SEEKING);
    if (p->recovering || !p->ended) flags &= ~(uint32_t)KEENO_MPV_EOF;
    if (p->given_up) flags &= ~(uint32_t)KEENO_MPV_BUFFERING; // it was told so, and nobody waits any more
    return p->recovering || p->late || p->now ? flags | KEENO_MPV_BUFFERING : flags;
}

// Whether the viewer waits for the stream. A paused film is left alone, for hours if need be, unless
// it is on its way to another place.
static bool stuck_locked(KeenoPlayer *p) {
    if (!p->url || p->given_up || p->closing) return false;
    if (!p->web) return p->now && !p->loaded;
    if (p->now && !p->loaded) return true;
    if (p->loaded && p->state.flags & KEENO_MPV_SEEKING) return true;
    return !(p->state.flags & KEENO_MPV_PAUSED) && (!p->loaded || p->state.flags & KEENO_MPV_BUFFERING);
}

// A live channel has no length: mpv's grows with what arrives. Asked for again, it goes on from now.
static bool is_channel_locked(KeenoPlayer *p) { return p->seen && !(p->state.duration <= p->length + 1); }

// Whether the film, asked for again, must go on in the middle.
static bool keeps_place_locked(KeenoPlayer *p) { return p->seen && !p->cannot_move && !is_channel_locked(p) && fmax(p->state.time_pos, p->scrub_to) > 0; }

static void check_first_locked(KeenoPlayer *p) {
    const Expected expected = {.playlist = p->playlist, .ranges = keeps_place_locked(p), .size = is_channel_locked(p) ? 0 : p->size};
    p->check = [[KeenoCheck alloc] initWithAddress:p->url expected:expected seconds:kOpeningWait * p->patience];
}

// mpv won't get to where the viewer dragged, but that is still where the film must go on.
static void end_scrub_locked(KeenoPlayer *p) {
    if (!isnan(p->scrub_to)) p->state.time_pos = p->scrub_to;
    p->scrub_to = NAN;
}

static void set_goal_locked(KeenoPlayer *p, double seconds) {
    p->goal = MAX(p->state.duration > 0 ? MIN(seconds, p->state.duration) : seconds, 0);
    p->goal_from = p->left_behind = NAN;
}

static void ask_again_locked(KeenoPlayer *p) {
    end_scrub_locked(p);
    char at[64] = "", *options = NULL;
    double place = is_channel_locked(p) ? 0 : p->state.time_pos;
    if (place > 0 && !p->cannot_move) snprintf(at, sizeof at, "start=%.3f,", place);
    // The same tracks. Everything else the viewer set stays set in mpv.
    char audio[24] = "auto", sub[24] = "auto";
    if (p->seen && p->state.audio_track > 0) snprintf(audio, sizeof audio, "%lld", p->state.audio_track);
    if (p->seen) snprintf(sub, sizeof sub, p->state.sub_track > 0 ? "%lld" : "no", p->state.sub_track);
    if (asprintf(&options, "%said=%s,sid=%s", at, audio, sub) < 0) return;
    p->tried_at = place > 0 ? place : 0;
    p->loaded = p->lost = p->now = false;
    p->replacing = p->recovering = true;
    forget_end_locked(p, p->tried_at);
    set_goal_locked(p, *at ? place : 0);
    (void)mpv_command_async(p->mpv, QUIET_REQUEST, (const char *[]){"loadfile", p->url, "replace", "-1", options, NULL});
    // Only now: at what it takes for the end mpv pauses again at once.
    int paused = 0;
    if (p->resume) (void)mpv_set_property_async(p->mpv, QUIET_REQUEST, "pause", MPV_FORMAT_FLAG, &paused);
    p->resume = false;
    free(options);
}

static void give_up_locked(KeenoPlayer *p, int32_t error) {
    end_scrub_locked(p);
    p->given_up = p->told = true;
    p->recovering = p->late = false;
    // Each failure is told once: the viewer's next try makes this 0 again.
    if (!p->state.end_error) push_event_locked(p, KEENO_MPV_EV_END_FILE, MPV_END_FILE_REASON_ERROR, error);
    p->state.end_error = error;
    KeenoStage *stage = p->stage;
    if (stage && p->state.flags & KEENO_MPV_IDLE) dispatch_async(dispatch_get_main_queue(), ^{ [stage setPlaying:NO]; });
}

// The film plays, is paused, or has failed.
static void unstuck_locked(KeenoPlayer *p) {
    p->stuck_since = 0;
    end_check_locked(p);
    if (!(p->state.flags & (KEENO_MPV_PAUSED | KEENO_MPV_BUFFERING | KEENO_MPV_SEEKING))) p->now = false;
    if (p->told && p->loaded && !(p->state.flags & (KEENO_MPV_BUFFERING | KEENO_MPV_SEEKING))) {
        // The connection woke up after we had given up on it.
        p->told = p->given_up = false;
        p->state.end_error = 0;
        push_event_locked(p, KEENO_MPV_EV_FILE_LOADED, 0, 0);
    }
    if (!p->late) return;
    p->late = false;
    push_event_locked(p, KEENO_MPV_EV_PROPERTY_CHANGED, 0, 0);
}

typedef struct {
    bool cannot_move, playlist;
    int64_t size;
} Source;

// mpv answers these without waiting for the stream. Not under our lock all the same.
static Source ask_source(KeenoPlayer *p) {
    int can_seek = 0, only_cached = 0;
    Source s = {0};
    if (mpv_get_property(p->mpv, "seekable", MPV_FORMAT_FLAG, &can_seek) >= 0)
        (void)mpv_get_property(p->mpv, "partially-seekable", MPV_FORMAT_FLAG, &only_cached);
    (void)mpv_get_property(p->mpv, "file-size", MPV_FORMAT_INT64, &s.size);
    char *format = mpv_get_property_string(p->mpv, "file-format");
    s.playlist = format && (!strcmp(format, "hls") || !strcmp(format, "dash"));
    mpv_free(format);
    s.cannot_move = !can_seek || only_cached;
    return s;
}

static void learn_source_locked(KeenoPlayer *p, Source s) {
    p->checked = true;
    p->cannot_move = s.cannot_move;
    p->playlist = s.playlist;
    p->size = MAX(s.size, 0);
}

// Looks after the stream, and returns how long mpv_wait_event may sleep, -1 for ever.
static double watch_stream(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    bool check = p->loaded && !p->checked && stuck_locked(p);
    pthread_mutex_unlock(&p->mu);
    const Source source = check ? ask_source(p) : (Source){0};

    pthread_mutex_lock(&p->mu);
    const double now = clock_now(), look = MIN(1.0, p->patience / 5);
    if (!stuck_locked(p)) {
        unstuck_locked(p);
        pthread_mutex_unlock(&p->mu);
        return -1;
    }
    if (check && p->loaded) learn_source_locked(p, source);
    if (!p->stuck_since) {
        p->stuck_since = p->heard_at = p->looked_at = now;
        p->heard = bytes_received();
        if (!p->recovering && fabs(p->state.time_pos - p->tried_at) > kFreshAfter * p->patience) p->tries = 0;
    } else if (now - p->looked_at >= look) {
        uint64_t heard = bytes_received();
        p->looked_at = now;
        // A connection that closed takes its count with it.
        if (heard < p->heard) p->heard = heard;
        if (heard - p->heard >= kSomeBytes) {
            p->heard = heard;
            p->heard_at = now;
        }
    }
    if (!p->late && now - p->stuck_since >= p->patience / 5) {
        p->late = true;
        push_event_locked(p, KEENO_MPV_EV_PROPERTY_CHANGED, 0, 0);
    }
    if (p->check) {
        const int answer = p->check->answer;
        if (!answer) {
            pthread_mutex_unlock(&p->mu);
            return MIN(look, 0.1);
        }
        end_check_locked(p);
        p->heard_at = now; // what the check received is not the film
        p->heard = bytes_received();
        p->now = false;
        if (answer == CHECK_GOOD) ask_again_locked(p);
    }
    double wait = kWaits[p->tries] * p->patience;
    if (!p->loaded && !p->lost) wait = MAX(wait, kOpeningWait * p->patience);
    if (p->now || now - p->heard_at >= wait) {
        // From a server that can't start in the middle, asking again would mean the film's beginning.
        bool stays = p->loaded && p->cannot_move && !is_channel_locked(p) && p->state.time_pos > p->patience;
        if (p->tries == LAST_TRY) {
            give_up_locked(p, MPV_ERROR_LOADING_FAILED);
        } else {
            if (!p->now) p->tries++;
            if (p->loaded) {
                p->now = false;
                if (!stays) check_first_locked(p);
            } else if (p->web && keeps_place_locked(p)) {
                p->recovering = true; // `now` lasts until the check is over: a paused film waits for nothing else
                check_first_locked(p);
            } else {
                ask_again_locked(p);
            }
            p->heard_at = now;
            p->heard = bytes_received();
        }
    }
    const bool asked = p->check != nil;
    pthread_mutex_unlock(&p->mu);
    return asked ? MIN(look, 0.1) : look;
}

// Each returns whether the app should hear about it.
static bool film_opened(KeenoPlayer *p) {
    double length = NAN;
    (void)mpv_get_property(p->mpv, "duration", MPV_FORMAT_DOUBLE, &length);
    pthread_mutex_lock(&p->mu);
    p->length = length;
    bool news = !p->recovering || !p->seen || p->told;
    p->loaded = p->seen = true;
    p->checked = p->told = false;
    pthread_mutex_unlock(&p->mu);
    return news;
}

static bool film_ended(KeenoPlayer *p, const mpv_event_end_file *end) {
    pthread_mutex_lock(&p->mu);
    bool failed = !p->replacing && p->recovering && end->reason == MPV_END_FILE_REASON_ERROR, ours = p->replacing || failed;
    if (failed) {
        p->lost = true;
        p->loaded = false;
        p->heard_at = clock_now(); // the next try is due a while from here
        if (p->tries == LAST_TRY || !p->web) give_up_locked(p, end->error);
    } else if (!ours && end->reason != MPV_END_FILE_REASON_STOP) {
        const int32_t status = p->state.http_status;
        film_changed_locked(p, NULL); // one that was stopped may have made way for the film we have now
        p->state.http_status = status;
        if (end->reason == MPV_END_FILE_REASON_ERROR) p->state.end_error = end->error;
    }
    pthread_mutex_unlock(&p->mu);
    return !ours;
}

static void film_started(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    if (!p->replacing) p->nearly_over = false; // the same film, opened again, has announced it
    p->replacing = false;
    pthread_mutex_unlock(&p->mu);
}

static void film_plays(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    if (p->loaded) p->recovering = false;
    pthread_mutex_unlock(&p->mu);
}

// ---------------------------------------------------------------- false ends
//
// mpv takes any stream that brings no more for the film's end, also after a server refused to send it or
// the connection broke. It then stands on the last picture it has, or, if that was because of a seek,
// goes to the last one of the whole film. So its position says nothing: we compare the film's length with
// where it last played or was asked to go. If too much is missing the film has failed, and stays there
// until the viewer plays it or goes elsewhere, which opens it again.

// Films are often a little shorter than they say, but hardly by more than this once the stream failed.
static const double kFailedShortS = 2;
static double ordinarily_short(double length) { return fmax(5, 0.02 * length); }

// Everything mpv said before the end has been read by now, its complaints too.
static void judge_end(KeenoPlayer *p) {
    int over = 0;
    double length = NAN;
    (void)mpv_get_property(p->mpv, "eof-reached", MPV_FORMAT_FLAG, &over);
    (void)mpv_get_property(p->mpv, "duration", MPV_FORMAT_DOUBLE, &length);
    const Source source = ask_source(p);
    pthread_mutex_lock(&p->mu);
    p->ending = false;
    if (over && p->loaded) {
        const double place = isnan(p->goal) ? p->place : p->goal, missing = length - place;
        const bool channel = is_channel_locked(p);
        const bool cut = p->stream_error ? channel || missing > kFailedShortS : !channel && missing > ordinarily_short(length);
        if (cut) {
            learn_source_locked(p, source);
            p->state.time_pos = place;
            p->cut = true;
            p->ended = p->loaded = false;
            give_up_locked(p, MPV_ERROR_LOADING_FAILED);
        } else if (!p->ended) {
            p->ended = true;
            push_event_locked(p, KEENO_MPV_EV_PROPERTY_CHANGED, 0, 0);
        }
    }
    pthread_mutex_unlock(&p->mu);
}

static bool must_judge(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    bool must = p->ending && isnan(p->scrub_to); // a scrub may still go on from there
    pthread_mutex_unlock(&p->mu);
    return must;
}

// A second failure in a row changes nothing about `eof-reached`, so mpv doesn't report it.
static void look_for_end(KeenoPlayer *p) {
    int over = 0;
    (void)mpv_get_property(p->mpv, "eof-reached", MPV_FORMAT_FLAG, &over);
    pthread_mutex_lock(&p->mu);
    if (over && (!p->ended || !isnan(p->goal))) p->ending = true;
    pthread_mutex_unlock(&p->mu);
}

// Keeps nothing but the status: the text may contain the film's address, and that a token.
static void heard_error(KeenoPlayer *p, const mpv_event_log_message *m) {
    if (strcmp(m->prefix, "curl") && strcmp(m->prefix, "stream") && strcmp(m->prefix, "file") && strcmp(m->prefix, "ffmpeg")) return;
    const char *http = strstr(m->text, "HTTP error ");
    int status = 0;
    if (http && (sscanf(http, "HTTP error %3d", &status) != 1 || status < 100)) status = 0;
    pthread_mutex_lock(&p->mu);
    p->stream_error = true;
    if (status) p->state.http_status = status;
    if (status && p->state.end_error) push_event_locked(p, KEENO_MPV_EV_PROPERTY_CHANGED, 0, 0);
    pthread_mutex_unlock(&p->mu);
}

// The viewer wants a film that was cut short to play. Returns whether it was.
static bool play_again(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    bool cut = p->cut;
    if (cut) {
        try_afresh_locked(p);
        p->resume = true;
    }
    pthread_mutex_unlock(&p->mu);
    if (cut) mpv_wakeup(p->mpv);
    return cut;
}

static void video_reconfigured(KeenoPlayer *p) {
    int64_t wid = 0;
    if (!p->stage || mpv_get_property(p->mpv, "window-id", MPV_FORMAT_INT64, &wid) < 0 || !wid) return;
    double aspect = 0; // unknown before the first frame
    (void)mpv_get_property(p->mpv, "video-params/aspect", MPV_FORMAT_DOUBLE, &aspect);
    dispatch_async(dispatch_get_main_queue(), ^{
        [p->stage adoptWindowId:wid];
        [p->stage fitPipToAspect:aspect];
        pthread_mutex_lock(&p->mu);
        if (p->stage.onScreen) p->state.flags |= KEENO_MPV_ON_SCREEN;
        pthread_mutex_unlock(&p->mu);
    });
}

static int32_t scrub_request_locked(KeenoPlayer *p, const char *how) {
    char at[32];
    snprintf(at, sizeof at, "%.3f", p->scrub_to);
    int32_t r = mpv_command_async(p->mpv, FIRST_SCRUB + p->scrub, (const char *[]){"seek", at, how, NULL});
    p->begun = p->idle_seen = false;
    if (r >= 0) p->unanswered++;
    else p->scrub_to = NAN;
    return r;
}

static void scrub_answered(KeenoPlayer *p, const mpv_event *e) {
    pthread_mutex_lock(&p->mu);
    if (e->reply_userdata == FIRST_SCRUB + p->scrub) {
        if (p->unanswered) p->unanswered--;
        if (e->error < 0) p->scrub_to = NAN;
    }
    pthread_mutex_unlock(&p->mu);
}

// mpv goes somewhere. It answers a request before it follows it.
static void set_off(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    if (!p->unanswered) p->begun = true;
    pthread_mutex_unlock(&p->mu);
}

static void film_left(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    p->scrub_to = p->left_behind = NAN;
    p->can_scrub = false;
    pthread_mutex_unlock(&p->mu);
}

static void learn_can_scrub(KeenoPlayer *p) {
    int can_seek = 0, only_cached = 0;
    (void)mpv_get_property(p->mpv, "seekable", MPV_FORMAT_FLAG, &can_seek);
    (void)mpv_get_property(p->mpv, "partially-seekable", MPV_FORMAT_FLAG, &only_cached);
    pthread_mutex_lock(&p->mu);
    p->can_scrub = can_seek && !only_cached;
    pthread_mutex_unlock(&p->mu);
}

// A picture shows after a seek. Returns whether the viewer has arrived. A keyframe shortly before the
// place they asked for will do; from one further off, which stays on screen meanwhile, we go on.
static bool arrived(KeenoPlayer *p) {
    int seeking = 0;
    double at = NAN;
    (void)mpv_get_property(p->mpv, "seeking", MPV_FORMAT_FLAG, &seeking);
    (void)mpv_get_property(p->mpv, "time-pos", MPV_FORMAT_DOUBLE, &at);
    bool there = true;
    pthread_mutex_lock(&p->mu);
    const double to = p->scrub_to;
    if (!isnan(to)) {
        if (seeking || !p->begun) {
            there = false; // that was the picture of an earlier seek
        } else if (p->exact_due && !(at <= to + 0.1 && to - at < kNearS)) {
            p->exact_due = false;
            there = scrub_request_locked(p, "absolute+exact") < 0;
        } else {
            // The app looks as soon as it hears of this, and what mpv said on the way may still come in.
            p->state.time_pos = isnan(at) ? to : at;
            p->state.flags &= ~(uint32_t)KEENO_MPV_SEEKING;
            p->left_behind = fabs(at - to) < 0.001 ? NAN : to;
            p->scrub_to = NAN;
        }
    }
    pthread_mutex_unlock(&p->mu);
    return there;
}

// How long mpv_wait_event may sleep, -1 for ever. mpv doesn't say when it can't go somewhere, so
// during a scrub we look now and then whether it is still on its way.
static double scrub_wait(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    double wait = isnan(p->scrub_to) ? -1 : 0.1;
    pthread_mutex_unlock(&p->mu);
    return wait;
}

// Nothing happened for a while. Ends a scrub that mpv has read but isn't following, twice in a row
// since it may just be about to. The film then is where it was. Returns whether it did.
static bool scrub_failed(KeenoPlayer *p) {
    int seeking = 0;
    (void)mpv_get_property(p->mpv, "seeking", MPV_FORMAT_FLAG, &seeking);
    pthread_mutex_lock(&p->mu);
    bool idle = !isnan(p->scrub_to) && !p->unanswered && !seeking, failed = idle && p->idle_seen;
    p->idle_seen = idle;
    if (failed) p->scrub_to = NAN;
    pthread_mutex_unlock(&p->mu);
    return failed;
}

static void *event_loop(void *arg) {
    KeenoPlayer *p = (__bridge_transfer KeenoPlayer *)arg;
    pthread_setname_np("keeno.mpv.events");
    for (;;) {
        @autoreleasepool {
            const double check_in = watch_stream(p), look = scrub_wait(p); // -1 is for ever
            const bool judge = must_judge(p);
            mpv_event *e = mpv_wait_event(p->mpv, judge ? 0 : check_in < 0 ? look : look < 0 ? check_in : MIN(check_in, look));
            pthread_mutex_lock(&p->mu);
            bool closing = p->closing;
            pthread_mutex_unlock(&p->mu);
            if (closing) return NULL;
            switch (e->event_id) {
            case MPV_EVENT_LOG_MESSAGE: heard_error(p, e->data); break;
            case MPV_EVENT_NONE:
                if (judge) judge_end(p);
                // The app waits for this one to believe the position again.
                if (scrub_failed(p)) push_event(p, KEENO_MPV_EV_PLAYBACK_RESTART, 0, 0);
                break;
            case MPV_EVENT_PROPERTY_CHANGE: property_changed(p, e->reply_userdata, e->data); break;
            case MPV_EVENT_VIDEO_RECONFIG: video_reconfigured(p); break;
            case MPV_EVENT_AUDIO_RECONFIG: route_look_ahead(p); break;
            case MPV_EVENT_SEEK:
                set_off(p);
                break;
            case MPV_EVENT_START_FILE: film_started(p); break;
            case MPV_EVENT_FILE_LOADED:
                learn_can_scrub(p);
                if (film_opened(p)) push_event(p, KEENO_MPV_EV_FILE_LOADED, 0, 0);
                video_reconfigured(p);
                break;
            case MPV_EVENT_END_FILE: {
                film_left(p);
                const mpv_event_end_file *end = e->data;
                if (film_ended(p, end)) push_event(p, KEENO_MPV_EV_END_FILE, end->reason, end->error);
                break;
            }
            case MPV_EVENT_PLAYBACK_RESTART:
                film_plays(p);
                look_for_end(p);
                if (arrived(p)) push_event(p, KEENO_MPV_EV_PLAYBACK_RESTART, 0, 0);
                break;
            case MPV_EVENT_SET_PROPERTY_REPLY:
            case MPV_EVENT_COMMAND_REPLY:
                scrub_answered(p, e);
                if (e->error < 0 && e->reply_userdata != QUIET_REQUEST) push_event(p, KEENO_MPV_EV_REQUEST_FAILED, 0, e->error);
                break;
            case MPV_EVENT_SHUTDOWN:
                push_event(p, KEENO_MPV_EV_SHUTDOWN, 0, 0);
                return NULL;
            default: break;
            }
        }
    }
}

// ---------------------------------------------------------- create and destroy

typedef struct {
    const char *name, *value;
    bool required;
} Option;

static const Option kCommon[] = {
    {"config", "no", true}, {"terminal", "no", true}, {"idle", "yes", true}, {"keep-open", "yes", true},
    {"osc", "no", false}, {"osd-level", "0", true}, {"load-scripts", "no", true}, {"ytdl", "no", false},
    {"input-default-bindings", "no", true}, {"input-vo-keyboard", "no", true}, {"input-cursor", "no", false},
    {"input-media-keys", "no", false}, {"audio-display", "no", false}, {"audio-client-name", "Keeno", false},
    {"volume-max", "100", false},
    // Stream URLs carry account tokens, so mpv must check certificates.
    {"tls-verify", "yes", true},
    // Films stream from far away, so read a minute ahead. libcurl picks a dropped connection up where it
    // broke. An mpv that streams without libcurl has to be told to, and only that one reads the last line.
    {"cache", "yes", false}, {"demuxer-max-bytes", "256MiB", false}, {"demuxer-readahead-secs", "60", false},
    {"stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5", false},
    // Subtitles render exactly as their script says until the viewer resizes them.
    {"sub-ass-override", "no", true},
};
static const Option kHeadless[] = {{"vo", "null", true}, {"hwdec", "no", true}};
static const Option kAttached[] = {
    {"vo", "gpu-next", true}, {"gpu-api", "vulkan", true}, {"hwdec", "videotoolbox", true},
    {"target-colorspace-hint", "yes", true},
    // Keeps one window, Metal layer and Vulkan device for the player's whole life, so the next film
    // starts on a warm GPU and nothing is rebuilt between files.
    {"force-window", "yes", true},
    // The window is ours to size; its title must not show a stream URL.
    {"title", "Keeno", true}, {"border", "no", true}, {"focus-on", "never", true}, {"auto-window-resize", "no", true},
    {"keepaspect-window", "no", true}, {"window-dragging", "no", false},
};

static int set_options(mpv_handle *mpv, const Option *options, size_t n) {
    for (size_t i = 0; i < n; i++) {
        int r = mpv_set_option_string(mpv, options[i].name, options[i].value);
        if (r < 0 && options[i].required) return r;
    }
    return 0;
}
#define SET_OPTIONS(mpv, table) set_options(mpv, table, sizeof(table) / sizeof *(table))

static int configure(KeenoPlayer *p, uint32_t mode) {
    int r = SET_OPTIONS(p->mpv, kCommon);
    if (r < 0) return r;
    if ((mode & KEENO_MPV_SILENT) && (r = mpv_set_option_string(p->mpv, "ao", "null")) < 0) return r;
    if (!p->stage) {
        if ((r = SET_OPTIONS(p->mpv, kHeadless)) < 0) return r;
    } else {
        if ((r = SET_OPTIONS(p->mpv, kAttached)) < 0) return r;
        NSApplicationActivationPolicy policy = NSApp.activationPolicy; // mpv would force `regular`
        (void)mpv_set_option_string(p->mpv, "macos-app-activation-policy",
                                    policy == NSApplicationActivationPolicyAccessory    ? "accessory"
                                    : policy == NSApplicationActivationPolicyProhibited ? "prohibited" : "regular");
    }
    if ((r = mpv_initialize(p->mpv)) < 0) return r;
    if ((r = mpv_request_log_messages(p->mpv, "error")) < 0) return r;
    for (size_t i = 0; i < WATCHED_N; i++)
        if ((r = mpv_observe_property(p->mpv, i, kWatched[i].name, watch_format(kWatched[i].kind))) < 0) return r;
    return 0;
}

// The viewer used a button in the floating window.
static void pip_used(KeenoPlayer *p, PipAction action) {
    if (!(p = begin_call_on(p))) return;
    if (action == PipTogglePause) {
        if (!play_again(p)) (void)mpv_command_async(p->mpv, 0, (const char *[]){"cycle", "pause", NULL});
    } else push_event(p, action == PipReturn ? KEENO_MPV_EVENT_PIP_RETURNED : KEENO_MPV_EVENT_PIP_CLOSED, 0, 0);
    (void)end_call(p, 0);
}

static void went_full_screen(KeenoPlayer *p, bool full) {
    if (!p) return;
    pthread_mutex_lock(&p->mu);
    p->state.flags = full ? p->state.flags | KEENO_MPV_FULLSCREEN : p->state.flags & ~(uint32_t)KEENO_MPV_FULLSCREEN;
    push_event_locked(p, KEENO_MPV_EV_PROPERTY_CHANGED, 0, 0);
    pthread_mutex_unlock(&p->mu);
}

int32_t keeno_mpv_create(uint32_t mode, uint64_t *id) {
    if (!id) return KEENO_MPV_E_ARGUMENT;
    *id = 0;
    @autoreleasepool {
        KeenoPlayer *p = [KeenoPlayer new];
        if (!p) return KEENO_MPV_E_CREATE;
        if (mode & KEENO_MPV_ATTACHED) {
            if (!pthread_main_np()) return KEENO_MPV_E_MAIN_THREAD;
            NSWindow *host = NSApp ? find_host_window() : nil;
            if (!host) return KEENO_MPV_E_NO_WINDOW;
            p->stage = [[KeenoStage alloc] initWithHost:host];
            __weak KeenoPlayer *weak = p;
            p->stage.onPip = ^(PipAction action) { pip_used(weak, action); };
            p->stage.onFullScreen = ^(BOOL full) { went_full_screen(weak, full); };
            if (host.styleMask & NSWindowStyleMaskFullScreen) p->state.flags |= KEENO_MPV_FULLSCREEN;
        }
        int32_t r = KEENO_MPV_E_CREATE;
        p->mpv = mpv_create();
        if (p->mpv && (r = configure(p, mode)) >= 0) {
            r = KEENO_MPV_E_TOO_MANY;
            if ((*id = enroll(p))) {
                void *arg = (__bridge_retained void *)p;
                if (pthread_create(&p->event_thread, NULL, event_loop, arg) == 0) return 0;
                CFRelease(arg);
                (void)lookup(*id, true);
                *id = 0;
                r = KEENO_MPV_E_CREATE;
            }
        }
        // No video output exists yet, so this cannot wait for the main thread.
        [p->stage detach];
        if (p->mpv) mpv_terminate_destroy(p->mpv);
        [p->stage finish];
        return r;
    }
}

static void shut_down(KeenoPlayer *p) {
    mpv_wakeup(p->mpv);
    pthread_join(p->event_thread, NULL);
    pthread_mutex_lock(&p->mu);
    while (p->calls) pthread_cond_wait(&p->idle, &p->mu);
    pthread_mutex_unlock(&p->mu);
    mpv_terminate_destroy(p->mpv);
    p->mpv = NULL;
}

void keeno_mpv_destroy(keeno_mpv_t id) {
    @autoreleasepool {
        KeenoPlayer *p = lookup(id, true);
        if (!p) return;
        pthread_mutex_lock(&p->mu);
        p->closing = true;
        end_check_locked(p);
        pthread_mutex_unlock(&p->mu);
        KeenoStage *stage = p->stage;
        if (!stage) {
            shut_down(p);
            return;
        }
        on_main(^{ [stage detach]; });
        if (!pthread_main_np()) {
            shut_down(p);
            dispatch_async(dispatch_get_main_queue(), ^{ [stage finish]; });
            return;
        }
        // mpv closes its window on the main thread, so keep that running while another one waits.
        // Inside a main-queue block it cannot run; then shutdown finishes after we return.
        __block bool done = false;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            shut_down(p);
            dispatch_async(dispatch_get_main_queue(), ^{
                [stage finish];
                done = true;
            });
        });
        NSDate *give_up = [NSDate dateWithTimeIntervalSinceNow:kTeardownWaitS];
        while (!done && give_up.timeIntervalSinceNow > 0)
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
}

// -------------------------------------------------------------------- requests

static char *copy_arg(const uint8_t *s, size_t n) {
    if (n && (!s || memchr(s, 0, n))) return NULL;
    char *out = malloc(n + 1);
    if (!out) return NULL;
    if (n) memcpy(out, s, n);
    out[n] = 0;
    return out;
}

static int32_t set_property(KeenoPlayer *p, const char *name, mpv_format format, void *data) {
    return must_not_wait(p) ? mpv_set_property_async(p->mpv, 0, name, format, data) : mpv_set_property(p->mpv, name, format, data);
}

static int32_t run_command(KeenoPlayer *p, const char **args) {
    return must_not_wait(p) ? mpv_command_async(p->mpv, 0, args) : mpv_command(p->mpv, args);
}

// Removing a filter that looks ahead (Night Mode's dynaudnorm holds over a second of audio) makes mpv
// throw that audio away and seek back for it, which freezes a 4K film for up to a second. So such a
// graph is wrapped with its own untouched input and a switch between them. Turning it off flips the
// switch, which leaves the audio bit for bit as decoded; the graph itself goes at the next seek, stop
// or load, where dropping buffered audio costs nothing. Both paths are cut into equal frames, because
// the switch flips between whole frames and would otherwise skip up to 150 ms.
static char *with_bypass(const char *graph) {
    static const char open[] = "lavfi=[";
    size_t n = strlen(graph), skip = sizeof open - 1;
    char *out = NULL;
    if (n <= skip || strncmp(graph, open, skip) != 0 || graph[n - 1] != ']') return NULL;
    if (asprintf(&out, "@keeno:lavfi=[asplit=2[a][b];[a]asetnsamples=n=1024:p=0[dry];[b]%.*s,asetnsamples=n=1024:p=0[wet];"
                 "[dry][wet]astreamselect=inputs=2:map=1]",
                 (int)(n - skip - 1), graph + skip) < 0) return NULL;
    return out;
}

static int32_t apply_audio(KeenoPlayer *p) {
    char *chain = NULL;
    pthread_mutex_lock(&p->mu);
    const char *held = p->look_ahead, *extra = p->look_ahead_on ? NULL : p->audio;
    int n = asprintf(&chain, "%s%s%s", held ? held : "", held && extra ? "," : "", extra ? extra : "");
    // Setting even an unchanged chain makes mpv rebuild it, which drops audio.
    bool same = n >= 0 && strcmp(chain, p->chain ? p->chain : "") == 0;
    if (n >= 0 && !same) {
        free(p->chain);
        p->chain = strdup(chain);
    }
    pthread_mutex_unlock(&p->mu);
    if (n < 0) return KEENO_MPV_E_CREATE;
    route_look_ahead(p);
    if (same) {
        free(chain);
        return 0;
    }
    int32_t r = set_property(p, "af", MPV_FORMAT_STRING, &chain);
    free(chain);
    return r;
}

static void drop_idle_look_ahead(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    bool drop = p->look_ahead && !p->look_ahead_on;
    if (drop) {
        free(p->look_ahead);
        p->look_ahead = NULL;
    }
    pthread_mutex_unlock(&p->mu);
    if (drop) (void)apply_audio(p);
}

int32_t keeno_mpv_set_audio(keeno_mpv_t id, const uint8_t *graph, size_t graph_n, uint32_t looks_ahead) {
    KeenoPlayer *p = begin_call(id);
    if (!p) return KEENO_MPV_E_HANDLE;
    char *audio = copy_arg(graph, graph_n);
    char *wrapped = audio && looks_ahead ? with_bypass(audio) : NULL;
    if (!audio || (looks_ahead && !wrapped)) {
        free(audio);
        return end_call(p, KEENO_MPV_E_ARGUMENT);
    }
    pthread_mutex_lock(&p->mu);
    free(p->audio);
    p->audio = graph_n ? audio : NULL;
    if (!graph_n) free(audio);
    p->look_ahead_on = looks_ahead != 0;
    if (wrapped) {
        free(p->look_ahead);
        p->look_ahead = wrapped;
    }
    pthread_mutex_unlock(&p->mu);
    return end_call(p, apply_audio(p));
}

int32_t keeno_mpv_command(keeno_mpv_t id, const uint8_t *a, size_t an, const uint8_t *b, size_t bn, const uint8_t *c, size_t cn) {
    KeenoPlayer *p = begin_call(id);
    if (!p) return KEENO_MPV_E_HANDLE;
    char *args[4] = {copy_arg(a, an), copy_arg(b, bn), copy_arg(c, cn), NULL};
    int32_t r = KEENO_MPV_E_ARGUMENT;
    if (args[0] && args[1] && args[2] && an) {
        if (!strcmp(args[0], "loadfile") || !strcmp(args[0], "stop")) {
            drop_idle_look_ahead(p);
            film_left(p);
            pthread_mutex_lock(&p->mu);
            film_changed_locked(p, args[0][0] == 'l' && bn ? args[1] : NULL);
            pthread_mutex_unlock(&p->mu);
        }
        const char *argv[] = {args[0], bn ? args[1] : NULL, bn && cn ? args[2] : NULL, NULL};
        // mpv would keep the last film's hand-picked tracks and ignore `alang` and `slang`.
        const char *load[] = {args[0], args[1], "replace", "-1", "aid=auto,sid=auto", NULL};
        r = run_command(p, !strcmp(args[0], "loadfile") && bn && !cn ? load : argv);
    }
    for (int i = 0; i < 3; i++) free(args[i]);
    return end_call(p, r);
}

static int32_t set_named(keeno_mpv_t id, const uint8_t *name, size_t name_n, mpv_format format, void *data) {
    KeenoPlayer *p = begin_call(id);
    if (!p) return KEENO_MPV_E_HANDLE;
    char *key = copy_arg(name, name_n);
    int32_t r = key ? set_property(p, key, format, data) : KEENO_MPV_E_ARGUMENT;
    free(key);
    return end_call(p, r);
}

int32_t keeno_mpv_set_text(keeno_mpv_t id, const uint8_t *name, size_t name_n, const uint8_t *value, size_t value_n) {
    char *text = copy_arg(value, value_n);
    if (!text) return KEENO_MPV_E_ARGUMENT;
    int32_t r = set_named(id, name, name_n, MPV_FORMAT_STRING, &text);
    free(text);
    return r;
}

int32_t keeno_mpv_set_number(keeno_mpv_t id, const uint8_t *name, size_t name_n, double value) {
    if (!isfinite(value)) return KEENO_MPV_E_ARGUMENT;
    return set_named(id, name, name_n, MPV_FORMAT_DOUBLE, &value);
}

int32_t keeno_mpv_set_flag(keeno_mpv_t id, const uint8_t *name, size_t name_n, uint32_t on) {
    int flag = on != 0;
    int32_t r = set_named(id, name, name_n, MPV_FORMAT_FLAG, &flag);
    // Play is worth another try even if the film wasn't paused, which mpv then says nothing about.
    if (r >= 0 && !on && name_n == 5 && !memcmp(name, "pause", 5)) {
        KeenoPlayer *p = begin_call(id);
        if (!p) return KEENO_MPV_E_HANDLE;
        pthread_mutex_lock(&p->mu);
        try_afresh_locked(p);
        p->resume = p->cut;
        pthread_mutex_unlock(&p->mu);
        mpv_wakeup(p->mpv);
        end_call(p, 0);
    }
    return r;
}

int32_t keeno_mpv_toggle_pause(keeno_mpv_t id) {
    KeenoPlayer *p = begin_call(id);
    if (!p) return KEENO_MPV_E_HANDLE;
    return end_call(p, play_again(p) ? 0 : run_command(p, (const char *[]){"cycle", "pause", NULL}));
}

int32_t keeno_mpv_set_patience(keeno_mpv_t id, double seconds) {
    if (!isfinite(seconds) || seconds <= 0) return KEENO_MPV_E_ARGUMENT;
    KeenoPlayer *p = lookup(id, false);
    if (!p) return KEENO_MPV_E_HANDLE;
    pthread_mutex_lock(&p->mu);
    p->patience = seconds;
    pthread_mutex_unlock(&p->mu);
    return 0;
}

// Between two openings mpv has no film to seek in, so the film is opened at the new place instead.
// Returns whether it is. While the film is open mpv may have the new place in its cache.
static bool seek_by_opening(KeenoPlayer *p, double seconds, bool absolute) {
    pthread_mutex_lock(&p->mu);
    try_afresh_locked(p);
    bool open = !p->loaded && (p->now || p->recovering) && !p->cannot_move && !is_channel_locked(p);
    if (open) {
        double from = p->state.time_pos > 0 ? p->state.time_pos : 0, to = MAX(absolute ? seconds : from + seconds, 0);
        p->state.time_pos = p->state.duration > 0 ? MIN(to, p->state.duration) : to;
        p->scrub_to = NAN;
        p->now = true;
        push_event_locked(p, KEENO_MPV_EV_PROPERTY_CHANGED, 0, 0);
    }
    pthread_mutex_unlock(&p->mu);
    if (open) mpv_wakeup(p->mpv);
    return open;
}

int32_t keeno_mpv_seek(keeno_mpv_t id, double seconds, uint32_t how) {
    if (!isfinite(seconds) || how > KEENO_MPV_SEEK_RESUME) return KEENO_MPV_E_ARGUMENT;
    KeenoPlayer *p = begin_call(id);
    if (!p) return KEENO_MPV_E_HANDLE;
    if (seek_by_opening(p, seconds, how != KEENO_MPV_SEEK_BY)) return end_call(p, 0);
    drop_idle_look_ahead(p);
    pthread_mutex_lock(&p->mu);
    if (how == KEENO_MPV_SEEK_SCRUB && p->can_scrub) {
        p->scrub++;
        p->unanswered = 0;
        p->scrub_to = MAX(seconds, 0);
        p->exact_due = true;
        set_goal_locked(p, seconds);
        int32_t r = scrub_request_locked(p, "absolute+keyframes");
        pthread_mutex_unlock(&p->mu);
        return end_call(p, r);
    }
    // On its way to a place, a skip starts from there and not from the keyframe on screen.
    bool by = how == KEENO_MPV_SEEK_BY;
    if (by && !isnan(p->scrub_to)) {
        seconds += p->scrub_to;
        by = false;
    }
    p->scrub_to = NAN;
    set_goal_locked(p, !by ? seconds : seconds + (!isnan(p->goal) ? p->goal : p->state.time_pos > 0 ? p->state.time_pos : 0));
    char at[32];
    // mpv reads a negative absolute time as "from the end".
    snprintf(at, sizeof at, "%.3f", !by && seconds < 0 ? 0.0 : seconds);
    // By default a relative seek goes on to the next keyframe, often seconds too far.
    const char *exactly = by ? "relative+exact" : "absolute+exact";
    const char *args[] = {"seek", at, how == KEENO_MPV_SEEK_RESUME ? "absolute+keyframes" : exactly, NULL};
    bool queued = p->can_scrub;
    int32_t r = queued ? mpv_command_async(p->mpv, 0, args) : 0;
    pthread_mutex_unlock(&p->mu);
    if (!queued) r = run_command(p, args);
    if (r < 0) {
        pthread_mutex_lock(&p->mu);
        p->goal = NAN;
        pthread_mutex_unlock(&p->mu);
    }
    return end_call(p, r);
}

// mpv applies sub-scale to ASS subtitles only in the `scale` and `force` modes. `scale` keeps the
// script's own styling; `force` replaces it.
static int32_t set_sub_style(keeno_mpv_t id, const double *scale, const bool *override) {
    KeenoPlayer *p = begin_call(id);
    if (!p) return KEENO_MPV_E_HANDLE;
    pthread_mutex_lock(&p->mu);
    if (scale) p->sub_scale = *scale;
    if (override) p->ass_override = *override;
    double value = p->sub_scale;
    char *mode = p->ass_override ? "force" : value == 1.0 ? "no" : "scale";
    pthread_mutex_unlock(&p->mu);
    int32_t r = set_property(p, "sub-scale", MPV_FORMAT_DOUBLE, &value);
    if (r >= 0) r = set_property(p, "sub-ass-override", MPV_FORMAT_STRING, &mode);
    return end_call(p, r);
}

int32_t keeno_mpv_set_sub_scale(keeno_mpv_t id, double scale) {
    return isfinite(scale) && scale > 0 ? set_sub_style(id, &scale, NULL) : KEENO_MPV_E_ARGUMENT;
}

int32_t keeno_mpv_set_ass_override(keeno_mpv_t id, uint32_t on) {
    bool override = on != 0;
    return set_sub_style(id, NULL, &override);
}

// ---------------------------------------------------------------- cached state

int32_t keeno_mpv_snapshot(keeno_mpv_t id, keeno_mpv_snapshot_t *out) {
    KeenoPlayer *p = lookup(id, false);
    if (!p) return KEENO_MPV_E_HANDLE;
    if (!out) return KEENO_MPV_E_ARGUMENT;
    pthread_mutex_lock(&p->mu);
    *out = p->state;
    out->flags = shown_flags_locked(p);
    if (!isnan(p->scrub_to)) {
        out->time_pos = p->scrub_to;
        out->flags |= KEENO_MPV_SEEKING;
    } else if (p->ending && !isnan(p->goal)) {
        out->time_pos = p->goal;
    }
    pthread_mutex_unlock(&p->mu);
    return 0;
}

int32_t keeno_mpv_next_event(keeno_mpv_t id, keeno_mpv_event_t *out) {
    KeenoPlayer *p = lookup(id, false);
    if (!p) return KEENO_MPV_E_HANDLE;
    if (!out) return KEENO_MPV_E_ARGUMENT;
    pthread_mutex_lock(&p->mu);
    int32_t some = p->event_n > 0;
    if (some) {
        *out = p->events[p->event_head];
        p->event_head = (p->event_head + 1) % MAX_EVENTS;
        char byte;
        if (--p->event_n == 0) (void)read(p->wake[0], &byte, 1);
    }
    pthread_mutex_unlock(&p->mu);
    return some;
}

int32_t keeno_mpv_event_fd(keeno_mpv_t id) {
    KeenoPlayer *p = lookup(id, false);
    return p ? p->wake[0] : KEENO_MPV_E_HANDLE;
}

static int64_t copy_text(const char *s, uint8_t *buf, size_t cap) {
    size_t n = s ? strlen(s) : 0;
    if (buf && n) memcpy(buf, s, n < cap ? n : cap);
    return (int64_t)n;
}

int64_t keeno_mpv_text(keeno_mpv_t id, uint32_t which, uint8_t *buf, size_t cap) {
    if (which >= KEENO_MPV_TEXT_COUNT) return KEENO_MPV_E_ARGUMENT;
    KeenoPlayer *p = lookup(id, false);
    if (!p) return KEENO_MPV_E_HANDLE;
    pthread_mutex_lock(&p->mu);
    int64_t n = copy_text(p->text[which], buf, cap);
    pthread_mutex_unlock(&p->mu);
    return n;
}

int64_t keeno_mpv_error_text(int32_t code, uint8_t *buf, size_t cap) {
    const char *s;
    switch (code) {
    case KEENO_MPV_E_HANDLE: s = "player is closed"; break;
    case KEENO_MPV_E_ARGUMENT: s = "invalid argument"; break;
    case KEENO_MPV_E_NO_WINDOW: s = "no app window to play in"; break;
    case KEENO_MPV_E_MAIN_THREAD: s = "must run on the main thread"; break;
    case KEENO_MPV_E_TOO_MANY: s = "too many players"; break;
    case KEENO_MPV_E_CREATE: s = "could not start mpv"; break;
    default: s = mpv_error_string(code); break;
    }
    return copy_text(s, buf, cap);
}

// Width over height, or 0 while unknown.
static double film_aspect(KeenoPlayer *p) {
    pthread_mutex_lock(&p->mu);
    double aspect = p->state.height > 0 ? (double)p->state.width / (double)p->state.height : 0;
    pthread_mutex_unlock(&p->mu);
    return aspect;
}

int32_t keeno_mpv_set_frame(keeno_mpv_t id, double x, double y, double w, double h, double corner_radius, uint32_t animated) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h) || !isfinite(corner_radius)) return KEENO_MPV_E_ARGUMENT;
    KeenoPlayer *p = lookup(id, false);
    if (!p) return KEENO_MPV_E_HANDLE;
    KeenoStage *stage = p->stage;
    if (!stage) return KEENO_MPV_E_NO_WINDOW;
    double aspect = film_aspect(p);
    on_main(^{ [stage moveTo:NSMakeRect(x, y, w, h) radius:MAX(corner_radius, 0) aspect:aspect animated:animated != 0]; });
    return 0;
}

int32_t keeno_mpv_set_frost(keeno_mpv_t id, double x, double y, double w, double h, double corner_radius, uint32_t shown) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h) || !isfinite(corner_radius)) return KEENO_MPV_E_ARGUMENT;
    KeenoPlayer *p = lookup(id, false);
    if (!p) return KEENO_MPV_E_HANDLE;
    KeenoStage *stage = p->stage;
    if (!stage) return KEENO_MPV_E_NO_WINDOW;
    on_main(^{ [stage frost:NSMakeRect(x, y, MAX(w, 0), MAX(h, 0)) radius:MAX(corner_radius, 0) shown:shown != 0]; });
    return 0;
}

int32_t keeno_mpv_set_pip(keeno_mpv_t id, uint32_t enabled) {
    KeenoPlayer *p = lookup(id, false);
    if (!p) return KEENO_MPV_E_HANDLE;
    KeenoStage *stage = p->stage;
    if (!stage) return KEENO_MPV_E_NO_WINDOW;
    double aspect = film_aspect(p);
    on_main(^{
        if (enabled) [stage enterPip:aspect];
        else [stage leavePip];
    });
    return 0;
}

int32_t keeno_mpv_toggle_fullscreen(keeno_mpv_t id) {
    KeenoPlayer *p = lookup(id, false);
    if (!p) return KEENO_MPV_E_HANDLE;
    KeenoStage *stage = p->stage;
    // Even on the main thread not at once: AppKit would call the app's window code from inside the
    // app's own update.
    if (stage) dispatch_async(dispatch_get_main_queue(), ^{ [stage toggleFullScreen]; });
    return 0;
}

// --------------------------------------------------------------------- screen

int32_t keeno_mpv_screen(keeno_mpv_screen_t *out) {
    if (!out) return KEENO_MPV_E_ARGUMENT;
    if (!pthread_main_np()) return KEENO_MPV_E_MAIN_THREAD;
    @autoreleasepool {
        NSWindow *host = NSApp ? find_host_window() : nil;
        NSScreen *screen = host.screen ?: NSScreen.mainScreen;
        if (!screen) return 0;
        NSSize size = [screen convertRectToBacking:screen.frame].size;
        // What the panel can do at all. How much it lends right now changes with every other window.
        out->headroom = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
        out->width = (uint32_t)MAX(size.width, 0);
        out->height = (uint32_t)MAX(size.height, 0);
        return 1;
    }
}
