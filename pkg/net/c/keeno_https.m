#import <Foundation/Foundation.h>

#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/event.h>
#include <time.h>
#include <unistd.h>

#include "keeno_https.h"

#if !__has_feature(objc_arc)
#error "compile with -fobjc-arc"
#endif

// A descriptor that `kqueue` and `poll` report as readable from `ring` until `silence`, so that a
// caller can wait for it in its own way. -1 if there is none left.
static int make_bell(void) {
    int bell = kqueue();
    struct kevent add;
    EV_SET(&add, 0, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
    if (bell >= 0 && kevent(bell, &add, 1, NULL, 0, NULL) != 0) {
        close(bell);
        bell = -1;
    }
    return bell;
}

static void ring(int bell) {
    struct kevent trigger;
    EV_SET(&trigger, 0, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
    if (bell >= 0) (void)kevent(bell, &trigger, 1, NULL, 0, NULL);
}

static void silence(int bell) {
    struct kevent rung;
    struct timespec now = {0, 0};
    if (bell >= 0) (void)kevent(bell, NULL, 0, &rung, 1, &now);
}

// The delegate queue writes the response fields. The owning thread reads them only after `settled`
// is signalled, and never after a timeout, so they need no lock.
@interface KeenoHttpsRequest : NSObject <NSURLSessionDataDelegate>
@end

@implementation KeenoHttpsRequest {
  @package
    // Owning thread only.
    keeno_https_outcome _outcome;
    uint64_t _deadline_ns;
    NSURLSessionDataTask *_task;

    // Set before the task starts.
    int _bell; // rings when the request has settled, or a stream has news
    dispatch_semaphore_t _settled;
    uint64_t _max_bytes;
    BOOL _follow_redirects;
    NSDictionary<NSString *, NSString *> *_headers;

    // Delegate queue until `_settled`, then the owning thread.
    keeno_https_outcome _result;
    uint16_t _status;
    NSMutableData *_body;
    NSData *_location;
    BOOL _left_origin;
}

- (instancetype)init {
    if ((self = [super init])) _bell = -1;
    return self;
}

// Not before the task has completed, because it holds its delegate until then.
- (void)dealloc {
    if (_bell >= 0) close(_bell);
}

static BOOL is_http(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    return ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]) &&
           url.host.length > 0;
}

static BOOL is_https(NSURL *url) {
    return [url.scheme.lowercaseString isEqualToString:@"https"];
}

static NSInteger port_of(NSURL *url) {
    return url.port ? url.port.integerValue : (is_https(url) ? 443 : 80);
}

static BOOL same_origin(NSURL *a, NSURL *b) {
    return is_https(a) == is_https(b) && port_of(a) == port_of(b) &&
           [a.host caseInsensitiveCompare:b.host] == NSOrderedSame;
}

// Headers that can't carry a credential, so they may follow a redirect to another origin.
static BOOL is_public_header(NSString *name) {
    static NSSet<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      names = [NSSet setWithArray:@[ @"accept", @"accept-language", @"content-type", @"range", @"user-agent" ]];
    });
    return [names containsObject:name.lowercaseString];
}

// A redirect that isn't followed comes back to the caller as its own 3xx response.
- (void)URLSession:(NSURLSession *)session
                          task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *))completionHandler {
    NSURL *from = response.URL ?: task.originalRequest.URL;
    BOOL has_body = ![request.HTTPMethod isEqualToString:@"GET"];
    BOOL downgrade = is_https(from) && !is_https(request.URL);
    _left_origin = _left_origin || !same_origin(from, request.URL);
    if (!_follow_redirects || !is_http(request.URL) || downgrade || (_left_origin && has_body)) {
        _location = [request.URL.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        completionHandler(nil);
        return;
    }
    NSMutableURLRequest *next = [request mutableCopy];
    for (NSString *name in _headers) {
        BOOL keep = !_left_origin || is_public_header(name);
        [next setValue:(keep ? _headers[name] : nil) forHTTPHeaderField:name];
    }
    completionHandler(next);
}

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    if ([response isKindOfClass:NSHTTPURLResponse.class]) {
        _status = (uint16_t)((NSHTTPURLResponse *)response).statusCode;
    }
    // -1 when the length is unknown.
    if (response.expectedContentLength > 0 && (uint64_t)response.expectedContentLength > _max_bytes) {
        _result = KEENO_HTTPS_BODY_TOO_LARGE;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)task
    didReceiveData:(NSData *)data {
    if (_result != KEENO_HTTPS_PENDING) return;
    if (data.length > _max_bytes - _body.length) {
        _result = KEENO_HTTPS_BODY_TOO_LARGE;
        _body = nil;
        [task cancel];
        return;
    }
    [_body appendData:data];
}

- (void)URLSession:(NSURLSession *)session
                    task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    if (_result == KEENO_HTTPS_PENDING) {
        BOOL timed_out = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorTimedOut;
        if (timed_out) _result = KEENO_HTTPS_TIMED_OUT;
        else if (error || _status == 0) _result = KEENO_HTTPS_UNREACHABLE;
        else _result = KEENO_HTTPS_OK;
    }
    dispatch_semaphore_signal(_settled);
    ring(_bell);
}

