#ifdef __ANDROID__
#include "CAndroidCamera.h"
#include <android/native_window.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaFormat.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// MARK: Encoder

struct PACEncoder {
  AMediaCodec *codec;
  PACEncoded encoded;
  void *context;
  pthread_t thread;
  atomic_int stopping, failure;
  int32_t width, height;
  /// How the encoder's buffers are laid out: bytes a row, rows of brightness before the colour, NV12 or three planes
  int32_t stride, slice;
  bool planar;
  uint8_t *scaled;
};

static const char *type(bool hevc) { return hevc ? "video/hevc" : "video/avc"; }

static void *encoderOutput(void *context) {
  PACEncoder *e = context;
  pthread_setname_np(pthread_self(), "camera-encoder");
  while (!atomic_load(&e->stopping)) {
    AMediaCodecBufferInfo info;
    ssize_t index = AMediaCodec_dequeueOutputBuffer(e->codec, &info, 100000);
    if (index >= 0) {
      size_t capacity = 0;
      uint8_t *data = AMediaCodec_getOutputBuffer(e->codec, (size_t)index, &capacity);
      if (data && info.size > 0)
        e->encoded(e->context, data + info.offset, (size_t)info.size, info.presentationTimeUs, info.flags & 1,
                   info.flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG);
      AMediaCodec_releaseOutputBuffer(e->codec, (size_t)index, false);
    } else if (index != AMEDIACODEC_INFO_TRY_AGAIN_LATER && index != AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED
               && index != AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED) {
      atomic_store(&e->failure, (int)index);
      break;
    }
  }
  return NULL;
}

PACEncoder *pac_encoder_create(bool hevc, int32_t width, int32_t height, int32_t fps, int32_t bitrate, float keyframeInterval,
                               PACEncoded encoded, void *context, int32_t *status) {
  AMediaCodec *codec = AMediaCodec_createEncoderByType(type(hevc));
  if (!codec) {
    *status = AMEDIA_ERROR_UNSUPPORTED;
    return NULL;
  }
  AMediaFormat *format = AMediaFormat_new();
  AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, type(hevc));
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_BIT_RATE, bitrate);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_FRAME_RATE, fps);
  AMediaFormat_setFloat(format, AMEDIAFORMAT_KEY_I_FRAME_INTERVAL, keyframeInterval);
  AMediaFormat_setInt32(format, "max-bframes", 0);
  AMediaFormat_setInt32(format, "priority", 0);       // real time
  AMediaFormat_setInt32(format, "bitrate-mode", 1);   // variable
  AMediaFormat_setInt32(format, "color-range", 1);    // full, as the camera's
  AMediaFormat_setInt32(format, "color-standard", 2); // BT.601
  AMediaFormat_setInt32(format, "color-transfer", 3);
  // NV12, which every hardware encoder takes; the few software ones that don't take the flexible one, laid out as they say.
  const int32_t formats[] = {21, 0x7F420888};
  media_status_t result = AMEDIA_ERROR_UNKNOWN;
  for (int i = 0; i < 2; i++) {
    AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_COLOR_FORMAT, formats[i]);
    result = AMediaCodec_configure(codec, format, NULL, NULL, AMEDIACODEC_CONFIGURE_FLAG_ENCODE);
    if (result == AMEDIA_OK) break;
    AMediaCodec_delete(codec);
    codec = AMediaCodec_createEncoderByType(type(hevc));
    if (!codec) break;
  }
  AMediaFormat_delete(format);
  if (result == AMEDIA_OK) result = AMediaCodec_start(codec);
  if (result != AMEDIA_OK) {
    if (codec) AMediaCodec_delete(codec);
    *status = result;
    return NULL;
  }
  PACEncoder *e = calloc(1, sizeof(PACEncoder));
  e->codec = codec;
  e->encoded = encoded;
  e->context = context;
  e->width = width;
  e->height = height;
  e->stride = width;
  e->slice = height;
  AMediaFormat *input = AMediaCodec_getInputFormat(codec);
  if (input) {
    int32_t value = 0;
    if (AMediaFormat_getInt32(input, "stride", &value) && value >= width) e->stride = value;
    if (AMediaFormat_getInt32(input, "slice-height", &value) && value >= height) e->slice = value;
    if (AMediaFormat_getInt32(input, AMEDIAFORMAT_KEY_COLOR_FORMAT, &value)) e->planar = value == 19;
    AMediaFormat_delete(input);
  }
  e->scaled = malloc((size_t)width * height * 3 / 2);
  if (pthread_create(&e->thread, NULL, encoderOutput, e) != 0) {
    AMediaCodec_delete(codec);
    free(e->scaled);
    free(e);
    *status = AMEDIA_ERROR_UNKNOWN;
    return NULL;
  }
  *status = 0;
  return e;
}

