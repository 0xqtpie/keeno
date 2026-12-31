// Hashes come from CommonCrypto. macOS offers Ed25519 only to Swift, so the curve is here: the public
// domain TweetNaCl (Bernstein, van Gastel, Janssen, Lange, Schwabe, Smetsers), cut down to verifying,
// with the checks that it leaves out. It is slow and simple; a signature takes about a millisecond.

#include "keeno_verify.h"

#include <CommonCrypto/CommonDigest.h>
#include <string.h>

// CommonCrypto counts bytes in 32 bits.
#define CHUNK ((size_t)1 << 30)

int32_t keeno_verify_sha256(const uint8_t *data, size_t len, uint8_t *out, size_t out_len) {
    if (out_len != CC_SHA256_DIGEST_LENGTH) return 0;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    for (size_t at = 0; at < len; at += CHUNK) {
        CC_SHA256_Update(&ctx, data + at, (CC_LONG)(len - at < CHUNK ? len - at : CHUNK));
    }
    CC_SHA256_Final(out, &ctx);
    return 1;
}

// ---- The field: integers modulo 2^255 - 19, in 16 limbs of 16 bits, not always reduced ----

typedef int64_t gf[16];

static const gf kZero = {0}, kOne = {1};
static const gf kD = {0x78a3, 0x1359, 0x4dca, 0x75eb, 0xd8ab, 0x4141, 0x0a4d, 0x0070,
                      0xe898, 0x7779, 0x4079, 0x8cc7, 0xfe73, 0x2b6f, 0x6cee, 0x5203};
static const gf k2D = {0xf159, 0x26b2, 0x9b94, 0xebd6, 0xb156, 0x8283, 0x149a, 0x00e0,
                       0xd130, 0xeef3, 0x80f2, 0x198e, 0xfce7, 0x56df, 0xd9dc, 0x2406};
// The base point.
static const gf kX = {0xd51a, 0x8f25, 0x2d60, 0xc956, 0xa7b2, 0x9525, 0xc760, 0x692c,
                      0xdc5c, 0xfdd6, 0xe231, 0xc0a4, 0x53fe, 0xcd6e, 0x36d3, 0x2169};
static const gf kY = {0x6658, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666,
                      0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666};
// A square root of -1.
static const gf kI = {0xa0b0, 0x4a0e, 0x1b27, 0xc4ee, 0xe478, 0xad2f, 0x1806, 0x2f43,
                      0xd7a7, 0x3dfb, 0x0099, 0x2b4d, 0xdf0b, 0x4fc1, 0x2480, 0x2b83};

static void copy(gf o, const gf a) { memcpy(o, a, sizeof(gf)); }

static void carry(gf o) {
    for (int i = 0; i < 16; i++) {
        int64_t c = o[i] >> 16;
        o[i] -= c * 65536;
        if (i < 15) o[i + 1] += c;
        else o[0] += 38 * c;
    }
}

static void add(gf o, const gf a, const gf b) {
    for (int i = 0; i < 16; i++) o[i] = a[i] + b[i];
}

static void sub(gf o, const gf a, const gf b) {
    for (int i = 0; i < 16; i++) o[i] = a[i] - b[i];
}

static void mul(gf o, const gf a, const gf b) {
    int64_t t[31] = {0};
    for (int i = 0; i < 16; i++)
        for (int j = 0; j < 16; j++) t[i + j] += a[i] * b[j];
    for (int i = 0; i < 15; i++) t[i] += 38 * t[i + 16];
    memcpy(o, t, sizeof(gf));
    carry(o);
    carry(o);
}

static void invert(gf o, const gf a) { // a^(p - 2)
    gf c;
    copy(c, a);
    for (int i = 253; i >= 0; i--) {
        mul(c, c, c);
        if (i != 2 && i != 4) mul(c, c, a);
    }
    copy(o, c);
}

