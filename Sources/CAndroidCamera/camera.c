#ifdef __ANDROID__
#include "CAndroidCamera.h"
#include <camera/NdkCameraManager.h>
#include <media/NdkImageReader.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

void pac_cameras(void (*found)(void *context, const char *identifier), void *context) {
  ACameraManager *manager = ACameraManager_create();
  ACameraIdList *list = NULL;
  if (ACameraManager_getCameraIdList(manager, &list) == ACAMERA_OK && list) {
    for (int i = 0; i < list->numCameras; i++) found(context, list->cameraIds[i]);
    ACameraManager_deleteCameraIdList(list);
  }
  ACameraManager_delete(manager);
}

static bool offers(ACameraMetadata *metadata, uint32_t tag, uint8_t value) {
  ACameraMetadata_const_entry entry;
  if (ACameraMetadata_getConstEntry(metadata, tag, &entry) != ACAMERA_OK) return false;
  for (uint32_t i = 0; i < entry.count; i++)
    if (entry.data.u8[i] == value) return true;
  return false;
}

bool pac_describe(const char *identifier, PACDescription *d) {
  memset(d, 0, sizeof(*d));
  ACameraManager *manager = ACameraManager_create();
  ACameraMetadata *metadata = NULL;
  if (ACameraManager_getCameraCharacteristics(manager, identifier, &metadata) != ACAMERA_OK || !metadata) {
    ACameraManager_delete(manager);
    return false;
  }
  ACameraMetadata_const_entry entry;
  d->facing = 2;
  if (ACameraMetadata_getConstEntry(metadata, ACAMERA_LENS_FACING, &entry) == ACAMERA_OK) d->facing = entry.data.u8[0];
  if (ACameraMetadata_getConstEntry(metadata, ACAMERA_SENSOR_ORIENTATION, &entry) == ACAMERA_OK)
    d->orientation = entry.data.i32[0];
  // Format, width, height and the shortest time a frame takes, in nanoseconds
  if (ACameraMetadata_getConstEntry(metadata, ACAMERA_SCALER_AVAILABLE_MIN_FRAME_DURATIONS, &entry) == ACAMERA_OK)
    for (uint32_t i = 0; i + 3 < entry.count && d->sizeCount < 96; i += 4) {
      if (entry.data.i64[i] != AIMAGE_FORMAT_YUV_420_888) continue;
      int64_t duration = entry.data.i64[i + 3];
      d->sizes[d->sizeCount].width = (int32_t)entry.data.i64[i + 1];
      d->sizes[d->sizeCount].height = (int32_t)entry.data.i64[i + 2];
      d->sizes[d->sizeCount++].fps = duration > 0 ? (int32_t)((1000000000 + duration / 2) / duration) : 30;
    }
  if (ACameraMetadata_getConstEntry(metadata, ACAMERA_CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES, &entry) == ACAMERA_OK)
    for (uint32_t i = 0; i + 1 < entry.count && d->rangeCount < 32; i += 2) {
      d->ranges[d->rangeCount].slowest = entry.data.i32[i];
      d->ranges[d->rangeCount++].fastest = entry.data.i32[i + 1];
    }
  d->locksExposure = offers(metadata, ACAMERA_CONTROL_AE_LOCK_AVAILABLE, 1);
  d->locksWhiteBalance = offers(metadata, ACAMERA_CONTROL_AWB_LOCK_AVAILABLE, 1);
  d->focuses = offers(metadata, ACAMERA_CONTROL_AF_AVAILABLE_MODES, ACAMERA_CONTROL_AF_MODE_AUTO);
  d->stabilizes =
    offers(metadata, ACAMERA_CONTROL_AVAILABLE_VIDEO_STABILIZATION_MODES, ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE_ON);
  ACameraMetadata_free(metadata);
  ACameraManager_delete(manager);
  return true;
}

struct PACImage { AImage *image; };

struct PACCamera {
  ACameraManager *manager;
  ACameraDevice *device;
  AImageReader *reader;
  ANativeWindow *window;
  ACaptureSessionOutput *output;
  ACaptureSessionOutputContainer *outputs;
  ACameraOutputTarget *target;
  ACaptureRequest *request;
  ACameraCaptureSession *session;
  ACameraDevice_StateCallbacks deviceCallbacks;
  ACameraCaptureSession_stateCallbacks sessionCallbacks;
  ACameraCaptureSession_captureCallbacks captureCallbacks;
  AImageReader_ImageListener listener;
  PACFrame frame;
  PACStopped stopped;
  void *context;
  pthread_mutex_t lock;
  PACValues values;
  bool closing;
};

