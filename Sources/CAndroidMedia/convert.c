#ifdef __ANDROID__
#include "CAndroidMedia.h"
#include <android/native_window.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaExtractor.h>
#include <media/NdkMediaFormat.h>
#include <media/NdkMediaMuxer.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/// One track on its way through: read from its own extractor, decoded and encoded again, or copied as it is.
typedef struct {
  bool exists, isVideo, copies;
  AMediaExtractor *extractor;
  AMediaCodec *decoder, *encoder;
  ANativeWindow *surface;
  AMediaFormat *output;
  int32_t rotation;
  ssize_t muxed;
  bool read, decoded, encoded;
  /// Decoded sound the encoder has no room for yet
  ssize_t held;
  AMediaCodecBufferInfo heldInfo;
  int32_t heldOffset;
  int32_t rate, channels;
  int64_t time;
  uint8_t *sample;
  size_t capacity;
} Track;

static const char *prepareVideo(Track *t, AMediaFormat *source, const char *type, PAMSettings settings, int64_t size) {
  int32_t width = 0, height = 0, fps = 0;
  int64_t duration = 0;
  AMediaFormat_getInt32(source, AMEDIAFORMAT_KEY_WIDTH, &width);
  AMediaFormat_getInt32(source, AMEDIAFORMAT_KEY_HEIGHT, &height);
  AMediaFormat_getInt32(source, AMEDIAFORMAT_KEY_FRAME_RATE, &fps);
  AMediaFormat_getInt64(source, AMEDIAFORMAT_KEY_DURATION, &duration);
  AMediaFormat_getInt32(source, "rotation-degrees", &t->rotation);
  // The muxer turns the picture, not the decoder.
  AMediaFormat_setInt32(source, "rotation-degrees", 0);
  width &= ~1;
  height &= ~1;
  if (width <= 0 || height <= 0) return "This video has no size.";
  if (fps <= 0 || fps > 240) fps = 30;
  bool hevc = settings.video == 2;
  double quality = settings.quality < 0.05 ? 0.05 : settings.quality > 1 ? 1 : settings.quality;
  double rate = (double)width * height * (fps > 60 ? 60 : fps) * (0.012 + 0.11 * quality * quality) * (hevc ? 1 : 1.6);
  // No more than it had: it can't get better.
  if (duration > 0) {
    double had = (double)size * 8e6 / (double)duration;
    if (rate > had) rate = had;
  }
  if (rate < 150000) rate = 150000;
  if (rate > 100e6) rate = 100e6;

  const char *target = hevc ? "video/hevc" : "video/avc";
  t->encoder = AMediaCodec_createEncoderByType(target);
  if (!t->encoder) return "This device has no encoder for this format.";
  AMediaFormat *format = AMediaFormat_new();
  AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, target);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_FRAME_RATE, fps);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_BIT_RATE, (int32_t)rate);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_I_FRAME_INTERVAL, 5);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_COLOR_FORMAT, 0x7F000789); // from a surface
  AMediaFormat_setInt32(format, "max-bframes", 0);
  AMediaFormat_setInt32(format, "allow-frame-drop", 0);
  static const char *const colors[] = {"color-range", "color-standard", "color-transfer"};
  for (int i = 0; i < 3; i++) {
    int32_t value;
    if (AMediaFormat_getInt32(source, colors[i], &value)) AMediaFormat_setInt32(format, colors[i], value);
  }
  media_status_t status = AMediaCodec_configure(t->encoder, format, NULL, NULL, AMEDIACODEC_CONFIGURE_FLAG_ENCODE);
  AMediaFormat_delete(format);
  if (status == AMEDIA_OK) status = AMediaCodec_createInputSurface(t->encoder, &t->surface);
  if (status == AMEDIA_OK) status = AMediaCodec_start(t->encoder);
  if (status != AMEDIA_OK) return "This device’s encoder doesn’t take this video’s size.";
  t->decoder = AMediaCodec_createDecoderByType(type);
  if (!t->decoder || AMediaCodec_configure(t->decoder, source, t->surface, NULL, 0) != AMEDIA_OK
      || AMediaCodec_start(t->decoder) != AMEDIA_OK)
    return "This device can’t decode this video.";
  return NULL;
}