static void pow_2523(gf o, const gf a) { // a^((p - 5) / 8)
    gf c;
    copy(c, a);
    for (int i = 250; i >= 0; i--) {
        mul(c, c, c);
        if (i != 1) mul(c, c, a);
    }
    copy(o, c);
}

// Fully reduced, little-endian.
static void encode(uint8_t out[32], const gf a) {
    gf t, m;
    copy(t, a);
    carry(t);
    carry(t);
    carry(t);
    for (int round = 0; round < 2; round++) { // take p away, twice, if it fits
        m[0] = t[0] - 0xffed;
        for (int i = 1; i < 15; i++) {
            m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1);
            m[i - 1] &= 0xffff;
        }
        m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1);
        int too_far = (int)((m[15] >> 16) & 1);
        m[14] &= 0xffff;
        if (!too_far) copy(t, m);
    }
    for (int i = 0; i < 16; i++) {
        out[2 * i] = (uint8_t)(t[i] & 0xff);
        out[2 * i + 1] = (uint8_t)(t[i] >> 8);
    }
}

static void decode(gf o, const uint8_t in[32]) {
    for (int i = 0; i < 16; i++) o[i] = in[2 * i] + (int64_t)in[2 * i + 1] * 256;
    o[15] &= 0x7fff;
}

static int equal(const gf a, const gf b) {
    uint8_t x[32], y[32];
    encode(x, a);
    encode(y, b);
    return memcmp(x, y, 32) == 0;
}

static int is_odd(const gf a) {
    uint8_t x[32];
    encode(x, a);
    return x[0] & 1;
}

// ---- The curve, in extended coordinates: x = X/Z, y = Y/Z, T = XY/Z ----

typedef gf point[4];

static void set_neutral(point p) {
    copy(p[0], kZero);
    copy(p[1], kOne);
    copy(p[2], kOne);
    copy(p[3], kZero);
}

// p += q. Holds for all points, equal ones too.
static void point_add(point p, point q) {
    gf a, b, c, d, t, e, f, g, h;
    sub(a, p[1], p[0]);
    sub(t, q[1], q[0]);
    mul(a, a, t);
    add(b, p[0], p[1]);
    add(t, q[0], q[1]);
    mul(b, b, t);
    mul(c, p[3], q[3]);
    mul(c, c, k2D);
    mul(d, p[2], q[2]);
    add(d, d, d);
    sub(e, b, a);
    sub(f, d, c);
    add(g, d, c);
    add(h, b, a);
    mul(p[0], e, f);
    mul(p[1], h, g);
    mul(p[2], g, f);
    mul(p[3], e, h);
}

// out = scalar * p.
static void point_scale(point out, point p, const uint8_t scalar[32]) {
    set_neutral(out);
    for (int i = 255; i >= 0; i--) {
        point twin;
        memcpy(twin, out, sizeof(point));
        point_add(out, twin);
        if ((scalar[i / 8] >> (i & 7)) & 1) point_add(out, p);
    }
}

static void point_encode(uint8_t out[32], point p) {
    gf inverse, x, y;
    invert(inverse, p[2]);
    mul(x, p[0], inverse);
    mul(y, p[1], inverse);
    encode(out, y);
    out[31] ^= (uint8_t)(is_odd(x) << 7);
}

// The point that `in` names, negated. Returns 0 if there is none, or if it has a shorter name.
static int point_decode_negated(point out, const uint8_t in[32]) {
    gf num, den, den2, den4, den6, t, check;
    uint8_t again[32];
    copy(out[2], kOne);
    decode(out[1], in);
    encode(again, out[1]);
    if (memcmp(again, in, 31) != 0 || again[31] != (in[31] & 0x7f)) return 0;

    // x^2 = (y^2 - 1) / (d y^2 + 1)
    mul(num, out[1], out[1]);
    mul(den, num, kD);
    sub(num, num, out[2]);
    add(den, out[2], den);
    mul(den2, den, den);
    mul(den4, den2, den2);
    mul(den6, den4, den2);
    mul(t, den6, num);
    mul(t, t, den);
    pow_2523(t, t);
    mul(t, t, num);
    mul(t, t, den);
    mul(t, t, den);
    mul(out[0], t, den);
    mul(check, out[0], out[0]);
    mul(check, check, den);
    if (!equal(check, num)) mul(out[0], out[0], kI);
    mul(check, out[0], out[0]);
    mul(check, check, den);
    if (!equal(check, num)) return 0;

    if (equal(out[0], kZero) && in[31] >> 7) return 0; // there is no negative zero
    if (is_odd(out[0]) == in[31] >> 7) sub(out[0], kZero, out[0]);
    mul(out[3], out[0], out[1]);
    return 1;
}

