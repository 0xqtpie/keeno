#include "keeno_image.h"
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <math.h>
#include <string.h>

static int number(CFDictionaryRef props, CFStringRef key) {
    CFNumberRef n = CFDictionaryGetValue(props, key);
    int v = 0;
    return n && CFGetTypeID(n) == CFNumberGetTypeID() && CFNumberGetValue(n, kCFNumberIntType, &v) ? v : 0;
}

// SOI is already checked. Segment payloads can contain entire JPEGs (EXIF
// thumbnails), so only search for marker prefixes inside entropy-coded scans.
static bool jpeg_complete(const uint8_t *bytes, size_t len) {
    size_t pos = 2;
    bool in_scan = false, saw_data = false;
    while (pos < len) {
        if (in_scan) {
            const uint8_t *prefix = memchr(bytes + pos, 0xff, len - pos);
            if (!prefix) return false;
            if (prefix != bytes + pos) saw_data = true;
            pos = (size_t)(prefix - bytes);
        }
        if (bytes[pos] != 0xff) return false;
        while (pos < len && bytes[pos] == 0xff) ++pos; // marker fill
        if (pos == len) return false;
        uint8_t marker = bytes[pos++];
        if (marker == 0x00 || (marker >= 0xd0 && marker <= 0xd7)) {
            if (!in_scan) return false;
            if (marker == 0x00) saw_data = true;
            continue; // stuffed FF or restart
        }
        if (marker == 0x01) continue; // standalone TEM
        if (in_scan && !saw_data) return false;
        if (marker == 0xd9) return saw_data;
        if (marker < 0xc0 || marker == 0xd8 || len - pos < 2) return false;

        // Length includes the length word. Progressive scans can have tables
        // and other length-delimited segments between them.
        size_t size = ((size_t)bytes[pos] << 8) | bytes[pos + 1];
        if (size < 2 || size > len - pos) return false;
        in_scan = marker == 0xda;
        if (in_scan) {
            if (size < 8 || size > 14 || size != 6u + 2u * bytes[pos + 2]) return false;
            saw_data = false;
        }
        pos += size;
    }
    return false;
}

// Window.upload_image takes straight alpha. Opaque posters need no conversion.
static void straighten(uint8_t *out, size_t count) {
    for (size_t i = 0; i < count; ++i, out += 4) {
        unsigned a = out[3];
        if (a && a < 255) {
            for (int c = 0; c < 3; ++c) {
                unsigned v = (255u * out[c] + a / 2) / a;
                out[c] = (uint8_t)(v > 255 ? 255 : v);
            }
        }
    }
}

int32_t keeno_image_frame(const uint8_t *bytes, size_t len, double aspect, uint32_t lines,
                          uint8_t *out, size_t capacity, uint32_t *w, uint32_t *h) {
    if (!bytes || !w || !h || len < 2 || len > 33554432 || !(aspect >= 0.5 && aspect <= 3)) return -1;
    bool jpeg = bytes[0] == 0xff && bytes[1] == 0xd8;
    bool png = len >= 8 && !memcmp(bytes, "\x89PNG\r\n\x1a\n", 8);
    bool webp = len >= 12 && !memcmp(bytes, "RIFF", 4) && !memcmp(bytes + 8, "WEBP", 4);
    if (!jpeg && !png && !webp) return 0;
    // ImageIO will happily render part of a truncated picture. Never cache one.
    if (jpeg && !jpeg_complete(bytes, len)) return -1;
    if (png && (len < 20 || memcmp(bytes + len - 8, "IEND\xae\x42\x60\x82", 8))) return -1;

    int32_t result = -1;
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, bytes, (CFIndex)len, kCFAllocatorNull);
    CGImageSourceRef source = data ? CGImageSourceCreateWithData(data, NULL) : NULL;
    CFDictionaryRef props = NULL, options = NULL;
    CFNumberRef limit = NULL;
    CGImageRef image = NULL;
    CGColorSpaceRef space = NULL;
    CGContextRef ctx = NULL;
    if (!source || CGImageSourceGetStatus(source) != kCGImageStatusComplete) goto done;
    props = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
    if (!props) goto done;
    int x = number(props, kCGImagePropertyPixelWidth), y = number(props, kCGImagePropertyPixelHeight);
    if (x <= 0 || y <= 0 || x > 32768 || y > 32768 || (int64_t)x * y > 32000000) goto done;
    int orientation = number(props, kCGImagePropertyOrientation);
    if (orientation >= 5 && orientation <= 8) { int tmp = x; x = y; y = tmp; }

    // Compute the crop in oriented pixels. Scale the *whole* image enough to cover it.
    *h = (uint32_t)fmax(1, fmin(y, round(x / aspect)));
    if (lines && *h > lines) *h = lines;
    *w = (uint32_t)fmax(1, fmin(x, round(*h * aspect)));
    if (!out || capacity < (size_t)*w * *h * 4) { result = 2; goto done; }
    int edge = (int)ceil(fmax(x, y) * fmax((double)*w / x, (double)*h / y));
    limit = CFNumberCreate(NULL, kCFNumberIntType, &edge);
    if (!limit) goto done;
    const void *keys[] = { kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceCreateThumbnailWithTransform,
                           kCGImageSourceThumbnailMaxPixelSize, kCGImageSourceShouldCacheImmediately };
    const void *values[] = { kCFBooleanTrue, kCFBooleanTrue, limit, kCFBooleanTrue };
    options = CFDictionaryCreate(NULL, keys, values, 4, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!options) goto done;
    image = CGImageSourceCreateThumbnailAtIndex(source, 0, options);
    if (!image) { result = 0; goto done; }
    if (CGImageSourceGetStatusAtIndex(source, 0) != kCGImageStatusComplete) goto done;
    double iw = CGImageGetWidth(image), ih = CGImageGetHeight(image);
    if (!iw || !ih) goto done;
    space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!space) goto done;
    ctx = CGBitmapContextCreate(out, *w, *h, 8, *w * 4, space,
                               kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!ctx) goto done;
    double scale = fmax(*w / iw, *h / ih);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake((*w - iw * scale) / 2, (*h - ih * scale) / 2, iw * scale, ih * scale), image);
    if (!jpeg) straighten(out, (size_t)*w * *h);
    result = 1;
done:
    if (ctx) CGContextRelease(ctx);
    if (space) CGColorSpaceRelease(space);
    if (image) CGImageRelease(image);
    if (options) CFRelease(options);
    if (limit) CFRelease(limit);
    if (props) CFRelease(props);
    if (source) CFRelease(source);
    if (data) CFRelease(data);
    return result;
}
