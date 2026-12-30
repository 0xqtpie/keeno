#import <Foundation/Foundation.h>

#include <stdio.h>
#include <string.h>
#include <time.h>

#include "keeno_https.h"

#if !__has_feature(objc_arc)
#error "compile with -fobjc-arc"
#endif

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
    [_headers enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
      BOOL keep = !self->_left_origin || is_public_header(name);
      [next setValue:(keep ? value : nil) forHTTPHeaderField:name];
    }];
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
}

@end

// One session for the whole process, so connections and TLS sessions are reused. It keeps no
// cookies, cache or credentials.
static NSURLSession *shared_session(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
      config.HTTPCookieStorage = nil;
      config.HTTPShouldSetCookies = NO;
      config.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
      config.URLCache = nil;
      config.URLCredentialStorage = nil;
      config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
      config.TLSMinimumSupportedProtocolVersion = tls_protocol_version_TLSv12;
      // Each request sets its own shorter deadline; see `keeno_https_wait`.
      config.timeoutIntervalForResource = UINT32_MAX / 1000.0;
      // The Mac app has up to ten requests open to one brain. With the usual six, three pictures and
      // three searches that hang would keep every other request from being sent.
      config.HTTPMaximumConnectionsPerHost = 16;
      session = [NSURLSession sessionWithConfiguration:config];
    });
    return session;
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
                                       uint64_t max_bytes, int32_t follow_redirects) {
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
            [fields enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
              [message setValue:value forHTTPHeaderField:name];
            }];

            request->_headers = fields;
            request->_max_bytes = max_bytes;
            request->_follow_redirects = follow_redirects != 0;
            request->_body = [NSMutableData data];
            request->_settled = dispatch_semaphore_create(0);
            request->_deadline_ns = now_ns() + (uint64_t)timeout_ms * NSEC_PER_MSEC;
            request->_task = [shared_session() dataTaskWithRequest:message];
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
