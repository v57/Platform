#ifdef _WIN32

#include "pm_mf.h"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <d3d11.h>
#include <d3d10.h>
#include <dxgi.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfmediaengine.h>
#include <propvarutil.h>

#include <atomic>
#include <mutex>
#include <thread>
#include <vector>

#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "oleaut32.lib")
#pragma comment(lib, "propsys.lib")

namespace {

template <typename T> void release(T *&pointer) {
  if (pointer) {
    pointer->Release();
    pointer = nullptr;
  }
}

/// Media Foundation's start, once per process (never shut down: the process ends with it).
bool startMediaFoundation(HRESULT *result) {
  static HRESULT started = [] {
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    (void)hr;  // S_FALSE or RPC_E_CHANGED_MODE: the thread already has an apartment, fine.
    return MFStartup(MF_VERSION, MFSTARTUP_FULL);
  }();
  *result = started;
  return SUCCEEDED(started);
}

/// Forwards the engine's events while the player lives; the engine may hold it a little longer.
class Notify final : public IMFMediaEngineNotify {
 public:
  Notify(pm_mf_event_callback callback, void *context) : callback(callback), context(context) {}

  /// No event is sent after this returns.
  void close() {
    std::lock_guard<std::mutex> guard(sending);
    open = false;
  }

  STDMETHODIMP QueryInterface(REFIID riid, void **object) override {
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFMediaEngineNotify)) {
      *object = static_cast<IMFMediaEngineNotify *>(this);
      AddRef();
      return S_OK;
    }
    *object = nullptr;
    return E_NOINTERFACE;
  }
  STDMETHODIMP_(ULONG) AddRef() override { return ++references; }
  STDMETHODIMP_(ULONG) Release() override {
    ULONG count = --references;
    if (count == 0) delete this;
    return count;
  }

  STDMETHODIMP EventNotify(DWORD event, DWORD_PTR param1, DWORD param2) override {
    switch (event) {
      case MF_MEDIA_ENGINE_EVENT_LOADEDMETADATA: send(PM_MF_EVENT_METADATA, 0); break;
      case MF_MEDIA_ENGINE_EVENT_LOADEDDATA: send(PM_MF_EVENT_LOADED, 0); break;
      case MF_MEDIA_ENGINE_EVENT_SEEKED: send(PM_MF_EVENT_SEEKED, 0); break;
      case MF_MEDIA_ENGINE_EVENT_ENDED: send(PM_MF_EVENT_ENDED, 0); break;
      case MF_MEDIA_ENGINE_EVENT_DURATIONCHANGE: send(PM_MF_EVENT_DURATION, 0); break;
      case MF_MEDIA_ENGINE_EVENT_FORMATCHANGE: send(PM_MF_EVENT_FORMAT, 0); break;
      case MF_MEDIA_ENGINE_EVENT_ERROR:
        // param1 is the MF_MEDIA_ENGINE_ERR code, param2 the HRESULT behind it.
        send(PM_MF_EVENT_ERROR, param2 != 0 ? static_cast<int32_t>(param2) : static_cast<int32_t>(param1));
        break;
      default: break;
    }
    return S_OK;
  }

 private:
  void send(int32_t event, int32_t code) {
    std::lock_guard<std::mutex> guard(sending);
    if (open) callback(context, event, code);
  }

  std::mutex sending;
  bool open = true;

  std::atomic<ULONG> references{1};
  pm_mf_event_callback callback;
  void *context;
};

void copyUTF8(const wchar_t *text, char *buffer, int32_t size) {
  if (!buffer || size <= 0) return;
  buffer[0] = 0;
  if (!text) return;
  int written = WideCharToMultiByte(CP_UTF8, 0, text, -1, buffer, size, nullptr, nullptr);
  if (written <= 0) buffer[0] = 0;
  buffer[size - 1] = 0;
}