static const char *prepareAudio(Track *t, AMediaFormat *source, const char *type, PAMSettings settings) {
  if (settings.audioBitrate == 0 && strcmp(type, "audio/mp4a-latm") == 0) {
    t->copies = true;
    t->output = source;
    int32_t largest = 0;
    AMediaFormat_getInt32(source, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, &largest);
    t->capacity = largest > 65536 ? (size_t)largest : 65536;
    t->sample = malloc(t->capacity);
    return NULL;
  }
  t->rate = 44100;
  t->channels = 2;
  AMediaFormat_getInt32(source, AMEDIAFORMAT_KEY_SAMPLE_RATE, &t->rate);
  AMediaFormat_getInt32(source, AMEDIAFORMAT_KEY_CHANNEL_COUNT, &t->channels);
  AMediaFormat_setInt32(source, "pcm-encoding", 2); // 16 bits
  t->decoder = AMediaCodec_createDecoderByType(type);
  if (!t->decoder || AMediaCodec_configure(t->decoder, source, NULL, NULL, 0) != AMEDIA_OK
      || AMediaCodec_start(t->decoder) != AMEDIA_OK)
    return "This device can’t decode this sound.";
  t->encoder = AMediaCodec_createEncoderByType("audio/mp4a-latm");
  AMediaFormat *format = AMediaFormat_new();
  AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, "audio/mp4a-latm");
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_SAMPLE_RATE, t->rate);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_CHANNEL_COUNT, t->channels);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_BIT_RATE, settings.audioBitrate > 0 ? settings.audioBitrate : 128000);
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_AAC_PROFILE, 2); // LC
  AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, 65536);
  bool started = t->encoder && AMediaCodec_configure(t->encoder, format, NULL, NULL, AMEDIACODEC_CONFIGURE_FLAG_ENCODE) == AMEDIA_OK
    && AMediaCodec_start(t->encoder) == AMEDIA_OK;
  AMediaFormat_delete(format);
  return started ? NULL : "This device can’t encode this sound.";
}

/// The first track of its kind, with an extractor of its own.
static const char *prepare(Track *t, bool isVideo, int input, int64_t size, PAMSettings settings) {
  t->isVideo = isVideo;
  t->muxed = -1;
  t->held = -1;
  t->extractor = AMediaExtractor_new();
  if (AMediaExtractor_setDataSourceFd(t->extractor, input, 0, size) != AMEDIA_OK) return "This isn’t a video or a sound this device can read.";
  size_t count = AMediaExtractor_getTrackCount(t->extractor);
  for (size_t i = 0; i < count; i++) {
    AMediaFormat *format = AMediaExtractor_getTrackFormat(t->extractor, i);
    const char *type = NULL;
    if (AMediaFormat_getString(format, AMEDIAFORMAT_KEY_MIME, &type) && strncmp(type, isVideo ? "video/" : "audio/", 6) == 0) {
      AMediaExtractor_selectTrack(t->extractor, i);
      t->exists = true;
      const char *error = isVideo ? prepareVideo(t, format, type, settings, size) : prepareAudio(t, format, type, settings);
      if (t->output != format) AMediaFormat_delete(format);
      return error;
    }
    AMediaFormat_delete(format);
  }
  return NULL;
}

static void finish(Track *t) {
  if (t->decoder) { AMediaCodec_stop(t->decoder); AMediaCodec_delete(t->decoder); }
  if (t->encoder) { AMediaCodec_stop(t->encoder); AMediaCodec_delete(t->encoder); }
  if (t->surface) ANativeWindow_release(t->surface);
  if (t->extractor) AMediaExtractor_delete(t->extractor);
  if (t->output) AMediaFormat_delete(t->output);
  free(t->sample);
}

static bool isFailure(ssize_t index) {
  return index < 0 && index != AMEDIACODEC_INFO_TRY_AGAIN_LATER && index != AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED
    && index != AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED;
}

/// From the file to the decoder. Whether anything moved; `error` when something broke.
static bool feed(Track *t, const char **error) {
  if (t->read) return false;
  ssize_t index = AMediaCodec_dequeueInputBuffer(t->decoder, 0);
  if (index < 0) {
    if (isFailure(index)) *error = "The decoder stopped.";
    return false;
  }
  size_t capacity = 0;
  uint8_t *buffer = AMediaCodec_getInputBuffer(t->decoder, (size_t)index, &capacity);
  ssize_t size = AMediaExtractor_readSampleData(t->extractor, buffer, capacity);
  if (size < 0) {
    t->read = true;
    AMediaCodec_queueInputBuffer(t->decoder, (size_t)index, 0, 0, 0, AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM);
  } else {
    int64_t time = AMediaExtractor_getSampleTime(t->extractor);
    AMediaCodec_queueInputBuffer(t->decoder, (size_t)index, 0, (size_t)size, (uint64_t)(time < 0 ? 0 : time), 0);
    AMediaExtractor_advance(t->extractor);
  }
  return true;
}