@end

// Redirects are followed as for any other request.
@interface KeenoHttpsStream : KeenoHttpsRequest
@end

@implementation KeenoHttpsStream {
  @package
    pthread_mutex_t _mu; // guards everything below, and `_status`
    pthread_cond_t _news;
    NSMutableData *_waiting;
    uint64_t _max_waiting;
    BOOL _has_head;
    keeno_https_outcome _end; // PENDING while more may come
}

- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&_mu, NULL);
        pthread_cond_init(&_news, NULL);
        _waiting = [NSMutableData data];
    }
    return self;
}

- (void)dealloc {
    pthread_cond_destroy(&_news);
    pthread_mutex_destroy(&_mu);
}

// Tells whoever waits. Call with `_mu` held.
- (void)tellNews {
    pthread_cond_broadcast(&_news);
    ring(_bell);
}

// The first reason stays.
- (void)endWith:(keeno_https_outcome)reason {
    pthread_mutex_lock(&_mu);
    if (_end == KEENO_HTTPS_PENDING) _end = reason;
    [self tellNews];
    pthread_mutex_unlock(&_mu);
}

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    BOOL is_answer = [response isKindOfClass:NSHTTPURLResponse.class];
    pthread_mutex_lock(&_mu);
    if (is_answer && _end == KEENO_HTTPS_PENDING) {
        _status = (uint16_t)((NSHTTPURLResponse *)response).statusCode;
        _has_head = YES;
    }
    [self tellNews];
    pthread_mutex_unlock(&_mu);
    completionHandler(is_answer ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)task
    didReceiveData:(NSData *)data {
    pthread_mutex_lock(&_mu);
    BOOL too_much = _end == KEENO_HTTPS_PENDING && data.length > _max_waiting - _waiting.length;
    if (too_much) _end = KEENO_HTTPS_BODY_TOO_LARGE;
    if (_end == KEENO_HTTPS_PENDING) [_waiting appendData:data];
    [self tellNews];
    pthread_mutex_unlock(&_mu);
    if (too_much) [task cancel];
}

- (void)URLSession:(NSURLSession *)session
                    task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    BOOL timed_out = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorTimedOut;
    [self endWith:timed_out ? KEENO_HTTPS_TIMED_OUT : error ? KEENO_HTTPS_UNREACHABLE : KEENO_HTTPS_ENDED];
}

@end

// Sessions for the whole process, so connections and TLS sessions are reused. They keep no cookies,
// cache or credentials. Requests that take a long time have a session of
// their own, and so do streams, which keep theirs for hours.
typedef enum { SESSION_QUICK, SESSION_SLOW, SESSION_STREAMS } session_kind;

static NSURLSession *shared_session(session_kind kind) {
    static NSURLSession *session, *slow_session, *stream_session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
      config.HTTPMaximumConnectionsPerHost = 16;
      config.HTTPCookieStorage = nil;
      config.HTTPShouldSetCookies = NO;
      config.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
      config.URLCache = nil;
      config.URLCredentialStorage = nil;
      config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
      config.TLSMinimumSupportedProtocolVersion = tls_protocol_version_TLSv12;
      // Each request sets its own shorter deadline; see `keeno_https_wait`.
      config.timeoutIntervalForResource = UINT32_MAX / 1000.0;
      session = [NSURLSession sessionWithConfiguration:config];
      slow_session = [NSURLSession sessionWithConfiguration:config];
      stream_session = [NSURLSession sessionWithConfiguration:config];
    });
    return kind == SESSION_STREAMS ? stream_session : kind == SESSION_SLOW ? slow_session : session;
}