/// A media subtype's name for the track list ("H.264", "AAC", …), from the GUIDs Media Foundation knows.
const wchar_t *codecName(const GUID &subtype) {
  if (subtype == MFVideoFormat_H264) return L"H.264";
  if (subtype == MFVideoFormat_HEVC) return L"HEVC";
  if (subtype == MFVideoFormat_VP90) return L"VP9";
  if (subtype == MFVideoFormat_AV1) return L"AV1";
  if (subtype == MFVideoFormat_MPEG2) return L"MPEG-2";
  if (subtype == MFVideoFormat_MP4V) return L"MPEG-4";
  if (subtype == MFVideoFormat_WVC1) return L"VC-1";
  if (subtype == MFVideoFormat_MJPG) return L"Motion JPEG";
  if (subtype == MFAudioFormat_AAC) return L"AAC";
  if (subtype == MFAudioFormat_MP3) return L"MP3";
  if (subtype == MFAudioFormat_Dolby_AC3) return L"AC-3";
  if (subtype == MFAudioFormat_Dolby_DDPlus) return L"E-AC-3";
  if (subtype == MFAudioFormat_FLAC) return L"FLAC";
  if (subtype == MFAudioFormat_ALAC) return L"ALAC";
  if (subtype == MFAudioFormat_Opus) return L"Opus";
  if (subtype == MFAudioFormat_PCM) return L"PCM";
  if (subtype == MFAudioFormat_Float) return L"PCM (float)";
  if (subtype == MFAudioFormat_WMAudioV9 || subtype == MFAudioFormat_WMAudioV8) return L"WMA";
  return nullptr;
}

}  // namespace

struct pm_mf {
  IMFMediaEngine *engine = nullptr;
  IMFMediaEngineEx *engineEx = nullptr;
  IMFDXGIDeviceManager *manager = nullptr;
  ID3D11Device *device = nullptr;
  ID3D11DeviceContext *deviceContext = nullptr;
  Notify *notify = nullptr;
  pm_mf_frame_callback frames = nullptr;
  void *context = nullptr;

  /// Every engine call, the frame thread's included.
  std::mutex lock;
  std::thread frameThread;
  std::atomic<bool> running{true};

  // The frame thread's surfaces, rebuilt when the picture's size changes.
  ID3D11Texture2D *target = nullptr;
  ID3D11Texture2D *staging = nullptr;
  UINT surfaceWidth = 0, surfaceHeight = 0;
  std::vector<uint8_t> pixels;

  void releaseSurfaces() {
    release(target);
    release(staging);
    surfaceWidth = surfaceHeight = 0;
  }

  bool makeSurfaces(UINT width, UINT height) {
    if (target && width == surfaceWidth && height == surfaceHeight) return true;
    releaseSurfaces();
    D3D11_TEXTURE2D_DESC description = {};
    description.Width = width;
    description.Height = height;
    description.MipLevels = 1;
    description.ArraySize = 1;
    description.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    description.SampleDesc.Count = 1;
    description.Usage = D3D11_USAGE_DEFAULT;
    description.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(device->CreateTexture2D(&description, nullptr, &target))) return false;
    description.Usage = D3D11_USAGE_STAGING;
    description.BindFlags = 0;
    description.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(device->CreateTexture2D(&description, nullptr, &staging))) {
      releaseSurfaces();
      return false;
    }
    surfaceWidth = width;
    surfaceHeight = height;
    return true;
  }

  /// Copies the engine's newest frame, when there's one, and hands it to the callback.
  void deliverFrame() {
    std::unique_lock<std::mutex> guard(lock);
    if (!engine || !engine->HasVideo()) return;
    LONGLONG presentationTime = 0;
    if (engine->OnVideoStreamTick(&presentationTime) != S_OK) return;
    DWORD width = 0, height = 0;
    if (FAILED(engine->GetNativeVideoSize(&width, &height)) || width == 0 || height == 0) return;
    if (!makeSurfaces(width, height)) return;
    RECT destination = {0, 0, static_cast<LONG>(width), static_cast<LONG>(height)};
    MFARGB black = {0, 0, 0, 255};
    if (FAILED(engine->TransferVideoFrame(target, nullptr, &destination, &black))) return;
    deviceContext->CopyResource(staging, target);
    D3D11_MAPPED_SUBRESOURCE mapped = {};
    if (FAILED(deviceContext->Map(staging, 0, D3D11_MAP_READ, 0, &mapped))) return;
    const size_t stride = static_cast<size_t>(width) * 4;
    pixels.resize(stride * height);
    for (UINT row = 0; row < height; ++row) {
      memcpy(pixels.data() + row * stride, static_cast<const uint8_t *>(mapped.pData) + row * mapped.RowPitch,
             stride);
    }
    deviceContext->Unmap(staging, 0);
    guard.unlock();
    // Outside the lock: the receiver copies the bytes, and an engine call on another thread needn't wait for it.
    frames(context, pixels.data(), static_cast<int32_t>(width), static_cast<int32_t>(height),
           static_cast<int32_t>(stride));
  }

  void runFrames() {
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    // A high-resolution timer: Sleep wakes up to 16 ms late, a frame's whole budget.
    HANDLE timer = CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    while (running.load()) {
      deliverFrame();
      if (timer) {
        LARGE_INTEGER due;
        due.QuadPart = -40000;  // 4 ms, in 100 ns units (relative).
        SetWaitableTimer(timer, &due, 0, nullptr, nullptr, FALSE);
        WaitForSingleObject(timer, 20);
      } else {
        Sleep(4);
      }
    }
    if (timer) CloseHandle(timer);
    CoUninitialize();
  }
};

