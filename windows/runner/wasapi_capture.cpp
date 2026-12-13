#include "wasapi_capture.h"

#include <audioclient.h>
#include <mmreg.h>
#include <mmdeviceapi.h>

#include <cstdint>

#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "user32.lib")

std::wstring Utf8ToWide(const std::string& s) {
  if (s.empty()) return std::wstring();
  int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
  std::wstring w(n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), n);
  return w;
}

namespace {

// WAVE_FORMAT_EXTENSIBLE 的子格式 GUID（与系统头文件里
// KSDATAFORMAT_SUBTYPE_IEEE_FLOAT / _PCM 相同，手动定义避免引入 ks 头）。
constexpr GUID kSubFormatFloat = {
    0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
constexpr GUID kSubFormatPcm = {
    0x00000001, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};

template <typename T>
void SafeRelease(T** p) {
  if (*p) {
    (*p)->Release();
    *p = nullptr;
  }
}

}  // namespace

// 打开一次：prefer_raw 为真时请求原始信号模式。失败时返回 false 并在
// err 里写明原因；调用方需要换一种方式重试时，必须整个重新打开（初始化
// 失败的采集客户端不能重复使用）。
static bool OpenOnce(const wchar_t* device_id, bool prefer_raw,
                     WasapiDev* dev, std::string* err) {
  IMMDeviceEnumerator* enumerator = nullptr;
  IMMDevice* device = nullptr;
  IAudioClient2* client2 = nullptr;
  HRESULT hr =
      CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                       IID_PPV_ARGS(&enumerator));
  if (FAILED(hr)) {
    *err = "open_failed";
    return false;
  }
  // 设备 id 与录音插件的输入设备 id 同源（系统的设备终结点 id）；空串取
  // 系统默认采集设备（eConsole = 常规多媒体用途）。
  if (device_id == nullptr || *device_id == L'\0') {
    hr = enumerator->GetDefaultAudioEndpoint(eCapture, eConsole, &device);
  } else {
    hr = enumerator->GetDevice(device_id, &device);
  }
  SafeRelease(&enumerator);
  if (FAILED(hr)) {
    *err = "device_not_found";
    return false;
  }

  // 优先激活 IAudioClient2（SetClientProperties 需要）；老系统退回
  // IAudioClient（此时自然没有 RAW 模式）。
  const bool has_client2 = SUCCEEDED(device->Activate(__uuidof(IAudioClient2),
                                                      CLSCTX_ALL, nullptr,
                                                      (void**)&client2));
  IAudioClient* client = nullptr;
  if (has_client2) {
    client = client2;
  } else if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL,
                                     nullptr, (void**)&client))) {
    *err = "open_failed";
    SafeRelease(&device);
    return false;
  }
  SafeRelease(&device);

  // 共享模式取引擎混音格式（不做格式转换）。
  hr = client->GetMixFormat(&dev->mix);
  if (FAILED(hr) || dev->mix == nullptr) {
    *err = "format_unsupported";
    SafeRelease(&client);
    return false;
  }

  // 只接协议约定的两种样本格式：32 位浮点 / 16 位整数（交错多声道）。
  bool is_float = false;
  const WAVEFORMATEX* wf = dev->mix;
  if (wf->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) {
    is_float = true;
  } else if (wf->wFormatTag == WAVE_FORMAT_PCM) {
    is_float = false;
  } else if (wf->wFormatTag == WAVE_FORMAT_EXTENSIBLE) {
    const GUID& sub =
        reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(wf)->SubFormat;
    if (sub == kSubFormatFloat) {
      is_float = true;
    } else if (sub != kSubFormatPcm) {
      *err = "format_unsupported";
      WasapiClose(dev);
      SafeRelease(&client);
      return false;
    }
  } else {
    *err = "format_unsupported";
    WasapiClose(dev);
    SafeRelease(&client);
    return false;
  }
  if (!(is_float && wf->wBitsPerSample == 32) &&
      !(!is_float && wf->wBitsPerSample == 16)) {
    *err = "format_unsupported";
    WasapiClose(dev);
    SafeRelease(&client);
    return false;
  }

  // 请求原始信号模式：绕过系统语音降噪 / 音频增强 APO。设备或驱动不
  // 支持时（属性设置失败，或随后初始化失败），由 WasapiOpen 整个重新
  // 打开来退回普通共享流——这里不在同一个客户端上再初始化一次。
  bool raw = false;
  if (prefer_raw && has_client2) {
    AudioClientProperties props{};
    props.cbSize = sizeof(props);
    props.eCategory = AudioCategory_Other;
    props.Options = AUDCLNT_STREAMOPTIONS_RAW;
    raw = SUCCEEDED(client2->SetClientProperties(&props));
  }
  hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED,
                          AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 0, 0, dev->mix,
                          nullptr);
  if (FAILED(hr)) {
    *err = "init_failed";
    WasapiClose(dev);
    SafeRelease(&client);
    return false;
  }

  IAudioCaptureClient* capture = nullptr;
  if (FAILED(client->GetService(__uuidof(IAudioCaptureClient),
                                (void**)&capture)) ||
      capture == nullptr) {
    *err = "open_failed";
    WasapiClose(dev);
    SafeRelease(&client);
    return false;
  }
  dev->capture = capture;

  dev->event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  if (!dev->event || FAILED(client->SetEventHandle(dev->event)) ||
      FAILED(client->Start())) {
    *err = "start_failed";
    WasapiClose(dev);
    SafeRelease(&client);
    return false;
  }
  dev->started = true;
  dev->client = client;
  dev->raw = raw;
  dev->sample_rate = (int)wf->nSamplesPerSec;
  dev->channels = (int)wf->nChannels;
  dev->bits = (int)wf->wBitsPerSample;
  dev->is_float = is_float;
  return true;
}