/// From the decoder to the encoder: pictures through its surface, sound piece by piece.
static bool pass(Track *t, const char **error) {
  if (t->decoded) return false;
  if (t->held < 0) {
    t->held = AMediaCodec_dequeueOutputBuffer(t->decoder, &t->heldInfo, 0);
    t->heldOffset = 0;
    if (t->held < 0) {
      if (isFailure(t->held)) *error = "The decoder stopped.";
      if (t->held == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED && !t->isVideo) {
        AMediaFormat *format = AMediaCodec_getOutputFormat(t->decoder);
        AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_SAMPLE_RATE, &t->rate);
        AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_CHANNEL_COUNT, &t->channels);
        AMediaFormat_delete(format);
      }
      return false;
    }
  }
  bool isLast = t->heldInfo.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM;
  if (t->isVideo) {
    if (t->heldInfo.size > 0) AMediaCodec_releaseOutputBufferAtTime(t->decoder, (size_t)t->held, t->heldInfo.presentationTimeUs * 1000);
    else AMediaCodec_releaseOutputBuffer(t->decoder, (size_t)t->held, false);
    t->held = -1;
    if (isLast) {
      t->decoded = true;
      AMediaCodec_signalEndOfInputStream(t->encoder);
    }
    return true;
  }
  ssize_t index = AMediaCodec_dequeueInputBuffer(t->encoder, 0);
  if (index < 0) {
    if (isFailure(index)) *error = "The encoder stopped.";
    return false;
  }
  size_t room = 0, capacity = 0;
  uint8_t *target = AMediaCodec_getInputBuffer(t->encoder, (size_t)index, &room);
  const uint8_t *source = AMediaCodec_getOutputBuffer(t->decoder, (size_t)t->held, &capacity);
  int32_t frame = t->channels * 2, left = t->heldInfo.size - t->heldOffset;
  int32_t piece = left < (int32_t)room ? left : (int32_t)room;
  piece -= piece % frame;
  if (piece > 0) memcpy(target, source + t->heldInfo.offset + t->heldOffset, (size_t)piece);
  int64_t time = t->heldInfo.presentationTimeUs + (int64_t)(t->heldOffset / frame) * 1000000 / t->rate;
  t->heldOffset += piece;
  bool isOver = piece == 0 || t->heldOffset >= t->heldInfo.size;
  AMediaCodec_queueInputBuffer(t->encoder, (size_t)index, 0, (size_t)piece, (uint64_t)(time < 0 ? 0 : time),
                               isOver && isLast ? AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM : 0);
  if (isOver) {
    AMediaCodec_releaseOutputBuffer(t->decoder, (size_t)t->held, false);
    t->held = -1;
    t->decoded = isLast;
  }
  return true;
}

/// From the encoder to the file. Before the muxer has every track it only learns the encoder's format.
static bool store(Track *t, AMediaMuxer *muxer, bool started, int64_t wait, const char **error) {
  if (t->encoded || (t->output && !started)) return false;
  AMediaCodecBufferInfo info;
  ssize_t index = AMediaCodec_dequeueOutputBuffer(t->encoder, &info, wait);
  if (index == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED && !t->output) {
    t->output = AMediaCodec_getOutputFormat(t->encoder);
    return true;
  }
  if (index < 0) {
    if (isFailure(index)) *error = "The encoder stopped.";
    return false;
  }
  size_t capacity = 0;
  const uint8_t *data = AMediaCodec_getOutputBuffer(t->encoder, (size_t)index, &capacity);
  // The parameter sets are in the format already.
  if (info.size > 0 && !(info.flags & AMEDIACODEC_BUFFER_FLAG_CODEC_CONFIG)) {
    if (AMediaMuxer_writeSampleData(muxer, (size_t)t->muxed, data, &info) != AMEDIA_OK) *error = "The file couldn’t be written.";
    t->time = info.presentationTimeUs;
  }
  if (info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) t->encoded = true;
  AMediaCodec_releaseOutputBuffer(t->encoder, (size_t)index, false);
  return true;
}