extern "C" {

pm_mf *pm_mf_create(pm_mf_event_callback events, pm_mf_frame_callback frames, void *context, int32_t *hresult) {
  HRESULT hr = S_OK;
  auto fail = [&](pm_mf *player) -> pm_mf * {
    if (hresult) *hresult = static_cast<int32_t>(hr);
    pm_mf_destroy(player);
    return nullptr;
  };
  if (!startMediaFoundation(&hr)) return fail(nullptr);

  auto *player = new pm_mf();
  player->frames = frames;
  player->context = context;
  player->notify = new Notify(events, context);

  // Direct3D 11 for decoding and the frame copies: the GPU's driver, else WARP (a VM without a GPU).
  const UINT flags = D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT;
  const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1,
                                      D3D_FEATURE_LEVEL_10_0, D3D_FEATURE_LEVEL_9_3};
  hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags, levels, ARRAYSIZE(levels),
                         D3D11_SDK_VERSION, &player->device, nullptr, &player->deviceContext);
  if (FAILED(hr)) {
    hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr, flags, levels, ARRAYSIZE(levels),
                           D3D11_SDK_VERSION, &player->device, nullptr, &player->deviceContext);
  }
  if (FAILED(hr)) return fail(player);
  ID3D10Multithread *multithread = nullptr;
  if (SUCCEEDED(player->device->QueryInterface(__uuidof(ID3D10Multithread), reinterpret_cast<void **>(&multithread)))) {
    multithread->SetMultithreadProtected(TRUE);
    multithread->Release();
  }
  UINT resetToken = 0;
  if (FAILED(hr = MFCreateDXGIDeviceManager(&resetToken, &player->manager))) return fail(player);
  if (FAILED(hr = player->manager->ResetDevice(player->device, resetToken))) return fail(player);

  IMFMediaEngineClassFactory *factory = nullptr;
  hr = CoCreateInstance(CLSID_MFMediaEngineClassFactory, nullptr, CLSCTX_INPROC_SERVER,
                        __uuidof(IMFMediaEngineClassFactory), reinterpret_cast<void **>(&factory));
  if (FAILED(hr)) return fail(player);
  IMFAttributes *attributes = nullptr;
  hr = MFCreateAttributes(&attributes, 3);
  if (SUCCEEDED(hr)) hr = attributes->SetUnknown(MF_MEDIA_ENGINE_CALLBACK, player->notify);
  if (SUCCEEDED(hr)) hr = attributes->SetUnknown(MF_MEDIA_ENGINE_DXGI_MANAGER, player->manager);
  if (SUCCEEDED(hr)) hr = attributes->SetUINT32(MF_MEDIA_ENGINE_VIDEO_OUTPUT_FORMAT, DXGI_FORMAT_B8G8R8A8_UNORM);
  if (SUCCEEDED(hr)) hr = factory->CreateInstance(0, attributes, &player->engine);
  release(attributes);
  release(factory);
  if (FAILED(hr)) return fail(player);
  player->engine->QueryInterface(__uuidof(IMFMediaEngineEx), reinterpret_cast<void **>(&player->engineEx));
  player->engine->SetAutoPlay(FALSE);
  player->engine->SetPreload(MF_MEDIA_ENGINE_PRELOAD_AUTOMATIC);

  player->frameThread = std::thread([player] { player->runFrames(); });
  if (hresult) *hresult = S_OK;
  return player;
}