// Points of small order: what they sign says nothing, since 8 times them is the neutral element.
static int is_small(point p) {
    point q, twin;
    memcpy(q, p, sizeof(point));
    for (int i = 0; i < 3; i++) {
        memcpy(twin, q, sizeof(point));
        point_add(q, twin);
    }
    return equal(q[0], kZero) && equal(q[1], q[2]);
}

// ---- Scalars, modulo the order of the base point ----

static const int64_t kL[32] = {0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7,
                               0xa2, 0xde, 0xf9, 0xde, 0x14, 0,    0,    0,    0,    0,    0,
                               0,    0,    0,    0,    0,    0,    0,    0,    0,    0x10};

static int is_below_order(const uint8_t s[32]) {
    for (int i = 31; i >= 0; i--) {
        if (s[i] != kL[i]) return s[i] < kL[i];
    }
    return 0;
}

// A 64-byte little-endian number modulo the order.
static void reduce(uint8_t out[32], const uint8_t in[64]) {
    int64_t x[64], c;
    for (int i = 0; i < 64; i++) x[i] = in[i];
    for (int i = 63; i >= 32; i--) {
        c = 0;
        int j;
        for (j = i - 32; j < i - 12; j++) {
            x[j] += c - 16 * x[i] * kL[j - (i - 32)];
            c = (x[j] + 128) >> 8;
            x[j] -= c * 256;
        }
        x[j] += c;
        x[i] = 0;
    }
    c = 0;
    for (int j = 0; j < 32; j++) {
        x[j] += c - (x[31] >> 4) * kL[j];
        c = x[j] >> 8;
        x[j] &= 255;
    }
    for (int j = 0; j < 32; j++) x[j] -= c * kL[j];
    for (int i = 0; i < 32; i++) {
        if (i < 31) x[i + 1] += x[i] >> 8;
        out[i] = (uint8_t)(x[i] & 255);
    }
}

int32_t keeno_verify_ed25519(const uint8_t *key, size_t key_len, const uint8_t *message,
                             size_t message_len, const uint8_t *signature, size_t signature_len) {
    if (key_len != 32 || signature_len != 64) return 0;
    point a, base, expected, part;
    if (!is_below_order(signature + 32) || !point_decode_negated(a, key) || is_small(a)) return 0;

    uint8_t digest[CC_SHA512_DIGEST_LENGTH], challenge[32], r[32];
    CC_SHA512_CTX ctx;
    CC_SHA512_Init(&ctx);
    CC_SHA512_Update(&ctx, signature, 32);
    CC_SHA512_Update(&ctx, key, 32);
    for (size_t at = 0; at < message_len; at += CHUNK) {
        CC_SHA512_Update(&ctx, message + at, (CC_LONG)(message_len - at < CHUNK ? message_len - at : CHUNK));
    }
    CC_SHA512_Final(digest, &ctx);
    reduce(challenge, digest);

    // R = S B - challenge A, compared by name, so that R has to be canonical as well.
    copy(base[0], kX);
    copy(base[1], kY);
    copy(base[2], kOne);
    mul(base[3], kX, kY);
    point_scale(expected, base, signature + 32);
    point_scale(part, a, challenge);
    point_add(expected, part);
    point_encode(r, expected);
    return memcmp(r, signature, 32) == 0;
}
