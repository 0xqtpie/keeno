// SHA-256 and Ed25519 signature checks, for keeno.net's updater. Nothing here handles a secret, so
// nothing needs to run in constant time.

#ifndef KEENO_VERIFY_H
#define KEENO_VERIFY_H

#include <stddef.h>
#include <stdint.h>

// Writes the 32-byte SHA-256 of `data` to `out`. Returns 1, or 0 if `out_len` isn't 32.
int32_t keeno_verify_sha256(const uint8_t *data, size_t len, uint8_t *out, size_t out_len);

// Whether `signature` is an Ed25519 signature (RFC 8032, 5.1.7) of `message` by the owner of `key`: 1 if
// so, and 0 for everything else, including keys and signatures of the wrong length. Encodings that
// aren't canonical are refused, and so are the few keys that would accept a signature by anybody, such
// as 32 zero bytes.
int32_t keeno_verify_ed25519(const uint8_t *key, size_t key_len, const uint8_t *message,
                             size_t message_len, const uint8_t *signature, size_t signature_len);

#endif
