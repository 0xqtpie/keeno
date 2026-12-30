// HTTPS over macOS `NSURLSession`, for keeno.net's `LiveHttps` layer.
//
// Start a request, wait on it until it settles, copy the response out, free it. One thread owns
// each request handle; different handles may be used on different threads at once.

#ifndef KEENO_HTTPS_H
#define KEENO_HTTPS_H

#include <stddef.h>
#include <stdint.h>

typedef struct keeno_https_request keeno_https_request;

typedef enum {
    KEENO_HTTPS_PENDING = 0,
    KEENO_HTTPS_OK = 1,
    KEENO_HTTPS_UNREACHABLE = 2,
    KEENO_HTTPS_TIMED_OUT = 3,
    KEENO_HTTPS_INVALID_URL = 4,
    KEENO_HTTPS_INVALID_HEADER = 5,
    KEENO_HTTPS_BODY_TOO_LARGE = 6,
} keeno_https_outcome;

typedef enum {
    KEENO_HTTPS_GET = 0,
    KEENO_HTTPS_POST = 1,
    KEENO_HTTPS_PATCH = 2,
} keeno_https_method;

// Starts a request and returns at once. Every input is copied. Never returns NULL: a request that
// can't be sent settles immediately with the reason, without touching the network.
//
// `headers` is a run of fields, name then value for each header; a field is its length as a
// little-endian u32, then its bytes. `timeout_ms` bounds the whole exchange, redirects and body
// included. `max_bytes` bounds the body after decompression. With `follow_redirects` 0, a redirect is
// never followed: it is the response, and its target can be read as the location. Requests with
// `is_slow` share no connections with the others.
keeno_https_request *keeno_https_start(int32_t method, const uint8_t *url, size_t url_len,
                                       const uint8_t *headers, size_t headers_len,
                                       const uint8_t *body, size_t body_len, uint32_t timeout_ms,
                                       uint64_t max_bytes, int32_t follow_redirects,
                                       int32_t is_slow);

// Waits up to `slice_ms` and returns a `keeno_https_outcome`. Once it isn't PENDING it is final.
int32_t keeno_https_wait(keeno_https_request *request, uint32_t slice_ms);

// The response. Zero unless the outcome is OK.
uint16_t keeno_https_response_status(const keeno_https_request *request);
uint64_t keeno_https_response_body_len(const keeno_https_request *request);

// Copies up to `out_len` body bytes into `out` and returns how many.
uint64_t keeno_https_response_copy_body(const keeno_https_request *request, uint8_t *out,
                                        size_t out_len);

// Where a redirect that wasn't followed leads, as an absolute URL in UTF-8: its length in bytes, 0
// for any other response, and up to `out_len` bytes of it.
uint64_t keeno_https_response_location_len(const keeno_https_request *request);
uint64_t keeno_https_response_copy_location(const keeno_https_request *request, uint8_t *out,
                                            size_t out_len);

// Cancels the request if it is still running, and releases it with its response.
void keeno_https_response_free(keeno_https_request *request);

#endif
