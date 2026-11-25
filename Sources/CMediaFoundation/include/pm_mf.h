#ifndef PM_MF_H
#define PM_MF_H

// Media Foundation's Media Engine (IMFMediaEngine) behind a C interface for PlatformMedia on Windows: the engine
// runs in frame-server mode on a Direct3D 11 device (hardware, else WARP), and a thread of its own copies each new
// frame into BGRA bytes for the frame callback. Engine events arrive on Media Foundation's threads.

#include <stdint.h>
#include <wchar.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct pm_mf pm_mf;

enum {
  /// The length, streams and picture size are known.
  PM_MF_EVENT_METADATA = 1,
  /// The first frame can be shown: opened, paused on it.
  PM_MF_EVENT_LOADED = 2,
  PM_MF_EVENT_SEEKED = 3,
  PM_MF_EVENT_ENDED = 4,
  /// Opening or playback failed; `code` is the HRESULT (or the MF_MEDIA_ENGINE_ERR code when there's none).
  PM_MF_EVENT_ERROR = 5,
  PM_MF_EVENT_DURATION = 6,
  /// The picture's size or format changed.
  PM_MF_EVENT_FORMAT = 7,
};

enum { PM_MF_KIND_OTHER = 0, PM_MF_KIND_VIDEO = 1, PM_MF_KIND_AUDIO = 2, PM_MF_KIND_SUBTITLE = 3 };

typedef void (*pm_mf_event_callback)(void *context, int32_t event, int32_t code);
/// A frame as BGRA bytes (the alpha byte unused), valid only during the call.
typedef void (*pm_mf_frame_callback)(void *context, const uint8_t *data, int32_t width, int32_t height,
                                     int32_t stride);

/// A new engine, or NULL with the failing HRESULT in `*hresult`.
pm_mf *pm_mf_create(pm_mf_event_callback events, pm_mf_frame_callback frames, void *context, int32_t *hresult);
/// Shuts the engine down: no callback runs after it returns.
void pm_mf_destroy(pm_mf *player);

/// Starts opening `url` (a file:// or http(s) URL), paused; PM_MF_EVENT_LOADED or _ERROR follows.
int32_t pm_mf_open(pm_mf *player, const wchar_t *url);
void pm_mf_play(pm_mf *player);
void pm_mf_pause(pm_mf *player);
void pm_mf_seek(pm_mf *player, double seconds, int32_t exact);
double pm_mf_position(pm_mf *player);
/// Seconds, 0 while unknown or endless.
double pm_mf_duration(pm_mf *player);
void pm_mf_set_volume(pm_mf *player, double volume, int32_t muted);
void pm_mf_set_rate(pm_mf *player, double rate);
/// The picture's size in pixels and its pixel aspect ratio; 0 without video.
int32_t pm_mf_video_size(pm_mf *player, int32_t *width, int32_t *height, int32_t *aspectX, int32_t *aspectY);

int32_t pm_mf_stream_count(pm_mf *player);
/// A stream's kind, whether it's selected, and what's known of it (UTF-8, empty when unknown). 0 when the index is
/// out of range.
int32_t pm_mf_stream_info(pm_mf *player, int32_t index, int32_t *kind, int32_t *selected, char *language,
                          int32_t languageSize, char *title, int32_t titleSize, char *codec, int32_t codecSize,
                          int32_t *channels, int32_t *sampleRate);
/// Selects or deselects a stream; pm_mf_apply_streams makes the changes take effect.
void pm_mf_select_stream(pm_mf *player, int32_t index, int32_t selected);
void pm_mf_apply_streams(pm_mf *player);

#ifdef __cplusplus
}
#endif

#endif