void pm_mf_destroy(pm_mf *player) {
  if (!player) return;
  if (player->notify) player->notify->close();
  player->running.store(false);
  if (player->frameThread.joinable()) player->frameThread.join();
  {
    std::lock_guard<std::mutex> guard(player->lock);
    if (player->engine) player->engine->Shutdown();
    release(player->engineEx);
    release(player->engine);
    player->releaseSurfaces();
  }
  release(player->manager);
  release(player->deviceContext);
  release(player->device);
  if (player->notify) player->notify->Release();
  delete player;
}

int32_t pm_mf_open(pm_mf *player, const wchar_t *url) {
  std::lock_guard<std::mutex> guard(player->lock);
  BSTR source = SysAllocString(url);
  if (!source) return static_cast<int32_t>(E_OUTOFMEMORY);
  HRESULT hr = player->engine->SetSource(source);
  SysFreeString(source);
  if (SUCCEEDED(hr)) hr = player->engine->Load();
  return static_cast<int32_t>(hr);
}

void pm_mf_play(pm_mf *player) {
  std::lock_guard<std::mutex> guard(player->lock);
  player->engine->Play();
}

void pm_mf_pause(pm_mf *player) {
  std::lock_guard<std::mutex> guard(player->lock);
  player->engine->Pause();
}

void pm_mf_seek(pm_mf *player, double seconds, int32_t exact) {
  std::lock_guard<std::mutex> guard(player->lock);
  if (player->engineEx) {
    player->engineEx->SetCurrentTimeEx(
        seconds, exact ? MF_MEDIA_ENGINE_SEEK_MODE_NORMAL : MF_MEDIA_ENGINE_SEEK_MODE_APPROXIMATE);
  } else {
    player->engine->SetCurrentTime(seconds);
  }
}

double pm_mf_position(pm_mf *player) {
  std::lock_guard<std::mutex> guard(player->lock);
  return player->engine->GetCurrentTime();
}

double pm_mf_duration(pm_mf *player) {
  std::lock_guard<std::mutex> guard(player->lock);
  double duration = player->engine->GetDuration();
  // NaN while unknown, infinity for a live stream.
  return duration == duration && duration < 1e12 && duration > 0 ? duration : 0;
}

void pm_mf_set_volume(pm_mf *player, double volume, int32_t muted) {
  std::lock_guard<std::mutex> guard(player->lock);
  player->engine->SetVolume(volume);
  player->engine->SetMuted(muted ? TRUE : FALSE);
}

void pm_mf_set_rate(pm_mf *player, double rate) {
  std::lock_guard<std::mutex> guard(player->lock);
  player->engine->SetDefaultPlaybackRate(rate);
  player->engine->SetPlaybackRate(rate);
}

int32_t pm_mf_video_size(pm_mf *player, int32_t *width, int32_t *height, int32_t *aspectX, int32_t *aspectY) {
  std::lock_guard<std::mutex> guard(player->lock);
  DWORD w = 0, h = 0, x = 0, y = 0;
  if (!player->engine->HasVideo() || FAILED(player->engine->GetNativeVideoSize(&w, &h)) || w == 0 || h == 0) return 0;
  if (FAILED(player->engine->GetVideoAspectRatio(&x, &y)) || x == 0 || y == 0) x = y = 1;
  *width = static_cast<int32_t>(w);
  *height = static_cast<int32_t>(h);
  *aspectX = static_cast<int32_t>(x);
  *aspectY = static_cast<int32_t>(y);
  return 1;
}

