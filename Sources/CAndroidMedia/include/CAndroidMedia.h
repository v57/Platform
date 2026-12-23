// PlatformMedia's conversions on Android: MediaCodec between an extractor and an MP4 muxer.
#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __ANDROID__
/// How far it is, 0 to 1, a few times a second at most; false stops the conversion.
typedef bool (*PAMProgress)(void *context, double done);

typedef struct {
  /// 0 leaves the pictures out (an audio file), 1 H.264, 2 HEVC
  int32_t video;
  /// 0 to 1
  double quality;
  /// Bits a second of sound; 0 keeps AAC as it is and makes other sound AAC at 128 kbit/s
  int32_t audioBitrate;
} PAMSettings;

/// Converts the file open at `input` (`size` bytes) into the empty one at `output`, an MP4. Blocks until it's done. NULL,
/// or why not (a constant).
const char *pam_convert(int input, int64_t size, int output, PAMSettings settings, PAMProgress progress, void *context);
#endif
