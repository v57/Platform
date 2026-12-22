#include "CAndroidImage.h"

#ifdef __ANDROID__
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>

// <android/imagedecoder.h> and <android/bitmap.h>, whose declarations are unavailable below Android 11.
typedef struct Decoder Decoder;
typedef struct Header Header;
typedef struct { uint32_t width, height, stride; int32_t format; uint32_t flags; } BitmapInfo;
enum { formatRGBA8888 = 1, compressJPEG = 0, compressPNG = 1, dataSpaceSRGB = 142671872 };

static struct {
    int (*create)(int fd, Decoder **);
    void (*destroy)(Decoder *);
    const Header *(*header)(const Decoder *);
    int32_t (*width)(const Header *);
    int32_t (*height)(const Header *);
    int (*setFormat)(Decoder *, int32_t);
    int (*setDataSpace)(Decoder *, int32_t);
    int (*setTargetSize)(Decoder *, int32_t, int32_t);
    size_t (*minimumStride)(Decoder *);
    int (*decode)(Decoder *, void *pixels, size_t stride, size_t size);
    int (*compress)(const BitmapInfo *, int32_t dataSpace, const void *pixels, int32_t format, int32_t quality, void *context,
                    bool (*write)(void *context, const void *data, size_t size));
    bool available;
} api;

static void load(void) {
    void *library = dlopen("libjnigraphics.so", RTLD_NOW);
    if (!library) return;
    api.create = dlsym(library, "AImageDecoder_createFromFd");
    api.destroy = dlsym(library, "AImageDecoder_delete");
    api.header = dlsym(library, "AImageDecoder_getHeaderInfo");
    api.width = dlsym(library, "AImageDecoderHeaderInfo_getWidth");
    api.height = dlsym(library, "AImageDecoderHeaderInfo_getHeight");
    api.setFormat = dlsym(library, "AImageDecoder_setAndroidBitmapFormat");
    api.setDataSpace = dlsym(library, "AImageDecoder_setDataSpace");
    api.setTargetSize = dlsym(library, "AImageDecoder_setTargetSize");
    api.minimumStride = dlsym(library, "AImageDecoder_getMinimumStride");
    api.decode = dlsym(library, "AImageDecoder_decodeImage");
    api.compress = dlsym(library, "AndroidBitmap_compress");
    api.available = api.create && api.destroy && api.header && api.width && api.height && api.setFormat
        && api.setDataSpace && api.setTargetSize && api.minimumStride && api.decode && api.compress;
}

static bool available(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, load);
    return api.available;
}

/// The decoder reads the file as it goes: both are closed with `closeDecoder`.
static Decoder *openDecoder(const char *path, int *fd) {
    if (!available()) return NULL;
    *fd = open(path, O_RDONLY | O_CLOEXEC);
    if (*fd < 0) return NULL;
    Decoder *decoder = NULL;
    if (api.create(*fd, &decoder) == 0 && decoder) return decoder;
    close(*fd);
    return NULL;
}

static void closeDecoder(Decoder *decoder, int fd) {
    api.destroy(decoder);
    close(fd);
}

bool platform_image_size(const char *path, int32_t *width, int32_t *height) {
    int fd;
    Decoder *decoder = openDecoder(path, &fd);
    if (!decoder) return false;
    const Header *header = api.header(decoder);
    *width = api.width(header);
    *height = api.height(header);
    closeDecoder(decoder, fd);
    return *width > 0 && *height > 0;
}

bool platform_image_decode(const char *path, int32_t width, int32_t height, void *pixels) {
    int fd;
    Decoder *decoder = openDecoder(path, &fd);
    if (!decoder) return false;
    api.setDataSpace(decoder, dataSpaceSRGB);
    const size_t stride = (size_t)width * 4;
    const bool decoded = api.setFormat(decoder, formatRGBA8888) == 0 && api.setTargetSize(decoder, width, height) == 0
        && api.minimumStride(decoder) == stride && api.decode(decoder, pixels, stride, stride * (size_t)height) == 0;
    closeDecoder(decoder, fd);
    return decoded;
}

static bool append(void *file, const void *data, size_t size) { return fwrite(data, 1, size, file) == size; }

bool platform_image_write(const char *path, const void *pixels, uint32_t width, uint32_t height, int32_t quality) {
    if (!available()) return false;
    FILE *file = fopen(path, "we");
    if (!file) return false;
    // No flags: premultiplied alpha.
    const BitmapInfo info = {.width = width, .height = height, .stride = width * 4, .format = formatRGBA8888};
    const bool png = quality < 0;
    const bool written = api.compress(&info, dataSpaceSRGB, pixels, png ? compressPNG : compressJPEG, png ? 100 : quality,
                                      file, append) == 0;
    return fclose(file) == 0 && written;
}
#endif