int32_t pac_encoder_encode(PACEncoder *e, const uint8_t *nv12, int32_t width, int32_t height, int64_t time) {
  int failure = atomic_load(&e->failure);
  if (failure) return failure;
  ssize_t index = AMediaCodec_dequeueInputBuffer(e->codec, 5000);
  if (index < 0) return index == AMEDIACODEC_INFO_TRY_AGAIN_LATER ? -1 : (int32_t)index;
  const uint8_t *picture = nv12;
  if (width != e->width || height != e->height) {
    pac_scale(nv12, width, height, e->scaled, e->width, e->height);
    picture = e->scaled;
  }
  size_t capacity = 0;
  uint8_t *buffer = AMediaCodec_getInputBuffer(e->codec, (size_t)index, &capacity);
  size_t luma = (size_t)e->stride * e->slice, length = luma + (size_t)e->stride * (e->height / 2);
  // The last row may end without its padding.
  if (length > capacity) length = capacity;
  const uint8_t *colors = picture + (size_t)e->width * e->height;
  bool fits = buffer && capacity >= luma + (size_t)e->stride * (e->height / 2 - 1) + e->width;
  if (fits) {
    for (int32_t y = 0; y < e->height; y++) memcpy(buffer + (size_t)y * e->stride, picture + (size_t)y * e->width, e->width);
    if (e->planar) {
      uint8_t *u = buffer + luma, *v = u + (size_t)(e->stride / 2) * (e->slice / 2);
      for (int32_t y = 0; y < e->height / 2; y++)
        for (int32_t x = 0; x < e->width / 2; x++) {
          u[y * (e->stride / 2) + x] = colors[y * e->width + x * 2];
          v[y * (e->stride / 2) + x] = colors[y * e->width + x * 2 + 1];
        }
    } else {
      for (int32_t y = 0; y < e->height / 2; y++)
        memcpy(buffer + luma + (size_t)y * e->stride, colors + (size_t)y * e->width, e->width);
    }
  }
  media_status_t status = AMediaCodec_queueInputBuffer(e->codec, (size_t)index, 0, fits ? length : 0, (uint64_t)time, 0);
  return fits ? status : AMEDIA_ERROR_MALFORMED;
}

static void set(PACEncoder *e, const char *key, int32_t value) {
  AMediaFormat *parameters = AMediaFormat_new();
  AMediaFormat_setInt32(parameters, key, value);
  AMediaCodec_setParameters(e->codec, parameters);
  AMediaFormat_delete(parameters);
}

void pac_encoder_bitrate(PACEncoder *e, int32_t bitrate) { set(e, "video-bitrate", bitrate); }
void pac_encoder_keyframe(PACEncoder *e) { set(e, "request-sync", 0); }

void pac_encoder_destroy(PACEncoder *e) {
  if (!e) return;
  atomic_store(&e->stopping, 1);
  pthread_join(e->thread, NULL);
  AMediaCodec_stop(e->codec);
  AMediaCodec_delete(e->codec);
  free(e->scaled);
  free(e);
}

bool pac_encodes_hevc(void) {
  AMediaCodec *codec = AMediaCodec_createEncoderByType(type(true));
  if (codec) AMediaCodec_delete(codec);
  return codec != NULL;
}

size_t pac_next_unit(const uint8_t *data, size_t length, size_t from, size_t *unit) {
  for (size_t i = from; i + 3 <= length; i++) {
    const uint8_t *one = memchr(data + i, 1, length - i);
    if (!one) break;
    i = (size_t)(one - data);
    if (i >= from + 2 && data[i - 1] == 0 && data[i - 2] == 0) {
      *unit = i + 1;
      size_t start = i - 2;
      while (start > from && data[start - 1] == 0) start--;
      return start;
    }
  }
  *unit = length;
  return length;
}

// MARK: Decoder

struct PACDecoder {
  AMediaCodec *codec;
  ANativeWindow *window;
  PACSize size;
  void *context;
  pthread_t thread;
  atomic_int stopping, failure;
};