static BOOL is_hex(uint8_t c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

// Parses an absolute http(s) URL, encoding characters a URL can't hold, such as the raw `|` in many
// addon URLs. `NSURL` would do that too, but then also turns every `%20` already there into `%2520`.
static NSURL *parse_url(const uint8_t *bytes, size_t len) {
    NSMutableData *encoded = [NSMutableData dataWithCapacity:len];
    size_t slashes = 0;
    for (size_t i = 0; i < len; i++) {
        uint8_t c = bytes[i];
        if (c <= ' ' || c == 0x7f) return nil;
        // The host ends at the third slash, or at a query or fragment. `NSURL` encodes the host.
        if (c == '/') slashes++;
        if (slashes < 3 && (c == '?' || c == '#')) slashes = 3;
        BOOL escape = c == '%' && len - i > 2 && is_hex(bytes[i + 1]) && is_hex(bytes[i + 2]);
        BOOL legal = c < 0x80 && (c == '%' ? escape : !strchr("\"<>[\\]^`{|}", c));
        if (slashes < 3 || legal) {
            [encoded appendBytes:&c length:1];
        } else {
            char hex[4];
            snprintf(hex, sizeof hex, "%%%02X", c);
            [encoded appendBytes:hex length:3];
        }
    }
    NSString *text = [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding];
    NSURL *url = text.length > 0 ? [NSURL URLWithString:text] : nil;
    return is_http(url) ? url : nil;
}

static BOOL is_token(const uint8_t *bytes, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (bytes[i] <= ' ' || bytes[i] >= 0x7f || strchr("\"(),/:;<=>?@[\\]{}", bytes[i])) return NO;
    }
    return len > 0;
}

static BOOL is_field_value(const uint8_t *bytes, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if ((bytes[i] < ' ' && bytes[i] != '\t') || bytes[i] == 0x7f) return NO;
    }
    return YES;
}

// Takes one length-prefixed field off the front of `*at`, or returns NO.
static BOOL take_field(const uint8_t **at, size_t *left, const uint8_t **field, size_t *field_len) {
    if (*left < 4) return NO;
    const uint8_t *p = *at;
    size_t len = (size_t)p[0] | (size_t)p[1] << 8 | (size_t)p[2] << 16 | (size_t)p[3] << 24;
    if (len > *left - 4) return NO;
    *field = p + 4;
    *field_len = len;
    *at = p + 4 + len;
    *left -= 4 + len;
    return YES;
}