/// Copies sound up to `until`.
static bool copy(Track *t, AMediaMuxer *muxer, bool started, int64_t until, const char **error) {
  if (t->encoded || !started || t->time > until) return false;
  ssize_t size = AMediaExtractor_readSampleData(t->extractor, t->sample, t->capacity);
  if (size < 0) {
    t->encoded = true;
    return true;
  }
  int64_t time = AMediaExtractor_getSampleTime(t->extractor);
  AMediaCodecBufferInfo info = {0, (int32_t)size, time < 0 ? 0 : time, AMEDIAEXTRACTOR_SAMPLE_FLAG_SYNC};
  if (AMediaMuxer_writeSampleData(muxer, (size_t)t->muxed, t->sample, &info) != AMEDIA_OK) *error = "The file couldn’t be written.";
  t->time = info.presentationTimeUs;
  AMediaExtractor_advance(t->extractor);
  return true;
}

static double now(void) {
  struct timespec time;
  clock_gettime(CLOCK_MONOTONIC, &time);
  return (double)time.tv_sec + (double)time.tv_nsec / 1e9;
}

const char *pam_convert(int input, int64_t size, int output, PAMSettings settings, PAMProgress progress, void *context) {
  Track video = {0}, audio = {0};
  AMediaMuxer *muxer = NULL;
  bool started = false;
  video.muxed = audio.muxed = -1;
  const char *error = settings.video ? prepare(&video, true, input, size, settings) : NULL;
  if (!error) error = prepare(&audio, false, input, size, settings);
  if (!error && !video.exists && !audio.exists) error = settings.video ? "This file has no video." : "This file has no sound.";
  int64_t duration = 0;
  if (!error) {
    Track *main = video.exists ? &video : &audio;
    size_t count = AMediaExtractor_getTrackCount(main->extractor);
    for (size_t i = 0; i < count; i++) {
      AMediaFormat *format = AMediaExtractor_getTrackFormat(main->extractor, i);
      int64_t length = 0;
      if (AMediaFormat_getInt64(format, AMEDIAFORMAT_KEY_DURATION, &length) && length > duration) duration = length;
      AMediaFormat_delete(format);
    }
    muxer = AMediaMuxer_new(output, AMEDIAMUXER_OUTPUT_FORMAT_MPEG_4);
    if (video.rotation) AMediaMuxer_setOrientationHint(muxer, video.rotation);
  }
  double reported = now(), moved = reported;
  bool hasVideo = video.exists, hasAudio = audio.exists;
  while (!error && ((hasVideo && !video.encoded) || (hasAudio && !audio.encoded))) {
    bool any = false;
    if (!started && (!hasVideo || video.output) && (!hasAudio || audio.output)) {
      if (hasVideo) video.muxed = AMediaMuxer_addTrack(muxer, video.output);
      if (hasAudio) audio.muxed = AMediaMuxer_addTrack(muxer, audio.output);
      if ((hasVideo && video.muxed < 0) || (hasAudio && audio.muxed < 0) || AMediaMuxer_start(muxer) != AMEDIA_OK) {
        error = "The file couldn’t be written.";
        break;
      }
      started = any = true;
    }
    if (hasVideo) {
      any |= feed(&video, &error);
      if (!error) any |= pass(&video, &error);
      if (!error) any |= store(&video, muxer, started, any ? 0 : 5000, &error);
    }
    if (hasAudio && !error) {
      if (audio.copies) {
        // Next to the pictures it goes with, so the file plays while it loads
        int64_t until = !hasVideo || video.encoded ? INT64_MAX : video.time + 500000;
        for (int i = 0; i < 32 && !error && copy(&audio, muxer, started, until, &error); i++) any = true;
      } else {
        any |= feed(&audio, &error);
        if (!error) any |= pass(&audio, &error);
        if (!error) any |= store(&audio, muxer, started, any ? 0 : 5000, &error);
      }
    }
    double time = now();
    if (any) moved = time;
    else if (time - moved > 20) error = "The conversion got stuck.";
    if (time - reported > 0.2) {
      reported = time;
      double done = duration > 0 ? (double)(hasVideo ? video.time : audio.time) / (double)duration : 0;
      if (!progress(context, done > 1 ? 1 : done)) error = "Stopped.";
    }
  }
  if (started && AMediaMuxer_stop(muxer) != AMEDIA_OK && !error) error = "The file couldn’t be written.";
  finish(&video);
  finish(&audio);
  if (muxer) AMediaMuxer_delete(muxer);
  return error;
}
#endif