int32_t pm_mf_stream_count(pm_mf *player) {
  std::lock_guard<std::mutex> guard(player->lock);
  DWORD count = 0;
  if (!player->engineEx || FAILED(player->engineEx->GetNumberOfStreams(&count))) return 0;
  return static_cast<int32_t>(count);
}

int32_t pm_mf_stream_info(pm_mf *player, int32_t index, int32_t *kind, int32_t *selected, char *language,
                          int32_t languageSize, char *title, int32_t titleSize, char *codec, int32_t codecSize,
                          int32_t *channels, int32_t *sampleRate) {
  std::lock_guard<std::mutex> guard(player->lock);
  copyUTF8(nullptr, language, languageSize);
  copyUTF8(nullptr, title, titleSize);
  copyUTF8(nullptr, codec, codecSize);
  *kind = PM_MF_KIND_OTHER;
  *selected = 0;
  *channels = 0;
  *sampleRate = 0;
  IMFMediaEngineEx *engine = player->engineEx;
  if (!engine) return 0;
  DWORD stream = static_cast<DWORD>(index);
  PROPVARIANT value;
  PropVariantInit(&value);
  if (FAILED(engine->GetStreamAttribute(stream, MF_MT_MAJOR_TYPE, &value))) return 0;
  if (value.vt == VT_CLSID && value.puuid) {
    const GUID major = *value.puuid;
    if (major == MFMediaType_Video) *kind = PM_MF_KIND_VIDEO;
    else if (major == MFMediaType_Audio) *kind = PM_MF_KIND_AUDIO;
    else if (major == MFMediaType_Subtitle || major == MFMediaType_SAMI) *kind = PM_MF_KIND_SUBTITLE;
  }
  PropVariantClear(&value);
  BOOL isSelected = FALSE;
  if (SUCCEEDED(engine->GetStreamSelection(stream, &isSelected))) *selected = isSelected ? 1 : 0;
  if (SUCCEEDED(engine->GetStreamAttribute(stream, MF_SD_LANGUAGE, &value))) {
    if (value.vt == VT_LPWSTR) copyUTF8(value.pwszVal, language, languageSize);
    PropVariantClear(&value);
  }
  if (SUCCEEDED(engine->GetStreamAttribute(stream, MF_SD_STREAM_NAME, &value))) {
    if (value.vt == VT_LPWSTR) copyUTF8(value.pwszVal, title, titleSize);
    PropVariantClear(&value);
  }
  if (SUCCEEDED(engine->GetStreamAttribute(stream, MF_MT_SUBTYPE, &value))) {
    if (value.vt == VT_CLSID && value.puuid) copyUTF8(codecName(*value.puuid), codec, codecSize);
    PropVariantClear(&value);
  }
  if (SUCCEEDED(engine->GetStreamAttribute(stream, MF_MT_AUDIO_NUM_CHANNELS, &value))) {
    if (value.vt == VT_UI4) *channels = static_cast<int32_t>(value.ulVal);
    PropVariantClear(&value);
  }
  if (SUCCEEDED(engine->GetStreamAttribute(stream, MF_MT_AUDIO_SAMPLES_PER_SECOND, &value))) {
    if (value.vt == VT_UI4) *sampleRate = static_cast<int32_t>(value.ulVal);
    PropVariantClear(&value);
  }
  return 1;
}

void pm_mf_select_stream(pm_mf *player, int32_t index, int32_t selected) {
  std::lock_guard<std::mutex> guard(player->lock);
  if (player->engineEx) player->engineEx->SetStreamSelection(static_cast<DWORD>(index), selected ? TRUE : FALSE);
}

void pm_mf_apply_streams(pm_mf *player) {
  std::lock_guard<std::mutex> guard(player->lock);
  if (player->engineEx) player->engineEx->ApplyStreamSelections();
}

}  // extern "C"

#endif  // _WIN32