static void disconnected(void *context, ACameraDevice *device) {
  PACCamera *c = context;
  if (!c->closing) c->stopped(c->context, 1);
}
static void failed(void *context, ACameraDevice *device, int error) {
  PACCamera *c = context;
  if (!c->closing) c->stopped(c->context, 2);
}
static void sessionChanged(void *context, ACameraCaptureSession *session) {}

static void completed(void *context, ACameraCaptureSession *session, ACaptureRequest *request, const ACameraMetadata *result) {
  PACCamera *c = context;
  ACameraMetadata_const_entry entry;
  pthread_mutex_lock(&c->lock);
  if (ACameraMetadata_getConstEntry(result, ACAMERA_SENSOR_SENSITIVITY, &entry) == ACAMERA_OK) c->values.iso = entry.data.i32[0];
  if (ACameraMetadata_getConstEntry(result, ACAMERA_SENSOR_EXPOSURE_TIME, &entry) == ACAMERA_OK)
    c->values.exposureNanoseconds = entry.data.i64[0];
  if (ACameraMetadata_getConstEntry(result, ACAMERA_LENS_FOCUS_DISTANCE, &entry) == ACAMERA_OK)
    c->values.focusDistance = entry.data.f[0];
  pthread_mutex_unlock(&c->lock);
}

static void imageAvailable(void *context, AImageReader *reader) {
  PACCamera *c = context;
  AImage *image = NULL;
  if (AImageReader_acquireLatestImage(reader, &image) != AMEDIA_OK || !image) return;
  if (!c->closing) {
    int32_t width = 0, height = 0;
    int64_t time = 0;
    AImage_getWidth(image, &width);
    AImage_getHeight(image, &height);
    AImage_getTimestamp(image, &time);
    PACImage wrapped = {image};
    c->frame(c->context, &wrapped, width, height, (double)time / 1e9);
  }
  AImage_delete(image);
}

static void apply(ACaptureRequest *request, PACSettings s) {
  uint8_t on = 1, off = 0;
  uint8_t af = s.locksFocus ? ACAMERA_CONTROL_AF_MODE_AUTO : ACAMERA_CONTROL_AF_MODE_CONTINUOUS_VIDEO;
  ACaptureRequest_setEntry_u8(request, ACAMERA_CONTROL_AF_MODE, 1, &af);
  ACaptureRequest_setEntry_u8(request, ACAMERA_CONTROL_AE_LOCK, 1, s.locksExposure ? &on : &off);
  ACaptureRequest_setEntry_u8(request, ACAMERA_CONTROL_AWB_LOCK, 1, s.locksWhiteBalance ? &on : &off);
  uint8_t stabilization = s.stabilization ? ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE_ON : ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE_OFF;
  ACaptureRequest_setEntry_u8(request, ACAMERA_CONTROL_VIDEO_STABILIZATION_MODE, 1, &stabilization);
  int32_t range[2] = {s.slowestFPS, s.fastestFPS};
  if (s.fastestFPS > 0) ACaptureRequest_setEntry_i32(request, ACAMERA_CONTROL_AE_TARGET_FPS_RANGE, 2, range);
}

