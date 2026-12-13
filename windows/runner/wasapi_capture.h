#ifndef RUNNER_WASAPI_CAPTURE_H_
#define RUNNER_WASAPI_CAPTURE_H_

#include <flutter/encodable_value.h>
#include <flutter/event_sink.h>

#include <atomic>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <windows.h>
#include <audioclient.h>
#include <mmdeviceapi.h>

// WASAPI 采集事件通道往界面窗口投递的自定义消息（采集线程 → 平台线程），
// 避开 EVENT 通道 sink 只能在平台线程使用的限制。
constexpr UINT kWasapiCaptureDataMessage = WM_APP + 0x51;

// UTF-8 → UTF-16 转换（设备 id 在 Dart 侧是 UTF-8 字符串）。
std::wstring Utf8ToWide(const std::string& s);

// 采集设备句柄：WasapiOpen 打开后填充，WasapiClose 释放全部资源。
struct WasapiDev {
  IAudioClient* client = nullptr;
  IAudioCaptureClient* capture = nullptr;
  WAVEFORMATEX* mix = nullptr;  // GetMixFormat 返回的引擎混音格式
  HANDLE event = nullptr;       // 每个数据周期触发一次的事件
  bool started = false;
  bool raw = false;             // 是否实际用上了原始信号模式
  int sample_rate = 0;
  int channels = 0;
  int bits = 0;                 // 32（浮点）或 16（整数）
  bool is_float = false;
};

// 纯 WASAPI 采集核心（不依赖 Flutter，供采集线程与独立验证程序共用）。
// 约定：一次 Open ↔ 一次 Close；Read/Wait 只在打开它的线程上调用。
//
// 打开流程：共享模式 + 引擎混音格式（不做格式转换——某些阵列在转换格式
// 下会挂起采集线程），优先通过 IAudioClient2::SetClientProperties 请求
// AudioCategory_Other + RAW 原始信号模式，绕过系统语音降噪/音频增强；
// 设备或驱动不支持 RAW（初始化失败）时自动退回普通共享流。
bool WasapiOpen(const wchar_t* device_id, bool prefer_raw, WasapiDev* dev,
                std::string* err);

// 等待下一批数据到来。返回 true 表示事件已触发（可 Read）；超时/失败返回
// false。ms 传 INFINITE 表示一直等。
bool WasapiWait(WasapiDev* dev, DWORD ms);

// 读取当前已到达的全部数据包（交错原始字节；静音包按标志零填充），追加到
// dst。返回本次读取的总帧数（0 = 无数据）。
int WasapiRead(WasapiDev* dev, std::vector<uint8_t>* dst);

void WasapiClose(WasapiDev* dev);

// 事件通道采集器：在独立采集线程上运行 WasapiOpen/Wait/Read，把
// 「格式映射 → 一批批交错字节 → 错误」按顺序排队，经窗口消息通知平台
// 线程由 Drain() 发给 Flutter（sink 只能在平台线程使用）。
class WasapiCapture {
 public:
  WasapiCapture() = default;
  ~WasapiCapture();

  WasapiCapture(const WasapiCapture&) = delete;
  WasapiCapture& operator=(const WasapiCapture&) = delete;

  // 平台线程调用：启动一次采集会话（重复调用会先停掉上一会话）。
  // sink 由本对象接管，Stop 后不再使用。
  void Start(std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink,
             const std::wstring& device_id, bool prefer_raw);

  // 平台线程调用：停流、结束线程、清空积压。可在任意状态调用；不等待
  // 界面，保证退出时不挂起（线程只等事件句柄，必然及时退出）。
  void Stop();

  // 平台线程调用（窗口消息 kWasapiCaptureDataMessage 触发）：把采集线程
  // 积压的事件发给 sink。
  void Drain();

  void SetNotifyWindow(HWND hwnd) { notify_window_ = hwnd; }

 private:
  void ThreadLoop();

  // 队列元素：格式映射 / 字节块 / 错误三选一。
  struct CaptureEvent {
    enum class Kind { kFormat, kBytes, kError } kind = Kind::kBytes;
    flutter::EncodableValue value;
    std::vector<uint8_t> bytes;
    std::string code;
    std::string message;
  };
  void Push(CaptureEvent ev, HWND hwnd);

  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink_;
  HWND notify_window_ = nullptr;

  std::thread thread_;
  std::atomic<bool> running_{false};
  HANDLE stop_event_ = nullptr;

  std::mutex mutex_;
  std::deque<CaptureEvent> events_;
  std::wstring device_id_;
  bool prefer_raw_ = true;
};

#endif  // RUNNER_WASAPI_CAPTURE_H_
