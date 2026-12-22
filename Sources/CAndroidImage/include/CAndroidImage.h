// Pictures through Android's own decoder and encoder (AImageDecoder and AndroidBitmap_compress in libjnigraphics,
// Android 11 and later). The library targets Android 9, so the functions are looked up when they are first used; every
// call here fails on a system without them.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// The size of the picture in `path`, turned the way its EXIF orientation says.
bool platform_image_size(const char *path, int32_t *width, int32_t *height);

/// Decodes the picture scaled to `width` × `height` into `pixels` (premultiplied sRGB RGBA, `width * 4` bytes a row).
bool platform_image_decode(const char *path, int32_t width, int32_t height, void *pixels);

/// Writes premultiplied sRGB RGBA as a PNG, or as a JPEG with `quality` 0…100 when it isn't negative.
bool platform_image_write(const char *path, const void *pixels, uint32_t width, uint32_t height, int32_t quality);
