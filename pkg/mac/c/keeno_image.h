#pragma once
#include <stddef.h>
#include <stdint.h>

// Borrowed slices. 1 = straight sRGB RGBA8, 2 = retry with w*h*4 bytes,
// 0 = unsupported (try Blood), -1 = reject even if a decoder is tolerant.
int32_t keeno_image_frame(const uint8_t *bytes, size_t len, double aspect, uint32_t lines,
                          uint8_t *out, size_t capacity, uint32_t *w, uint32_t *h);
