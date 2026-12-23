// PlatformCamera on Android: the NDK's camera, and MediaCodec's encoder and decoder.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __ANDROID__

// MARK: Pictures (NV12: a plane of brightness, then one of interleaved colour, rows without padding)

/// Fits `source` into `target` on black.
void pac_scale(const uint8_t *source, int32_t sourceWidth, int32_t sourceHeight, uint8_t *target, int32_t targetWidth,
               int32_t targetHeight);

/// NV12 (full range BT.601, as cameras give it) to RGBA.
void pac_rgba(const uint8_t *nv12, int32_t width, int32_t height, uint8_t *rgba);

// MARK: Cameras

typedef struct { int32_t width, height, fps; } PACPictureSize;
typedef struct { int32_t slowest, fastest; } PACRange;

typedef struct {
  /// 0 front, 1 back, 2 external
  int32_t facing;
  /// Degrees the picture is turned from the device's natural orientation
  int32_t orientation;
  int32_t sizeCount;
  PACPictureSize sizes[96];
  int32_t rangeCount;
  PACRange ranges[32];
  bool locksExposure, locksWhiteBalance, focuses, stabilizes;
} PACDescription;

/// Calls `found` with each camera's identifier.
void pac_cameras(void (*found)(void *context, const char *identifier), void *context);
bool pac_describe(const char *identifier, PACDescription *description);

// MARK: Capture

typedef struct PACCamera PACCamera;

typedef struct {
  int32_t width, height;
  /// One of the camera's ranges of frame rates
  int32_t slowestFPS, fastestFPS;
  /// Stays where it is, instead of adjusting all the time
  bool locksFocus, locksExposure, locksWhiteBalance;
  bool stabilization;
} PACSettings;

typedef struct {
  int32_t iso;
  int64_t exposureNanoseconds;
  /// Dioptres: 0 is far away
  float focusDistance;
} PACValues;

/// A picture, on the camera's own thread: `pac_copy` reads it, during the call only.
typedef struct PACImage PACImage;
typedef void (*PACFrame)(void *context, const PACImage *image, int32_t width, int32_t height, double time);
/// The camera stopped by itself: 1 disconnected (another app took it), 2 failed.
typedef void (*PACStopped)(void *context, int32_t reason);

/// NULL when it doesn't open, with the NDK's reason in `status`. Blocks for a moment.
PACCamera *pac_open(const char *identifier, PACSettings settings, PACFrame frame, PACStopped stopped, void *context,
                    int32_t *status);
/// Changes everything but the size.
int32_t pac_change(PACCamera *camera, PACSettings settings);
PACValues pac_values(PACCamera *camera);
/// No callback runs when it has returned. Not from a callback.
void pac_close(PACCamera *camera);
/// The picture as NV12 into width * height * 3 / 2 bytes, turned upside down if `flips`.
void pac_copy(const PACImage *image, uint8_t *nv12, bool flips);

// MARK: Encoder

typedef struct PACEncoder PACEncoder;
/// An encoded frame in Annex B, on the encoder's own thread. `configuration`: only parameter sets.
typedef void (*PACEncoded)(void *context, const uint8_t *data, size_t length, int64_t microseconds, bool isKeyframe,
                           bool configuration);

PACEncoder *pac_encoder_create(bool hevc, int32_t width, int32_t height, int32_t fps, int32_t bitrate, float keyframeInterval,
                               PACEncoded encoded, void *context, int32_t *status);
/// 0, -1 when the encoder is busy (the frame is skipped), or MediaCodec's error.
int32_t pac_encoder_encode(PACEncoder *encoder, const uint8_t *nv12, int32_t width, int32_t height, int64_t microseconds);
void pac_encoder_bitrate(PACEncoder *encoder, int32_t bitrate);
void pac_encoder_keyframe(PACEncoder *encoder);
void pac_encoder_destroy(PACEncoder *encoder);
bool pac_encodes_hevc(void);
/// Where the next NAL unit's start code is from `from` on (its first zero), and in `unit` where the unit begins; `length`
/// when there's none.
size_t pac_next_unit(const uint8_t *data, size_t length, size_t from, size_t *unit);

// MARK: Decoder

typedef struct PACDecoder PACDecoder;
/// The size of the pictures, on the decoder's own thread, when it's known and when it changes.
typedef void (*PACSize)(void *context, int32_t width, int32_t height);

/// Draws into `window`, an ANativeWindow it keeps a reference to.
PACDecoder *pac_decoder_create(bool hevc, void *window, int32_t width, int32_t height, PACSize size, void *context,
                               int32_t *status);
/// One access unit in Annex B, its parameter sets in front on keyframes. 0, -1 when no buffer came free, or an error.
int32_t pac_decoder_decode(PACDecoder *decoder, const uint8_t *data, size_t length, int64_t microseconds);
void pac_decoder_destroy(PACDecoder *decoder);
void pac_window_retain(void *window);
void pac_window_release(void *window);
#endif