bool WasapiOpen(const wchar_t* device_id, bool prefer_raw, WasapiDev* dev,
                std::string* err) {
  if (OpenOnce(device_id, prefer_raw, dev, err)) return true;
  const std::string first_error = *err;
  if (!prefer_raw || first_error == "device_not_found") return false;
  // 请求原始模式后没有打开成功（多数是设备或驱动不支持原始模式）：
  // 重新打开一遍，这次不请求原始模式，保证换一种方式还能用上麦克风。
  // 初始化失败的采集客户端不能重复使用，所以是整个重新打开，不是在
  // 原来的客户端上再初始化一次。
  return OpenOnce(device_id, false, dev, err);
}

bool WasapiWait(WasapiDev* dev, DWORD ms) {
  return dev->event != nullptr &&
         WaitForSingleObject(dev->event, ms) == WAIT_OBJECT_0;
}

int WasapiRead(WasapiDev* dev, std::vector<uint8_t>* dst) {
  int total_frames = 0;
  UINT32 packet = 0;
  while (SUCCEEDED(dev->capture->GetNextPacketSize(&packet)) && packet > 0) {
    BYTE* data = nullptr;
    UINT32 frames = 0;
    DWORD flags = 0;
    if (FAILED(dev->capture->GetBuffer(&data, &frames, &flags, nullptr,
                                       nullptr))) {
      break;
    }
    const size_t bytes = (size_t)frames * dev->mix->nBlockAlign;
    if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
      dst->insert(dst->end(), bytes, 0);  // 静音包内容未定义，按零填充
    } else {
      dst->insert(dst->end(), data, data + bytes);
    }
    dev->capture->ReleaseBuffer(frames);
    total_frames += (int)frames;
  }
  return total_frames;
}

void WasapiClose(WasapiDev* dev) {
  if (dev->capture) {
    dev->capture->Release();
    dev->capture = nullptr;
  }
  if (dev->client) {
    if (dev->started) dev->client->Stop();
    dev->client->Release();
    dev->client = nullptr;
  }
  if (dev->mix) {
    CoTaskMemFree(dev->mix);
    dev->mix = nullptr;
  }
  if (dev->event) {
    CloseHandle(dev->event);
    dev->event = nullptr;
  }
  dev->started = false;
}

WasapiCapture::~WasapiCapture() {
  Stop();
  if (stop_event_) CloseHandle(stop_event_);
}

void WasapiCapture::Start(
    std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink,
    const std::wstring& device_id, bool prefer_raw) {
  // Dart 端正常先取消再监听；重复监听时兜底停掉上一会话。
  Stop();
  if (!stop_event_) stop_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  sink_ = std::move(sink);
  device_id_ = device_id;
  prefer_raw_ = prefer_raw;
  {
    std::lock_guard<std::mutex> g(mutex_);
    events_.clear();
  }
  ResetEvent(stop_event_);
  running_ = true;
  thread_ = std::thread([this] { ThreadLoop(); });
}