PACCamera *pac_open(const char *identifier, PACSettings settings, PACFrame frame, PACStopped stopped, void *context, int32_t *status) {
  PACCamera *c = calloc(1, sizeof(PACCamera));
  pthread_mutex_init(&c->lock, NULL);
  c->frame = frame;
  c->stopped = stopped;
  c->context = context;
  c->manager = ACameraManager_create();
  c->deviceCallbacks = (ACameraDevice_StateCallbacks){c, disconnected, failed};
  c->sessionCallbacks = (ACameraCaptureSession_stateCallbacks){c, sessionChanged, sessionChanged, sessionChanged};
  c->captureCallbacks = (ACameraCaptureSession_captureCallbacks){.context = c, .onCaptureCompleted = completed};
  c->listener = (AImageReader_ImageListener){c, imageAvailable};
  camera_status_t result = ACameraManager_openCamera(c->manager, identifier, &c->deviceCallbacks, &c->device);
  if (result == ACAMERA_OK
      && AImageReader_new(settings.width, settings.height, AIMAGE_FORMAT_YUV_420_888, 3, &c->reader) != AMEDIA_OK)
    result = ACAMERA_ERROR_INVALID_PARAMETER;
  if (result == ACAMERA_OK) {
    AImageReader_setImageListener(c->reader, &c->listener);
    AImageReader_getWindow(c->reader, &c->window);
    ANativeWindow_acquire(c->window);
    ACaptureSessionOutputContainer_create(&c->outputs);
    ACaptureSessionOutput_create(c->window, &c->output);
    ACaptureSessionOutputContainer_add(c->outputs, c->output);
    ACameraOutputTarget_create(c->window, &c->target);
    result = ACameraDevice_createCaptureRequest(c->device, TEMPLATE_RECORD, &c->request);
  }
  if (result == ACAMERA_OK) {
    ACaptureRequest_addTarget(c->request, c->target);
    apply(c->request, settings);
    result = ACameraDevice_createCaptureSession(c->device, c->outputs, &c->sessionCallbacks, &c->session);
  }
  if (result == ACAMERA_OK)
    result = ACameraCaptureSession_setRepeatingRequest(c->session, &c->captureCallbacks, 1, &c->request, NULL);
  *status = result;
  if (result != ACAMERA_OK) {
    pac_close(c);
    return NULL;
  }
  return c;
}

int32_t pac_change(PACCamera *c, PACSettings settings) {
  apply(c->request, settings);
  return ACameraCaptureSession_setRepeatingRequest(c->session, &c->captureCallbacks, 1, &c->request, NULL);
}

PACValues pac_values(PACCamera *c) {
  pthread_mutex_lock(&c->lock);
  PACValues values = c->values;
  pthread_mutex_unlock(&c->lock);
  return values;
}

void pac_close(PACCamera *c) {
  if (!c) return;
  c->closing = true;
  if (c->session) {
    ACameraCaptureSession_stopRepeating(c->session);
    ACameraCaptureSession_close(c->session);
  }
  if (c->device) ACameraDevice_close(c->device);
  if (c->request) ACaptureRequest_free(c->request);
  if (c->target) ACameraOutputTarget_free(c->target);
  if (c->output) ACaptureSessionOutput_free(c->output);
  if (c->outputs) ACaptureSessionOutputContainer_free(c->outputs);
  // Waits for a callback under way.
  if (c->reader) {
    AImageReader_setImageListener(c->reader, NULL);
    AImageReader_delete(c->reader);
  }
  if (c->window) ANativeWindow_release(c->window);
  if (c->manager) ACameraManager_delete(c->manager);
  pthread_mutex_destroy(&c->lock);
  free(c);
}

void pac_copy(const PACImage *wrapped, uint8_t *nv12, bool flips) {
  AImage *image = wrapped->image;
  int32_t width = 0, height = 0;
  AImage_getWidth(image, &width);
  AImage_getHeight(image, &height);
  uint8_t *y, *u, *v;
  int length, yRow = 0, uvRow = 0, uvStep = 0;
  if (AImage_getPlaneData(image, 0, &y, &length) != AMEDIA_OK || AImage_getPlaneData(image, 1, &u, &length) != AMEDIA_OK
      || AImage_getPlaneData(image, 2, &v, &length) != AMEDIA_OK)
    return;
  AImage_getPlaneRowStride(image, 0, &yRow);
  AImage_getPlaneRowStride(image, 1, &uvRow);
  AImage_getPlanePixelStride(image, 1, &uvStep);
  for (int32_t row = 0; row < height; row++) {
    const uint8_t *from = y + (size_t)(flips ? height - 1 - row : row) * yRow;
    uint8_t *to = nv12 + (size_t)row * width;
    if (!flips) memcpy(to, from, width);
    else for (int32_t x = 0; x < width; x++) to[x] = from[width - 1 - x];
  }
  uint8_t *colors = nv12 + (size_t)width * height;
  int32_t columns = width / 2, rows = height / 2;
  for (int32_t row = 0; row < rows; row++) {
    size_t offset = (size_t)(flips ? rows - 1 - row : row) * uvRow;
    uint8_t *to = colors + (size_t)row * width;
    // Already interleaved the same way
    if (!flips && uvStep == 2 && v == u + 1) {
      memcpy(to, u + offset, columns * 2);
      continue;
    }
    for (int32_t x = 0; x < columns; x++) {
      size_t at = offset + (size_t)(flips ? columns - 1 - x : x) * uvStep;
      to[x * 2] = u[at];
      to[x * 2 + 1] = v[at];
    }
  }
}