// The caller's headers, or nil if one is malformed. A repeated name keeps its last value.
static NSDictionary<NSString *, NSString *> *parse_headers(const uint8_t *bytes, size_t len) {
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    while (len > 0) {
        const uint8_t *name, *value;
        size_t name_len, value_len;
        if (!take_field(&bytes, &len, &name, &name_len) || !is_token(name, name_len)) return nil;
        if (!take_field(&bytes, &len, &value, &value_len) || !is_field_value(value, value_len)) return nil;
        NSString *key = [[NSString alloc] initWithBytes:name length:name_len encoding:NSASCIIStringEncoding];
        NSString *text = [[NSString alloc] initWithBytes:value length:value_len encoding:NSUTF8StringEncoding];
        if (!text) return nil;
        for (NSString *seen in headers.allKeys) {
            if ([seen caseInsensitiveCompare:key] == NSOrderedSame) [headers removeObjectForKey:seen];
        }
        headers[key] = text;
    }
    return headers;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static KeenoHttpsRequest *borrow(const keeno_https_request *request) {
    return (__bridge KeenoHttpsRequest *)request;
}

keeno_https_request *keeno_https_start(int32_t method, const uint8_t *url, size_t url_len,
                                       const uint8_t *headers, size_t headers_len,
                                       const uint8_t *body, size_t body_len, uint32_t timeout_ms,
                                       uint64_t max_bytes, int32_t follow_redirects,
                                       int32_t is_slow) {
    @autoreleasepool {
        KeenoHttpsRequest *request = [KeenoHttpsRequest new];
        NSURL *target = parse_url(url, url_len);
        NSDictionary<NSString *, NSString *> *fields = parse_headers(headers, headers_len);
        if (!target) {
            request->_outcome = KEENO_HTTPS_INVALID_URL;
        } else if (!fields) {
            request->_outcome = KEENO_HTTPS_INVALID_HEADER;
        } else {
            NSMutableURLRequest *message = [NSMutableURLRequest requestWithURL:target];
            message.HTTPMethod = method == KEENO_HTTPS_POST    ? @"POST"
                                 : method == KEENO_HTTPS_PATCH ? @"PATCH"
                                                               : @"GET";
            message.timeoutInterval = timeout_ms / 1000.0;
            if (body_len > 0) message.HTTPBody = [NSData dataWithBytes:body length:body_len];
            for (NSString *name in fields) [message setValue:fields[name] forHTTPHeaderField:name];

            request->_headers = fields;
            request->_max_bytes = max_bytes;
            request->_follow_redirects = follow_redirects != 0;
            request->_body = [NSMutableData data];
            request->_settled = dispatch_semaphore_create(0);
            request->_bell = make_bell();
            request->_deadline_ns = now_ns() + (uint64_t)timeout_ms * NSEC_PER_MSEC;
            request->_task = [shared_session(is_slow ? SESSION_SLOW : SESSION_QUICK) dataTaskWithRequest:message];
            request->_task.delegate = request;
            [request->_task resume];
        }
        return (keeno_https_request *)CFBridgingRetain(request);
    }
}

int32_t keeno_https_wait(keeno_https_request *handle, uint32_t slice_ms) {
    @autoreleasepool {
        KeenoHttpsRequest *request = borrow(handle);
        if (request->_outcome != KEENO_HTTPS_PENDING) return request->_outcome;

        uint64_t now = now_ns();
        uint64_t left = request->_deadline_ns > now ? request->_deadline_ns - now : 0;
        uint64_t slice = MIN(left, (uint64_t)slice_ms * NSEC_PER_MSEC);
        if (dispatch_semaphore_wait(request->_settled, dispatch_time(DISPATCH_TIME_NOW, (int64_t)slice)) == 0) {
            request->_outcome = request->_result;
        } else if (now_ns() >= request->_deadline_ns) {
            // The delegate may still be running, so its fields stay unread from here on.
            [request->_task cancel];
            request->_outcome = KEENO_HTTPS_TIMED_OUT;
        }
        return request->_outcome;
    }
}

int32_t keeno_https_bell(const keeno_https_request *handle) { return borrow(handle)->_bell; }

uint16_t keeno_https_response_status(const keeno_https_request *handle) {
    KeenoHttpsRequest *request = borrow(handle);
    return request->_outcome == KEENO_HTTPS_OK ? request->_status : 0;
}

uint64_t keeno_https_response_body_len(const keeno_https_request *handle) {
    KeenoHttpsRequest *request = borrow(handle);
    return request->_outcome == KEENO_HTTPS_OK ? request->_body.length : 0;
}

uint64_t keeno_https_response_copy_body(const keeno_https_request *handle, uint8_t *out, size_t out_len) {
    @autoreleasepool {
        size_t len = MIN(out_len, (size_t)keeno_https_response_body_len(handle));
        if (len > 0) memcpy(out, borrow(handle)->_body.bytes, len);
        return len;
    }
}

uint64_t keeno_https_response_location_len(const keeno_https_request *handle) {
    KeenoHttpsRequest *request = borrow(handle);
    return request->_outcome == KEENO_HTTPS_OK ? request->_location.length : 0;
}

uint64_t keeno_https_response_copy_location(const keeno_https_request *handle, uint8_t *out, size_t out_len) {
    @autoreleasepool {
        size_t len = MIN(out_len, (size_t)keeno_https_response_location_len(handle));
        if (len > 0) memcpy(out, borrow(handle)->_location.bytes, len);
        return len;
    }
}

void keeno_https_response_free(keeno_https_request *handle) {
    @autoreleasepool {
        KeenoHttpsRequest *request = CFBridgingRelease(handle);
        if (request->_outcome == KEENO_HTTPS_PENDING) [request->_task cancel];
        // The task retains its delegate until it completes; don't also hold the task.
        request->_task = nil;
    }
}

// -------------------------------------------------------------------- streams

static pthread_mutex_t g_streams_mu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSNumber *, KeenoHttpsStream *> *g_streams;
static uint64_t g_last_stream;

// The reference keeps the stream alive for the caller, also if another thread closes it meanwhile.
static KeenoHttpsStream *find_stream(uint64_t id, BOOL take) {
    pthread_mutex_lock(&g_streams_mu);
    KeenoHttpsStream *stream = g_streams[@(id)];
    if (take) [g_streams removeObjectForKey:@(id)];
    pthread_mutex_unlock(&g_streams_mu);
    return stream;
}

uint64_t keeno_https_stream_open(const uint8_t *url, size_t url_len, const uint8_t *headers,
                                 size_t headers_len, uint32_t idle_ms, uint64_t max_waiting) {
    @autoreleasepool {
        KeenoHttpsStream *stream = [KeenoHttpsStream new];
        NSURL *target = parse_url(url, url_len);
        NSDictionary<NSString *, NSString *> *fields = parse_headers(headers, headers_len);
        if (!target || !fields) {
            stream->_end = target ? KEENO_HTTPS_INVALID_HEADER : KEENO_HTTPS_INVALID_URL;
        } else {
            NSMutableURLRequest *message = [NSMutableURLRequest requestWithURL:target];
            message.timeoutInterval = idle_ms / 1000.0; // starts again with everything that arrives
            for (NSString *name in fields) [message setValue:fields[name] forHTTPHeaderField:name];
            stream->_headers = fields;
            stream->_follow_redirects = YES;
            stream->_max_waiting = max_waiting;
            stream->_bell = make_bell();
            stream->_task = [shared_session(SESSION_STREAMS) dataTaskWithRequest:message];
            stream->_task.delegate = stream;
        }
        pthread_mutex_lock(&g_streams_mu);
        if (!g_streams) g_streams = [NSMutableDictionary dictionary];
        uint64_t id = ++g_last_stream;
        g_streams[@(id)] = stream;
        pthread_mutex_unlock(&g_streams_mu);
        [stream->_task resume];
        return id;
    }
}

// Waits for news until `deadline_ns`. Returns NO once that has passed. Call with `_mu` held.
static BOOL wait_for_news(KeenoHttpsStream *stream, uint64_t deadline_ns) {
    uint64_t now = now_ns();
    if (now >= deadline_ns) return NO;
    uint64_t left = deadline_ns - now;
    struct timespec span = {(time_t)(left / NSEC_PER_SEC), (long)(left % NSEC_PER_SEC)};
    (void)pthread_cond_timedwait_relative_np(&stream->_news, &stream->_mu, &span);
    return YES;
}

int32_t keeno_https_stream_bell(uint64_t id) {
    @autoreleasepool {
        KeenoHttpsStream *stream = find_stream(id, NO);
        return stream ? stream->_bell : -1;
    }
}

int32_t keeno_https_stream_wait_head(uint64_t id, uint32_t slice_ms) {
    @autoreleasepool {
        KeenoHttpsStream *stream = find_stream(id, NO);
        if (!stream) return KEENO_HTTPS_ENDED;
        uint64_t deadline = now_ns() + (uint64_t)slice_ms * NSEC_PER_MSEC;
        pthread_mutex_lock(&stream->_mu);
        while (!stream->_has_head && stream->_end == KEENO_HTTPS_PENDING && wait_for_news(stream, deadline)) {}
        // An answer that is already over is still an answer, unless we stopped it.
        int32_t outcome = stream->_has_head ? KEENO_HTTPS_OK : (int32_t)stream->_end;
        if (outcome == KEENO_HTTPS_PENDING) silence(stream->_bell);
        pthread_mutex_unlock(&stream->_mu);
        return outcome;
    }
}

uint16_t keeno_https_stream_status(uint64_t id) {
    @autoreleasepool {
        KeenoHttpsStream *stream = find_stream(id, NO);
        if (!stream) return 0;
        pthread_mutex_lock(&stream->_mu);
        uint16_t status = stream->_status;
        pthread_mutex_unlock(&stream->_mu);
        return status;
    }
}

int64_t keeno_https_stream_read(uint64_t id, uint8_t *out, size_t out_len, uint32_t slice_ms) {
    @autoreleasepool {
        KeenoHttpsStream *stream = find_stream(id, NO);
        if (!stream) return -KEENO_HTTPS_ENDED;
        uint64_t deadline = now_ns() + (uint64_t)slice_ms * NSEC_PER_MSEC;
        pthread_mutex_lock(&stream->_mu);
        while (stream->_waiting.length == 0 && stream->_end == KEENO_HTTPS_PENDING && wait_for_news(stream, deadline)) {}
        size_t len = MIN(out_len, stream->_waiting.length);
        int64_t result = (int64_t)len;
        if (len > 0) {
            memcpy(out, stream->_waiting.bytes, len);
            [stream->_waiting replaceBytesInRange:NSMakeRange(0, len) withBytes:NULL length:0];
        } else if (stream->_waiting.length == 0) {
            result = -(int64_t)stream->_end;
            if (result == 0) silence(stream->_bell);
        }
        pthread_mutex_unlock(&stream->_mu);
        return result;
    }
}

static void stop_stream(KeenoHttpsStream *stream) {
    if (!stream) return;
    pthread_mutex_lock(&stream->_mu);
    stream->_end = KEENO_HTTPS_ENDED;
    stream->_has_head = NO;
    stream->_waiting.length = 0;
    [stream tellNews];
    pthread_mutex_unlock(&stream->_mu);
    [stream->_task cancel];
}

void keeno_https_stream_stop(uint64_t id) {
    @autoreleasepool { stop_stream(find_stream(id, NO)); }
}

// The task holds its delegate until it completes, which cancelling makes it do. The stream still holds
// the task then, but not the other way round any more.
void keeno_https_stream_close(uint64_t id) {
    @autoreleasepool { stop_stream(find_stream(id, YES)); }
}
