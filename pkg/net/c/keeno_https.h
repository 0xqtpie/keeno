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
    KEENO_HTTPS_ENDED = 7, // streams only: the server finished, or we stopped listening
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

// A descriptor to wait on without blocking in here: `kqueue` and `poll` report it as readable once the
// request has settled. -1 if there is none, as for a request that settled at once. Closed some time
// after the request is freed. Ask `keeno_https_wait` for the outcome.
int32_t keeno_https_bell(const keeno_https_request *request);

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

// ---- Answers that never end, such as an event stream ----
//
// Streams are named by id, never by pointer, so stopping one from another thread is always safe: an id
// that was closed, or never existed, answers ENDED. One thread reads a stream; any may stop it.

// Starts a GET and returns at once. A request that can't be sent has already failed. Inputs are as for
// `keeno_https_start`. TLS and redirects are too: checked by macOS, and never from https to http. The
// server may stay silent for `idle_ms` at any time. `max_waiting` bounds the bytes that arrived and
// weren't read yet; more fails with BODY_TOO_LARGE.
uint64_t keeno_https_stream_open(const uint8_t *url, size_t url_len, const uint8_t *headers,
                                 size_t headers_len, uint32_t idle_ms, uint64_t max_waiting);

// Waits up to `slice_ms` for the answer's head: PENDING, OK, or why there will be none. macOS holds the
// head back until the first byte of the body is here, or its end.
int32_t keeno_https_stream_wait_head(uint64_t id, uint32_t slice_ms);
// The answer's status, 0 until its head is here.
uint16_t keeno_https_stream_status(uint64_t id);

// Waits up to `slice_ms` for bytes and moves up to `out_len` of them to `out`. Returns how many, 0 if
// none came, or a negated outcome once all are read and no more will come.
int64_t keeno_https_stream_read(uint64_t id, uint8_t *out, size_t out_len, uint32_t slice_ms);

// Like `keeno_https_bell`: readable from the moment there is something new until one of the two
// functions above finds nothing.
int32_t keeno_https_stream_bell(uint64_t id);

// Ends the stream and wakes its reader. What already arrived is dropped.
void keeno_https_stream_stop(uint64_t id);
// Stops the stream and releases it.
void keeno_https_stream_close(uint64_t id);

#endif