/// One plane of `channels` interleaved bytes, averaging where it shrinks a lot and interpolating otherwise.
static void scalePlane(const uint8_t *source, int32_t sw, int32_t sh, uint8_t *target, int32_t tw, int32_t th, int32_t row,
                       int32_t channels) {
  if (tw <= 0 || th <= 0) return;
  int32_t *columns = malloc(sizeof(int32_t) * tw);
  for (int32_t x = 0; x < tw; x++) {
    int64_t at = tw > 1 ? (((int64_t)(2 * x + 1) * sw << 8) / (2 * tw)) - 128 : 0;
    columns[x] = (int32_t)(at < 0 ? 0 : at > ((int64_t)(sw - 1) << 8) ? (int64_t)(sw - 1) << 8 : at);
  }
  for (int32_t y = 0; y < th; y++) {
    int64_t at = th > 1 ? (((int64_t)(2 * y + 1) * sh << 8) / (2 * th)) - 128 : 0;
    if (at < 0) at = 0;
    if (at > ((int64_t)(sh - 1) << 8)) at = (int64_t)(sh - 1) << 8;
    int32_t y0 = (int32_t)(at >> 8), y1 = y0 + 1 < sh ? y0 + 1 : y0, fy = (int32_t)(at & 255);
    const uint8_t *a = source + (size_t)y0 * sw * channels, *b = source + (size_t)y1 * sw * channels;
    uint8_t *to = target + (size_t)y * row;
    for (int32_t x = 0; x < tw; x++) {
      int32_t x0 = columns[x] >> 8, x1 = x0 + 1 < sw ? x0 + 1 : x0, fx = columns[x] & 255;
      for (int32_t c = 0; c < channels; c++) {
        int32_t top = a[x0 * channels + c] * (256 - fx) + a[x1 * channels + c] * fx;
        int32_t bottom = b[x0 * channels + c] * (256 - fx) + b[x1 * channels + c] * fx;
        to[x * channels + c] = (uint8_t)((top * (256 - fy) + bottom * fy + 32768) >> 16);
      }
    }
  }
  free(columns);
}

void pac_scale(const uint8_t *source, int32_t sw, int32_t sh, uint8_t *target, int32_t tw, int32_t th) {
  size_t luma = (size_t)tw * th;
  if (sw == tw && sh == th) {
    memcpy(target, source, luma * 3 / 2);
    return;
  }
  // The largest even size with the picture's shape.
  int32_t w = tw, h = (int32_t)((int64_t)tw * sh / sw);
  if (h > th) {
    h = th;
    w = (int32_t)((int64_t)th * sw / sh);
  }
  w &= ~1;
  h &= ~1;
  int32_t left = ((tw - w) / 2) & ~1, top = ((th - h) / 2) & ~1;
  if (w != tw || h != th) {
    memset(target, 16, luma);
    memset(target + luma, 128, luma / 2);
  }
  scalePlane(source, sw, sh, target + (size_t)top * tw + left, w, h, tw, 1);
  scalePlane(source + (size_t)sw * sh, sw / 2, sh / 2, target + luma + (size_t)(top / 2) * tw + left, w / 2, h / 2, tw, 2);
}

static inline uint8_t clamp(int32_t value) { return value < 0 ? 0 : value > 255 ? 255 : (uint8_t)value; }

void pac_rgba(const uint8_t *nv12, int32_t width, int32_t height, uint8_t *rgba) {
  const uint8_t *colors = nv12 + (size_t)width * height;
  for (int32_t y = 0; y < height; y++) {
    const uint8_t *luma = nv12 + (size_t)y * width, *uv = colors + (size_t)(y / 2) * width;
    uint8_t *to = rgba + (size_t)y * width * 4;
    for (int32_t x = 0; x < width; x++, to += 4) {
      int32_t l = luma[x] << 16, u = uv[x & ~1] - 128, v = uv[x | 1] - 128;
      to[0] = clamp((l + 91881 * v + 32768) >> 16);
      to[1] = clamp((l - 22554 * u - 46802 * v + 32768) >> 16);
      to[2] = clamp((l + 116130 * u + 32768) >> 16);
      to[3] = 255;
    }
  }
}
#endif