static void reportSize(PACDecoder *d) {
  AMediaFormat *format = AMediaCodec_getOutputFormat(d->codec);
  if (!format) return;
  int32_t width = 0, height = 0, left = 0, top = 0, right = 0, bottom = 0;
  AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_WIDTH, &width);
  AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_HEIGHT, &height);
  // The coded size is whole macroblocks; the picture is the crop.
  if (AMediaFormat_getInt32(format, "crop-right", &right) && AMediaFormat_getInt32(format, "crop-bottom", &bottom)) {
    AMediaFormat_getInt32(format, "crop-left", &left);
    AMediaFormat_getInt32(format, "crop-top", &top);
    width = right - left + 1;
    height = bottom - top + 1;
  }
  AMediaFormat_delete(format);
  if (width > 0 && height > 0) d->size(d->context, width, height);
}

static void *decoderOutput(void *context) {
  PACDecoder *d = context;
  pthread_setname_np(pthread_self(), "camera-decoder");
  while (!atomic_load(&d->stopping)) {
    AMediaCodecBufferInfo info;
    ssize_t index = AMediaCodec_dequeueOutputBuffer(d->codec, &info, 50000);
    if (index >= 0) AMediaCodec_releaseOutputBuffer(d->codec, (size_t)index, true);
    else if (index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) reportSize(d);
    else if (index != AMEDIACODEC_INFO_TRY_AGAIN_LATER && index != AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED) {
      atomic_store(&d->failure, (int)index);
      break;
    }
  }
  return NULL;
}

PACDecoder *pac_decoder_create(bool hevc, void *window, int32_t width, int32_t height, PACSize size, void *context, int32_t *status) {
  AMediaCodec *codec = AMediaCodec_createDecoderByType(type(hevc));
  if (!codec) {
    *status = AMEDIA_ERROR_UNSUPPORTED;
    return NULL;
  }
  AMediaFormat *format = AMediaFormat_new();
  AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, type(hevc));
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 4 << 20);
  AMediaFormat_setInt32(format, "low-latency", 1); // Android 11
  AMediaFormat_setInt32(format, "priority", 0);
  media_status_t result = AMediaCodec_configure(codec, format, window, NULL, 0);
  AMediaFormat_delete(format);
  if (result == AMEDIA_OK) result = AMediaCodec_start(codec);
  if (result != AMEDIA_OK) {
    AMediaCodec_delete(codec);
    *status = result;
    return NULL;
  }
  PACDecoder *d = calloc(1, sizeof(PACDecoder));
  d->codec = codec;
  d->window = window;
  ANativeWindow_acquire(d->window);
  d->size = size;
  d->context = context;
  if (pthread_create(&d->thread, NULL, decoderOutput, d) != 0) {
    AMediaCodec_delete(codec);
    ANativeWindow_release(d->window);
    free(d);
    *status = AMEDIA_ERROR_UNKNOWN;
    return NULL;
  }
  *status = 0;
  return d;
}

int32_t pac_decoder_decode(PACDecoder *d, const uint8_t *data, size_t length, int64_t time) {
  int failure = atomic_load(&d->failure);
  if (failure) return failure;
  ssize_t index = AMediaCodec_dequeueInputBuffer(d->codec, 20000);
  if (index < 0) return index == AMEDIACODEC_INFO_TRY_AGAIN_LATER ? -1 : (int32_t)index;
  size_t capacity = 0;
  uint8_t *buffer = AMediaCodec_getInputBuffer(d->codec, (size_t)index, &capacity);
  bool fits = buffer && length <= capacity;
  if (fits) memcpy(buffer, data, length);
  media_status_t status = AMediaCodec_queueInputBuffer(d->codec, (size_t)index, 0, fits ? length : 0, (uint64_t)time, 0);
  return fits ? status : AMEDIA_ERROR_MALFORMED;
}

void pac_decoder_destroy(PACDecoder *d) {
  if (!d) return;
  atomic_store(&d->stopping, 1);
  pthread_join(d->thread, NULL);
  AMediaCodec_stop(d->codec);
  AMediaCodec_delete(d->codec);
  ANativeWindow_release(d->window);
  free(d);
}

void pac_window_retain(void *window) { ANativeWindow_acquire(window); }
void pac_window_release(void *window) { ANativeWindow_release(window); }
#endif