void WasapiCapture::Push(CaptureEvent ev, HWND hwnd) {
  {
    std::lock_guard<std::mutex> g(mutex_);
    // 积压上限：诊断用途允许丢弃旧块，防止极端情况下内存无限增长。
    if (events_.size() >= 128) events_.pop_front();
    events_.push_back(std::move(ev));
  }
  if (hwnd) PostMessage(hwnd, kWasapiCaptureDataMessage, 0, 0);
}

void WasapiCapture::ThreadLoop() {
  // COM 生命周期归采集线程自管。
  const bool com_here = SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED));
  WasapiDev dev{};
  std::string err;
  if (!WasapiOpen(device_id_.c_str(), prefer_raw_, &dev, &err)) {
    CaptureEvent ev;
    ev.kind = CaptureEvent::Kind::kError;
    ev.code = err;
    ev.message = "无法打开采集设备";
    Push(std::move(ev), notify_window_);
  } else {
    // 首个事件：采集格式映射（采样率/声道数/样本格式/是否原始模式）。
    CaptureEvent fmt;
    fmt.kind = CaptureEvent::Kind::kFormat;
    fmt.value = flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("type"), flutter::EncodableValue("format")},
        {flutter::EncodableValue("sampleRate"),
         flutter::EncodableValue(dev.sample_rate)},
        {flutter::EncodableValue("channels"),
         flutter::EncodableValue(dev.channels)},
        {flutter::EncodableValue("format"),
         flutter::EncodableValue(dev.is_float ? "float32" : "int16")},
        {flutter::EncodableValue("raw"), flutter::EncodableValue(dev.raw)},
    });
    Push(std::move(fmt), notify_window_);

    const HWND hwnd = notify_window_;
    HANDLE handles[2] = {stop_event_, dev.event};
    while (running_.load()) {
      // 事件驱动：stop_event_ 触发立即退出；2 秒没有任何数据包视为采集
      // 假死，报错让 Dart 回退录音插件通道。
      const DWORD w = WaitForMultipleObjects(2, handles, FALSE, 2000);
      if (w == WAIT_OBJECT_0) break;  // stop_event_
      if (w != WAIT_OBJECT_0 + 1) {
        CaptureEvent ev;
        ev.kind = CaptureEvent::Kind::kError;
        ev.code = "timeout";
        ev.message = "采集线程 2 秒未收到数据";
        Push(std::move(ev), hwnd);
        break;
      }
      std::vector<uint8_t> chunk;
      const int frames = WasapiRead(&dev, &chunk);
      if (frames > 0) {
        CaptureEvent ev;
        ev.kind = CaptureEvent::Kind::kBytes;
        ev.bytes = std::move(chunk);
        Push(std::move(ev), hwnd);
      }
    }
    WasapiClose(&dev);
  }
  if (com_here) CoUninitialize();
}

void WasapiCapture::Stop() {
  if (thread_.joinable()) {
    running_ = false;
    SetEvent(stop_event_);
    thread_.join();  // 线程只等事件句柄，收到停止信号即刻退出
  }
  {
    std::lock_guard<std::mutex> g(mutex_);
    events_.clear();
  }
  sink_ = nullptr;  // 取消监听后 sink 不再可用
}

void WasapiCapture::Drain() {
  try {
    while (sink_) {
      CaptureEvent ev;
      {
        std::lock_guard<std::mutex> g(mutex_);
        if (events_.empty()) return;
        ev = std::move(events_.front());
        events_.pop_front();
      }
      switch (ev.kind) {
        case CaptureEvent::Kind::kFormat:
          sink_->Success(ev.value);
          break;
        case CaptureEvent::Kind::kBytes: {
          flutter::EncodableValue v(std::move(ev.bytes));
          sink_->Success(v);
          break;
        }
        case CaptureEvent::Kind::kError:
          sink_->Error(ev.code, ev.message);
          break;
      }
    }
  } catch (...) {
    // 发送失败（通道已拆等）不致命；MessageHandler 是 noexcept，不能抛出。
  }
}
