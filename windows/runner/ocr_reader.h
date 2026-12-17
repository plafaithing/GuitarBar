#ifndef RUNNER_OCR_READER_H_
#define RUNNER_OCR_READER_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result.h>

#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include <windows.h>

// OCR 结果投递到界面窗口的自定义消息：识别在后台线程跑（WinRT 异步
// 只在该线程上 .get()），MethodResult 只能在平台线程调用，所以结果先
// 入队、PostMessage 通知平台线程 Drain。
constexpr UINT kOcrDoneMessage = WM_APP + 0x52;

// Windows 系统 OCR 通道（通道名 guitarbar/ocr，Dart 侧见
// lib/core/score/ocr_text.dart）。分平台 OCR 实现的 Windows 这一份：
//   available → bool              有可用的 OCR 语言组件（中文优先、英文兜底）
//   recognize(Uint8List png) → String 识别结果（逐行 \n 连接）；失败为错误码
// 语言组件缺失（设置里没装）时 available=false，上层回退手动参数卡。
class OcrReader {
 public:
  explicit OcrReader(HWND hwnd);
  ~OcrReader();

  OcrReader(const OcrReader&) = delete;
  OcrReader& operator=(const OcrReader&) = delete;

  // 平台线程调用（引擎创建后注册通道）。重复调用先卸旧通道。
  void Register(flutter::BinaryMessenger* messenger);

  // 平台线程调用（kOcrDoneMessage 触发）：把已完成的识别结果交回 Dart。
  void Drain();

 private:
  struct Done {
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
    std::string text;   // 成功：UTF-8（空 = 失败见 error）
    std::string error;  // 失败：错误码（空 = 成功）
  };

  void StartRecognize(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
      std::vector<uint8_t> bytes);

  // 后台线程与平台线程共享的完成队列。用 shared_ptr 而不是裸 this：
  // 后台线程可能在窗口销毁后才结束，PostMessage 的窗口句柄此时已置空。
  struct Shared {
    std::mutex mutex;
    std::deque<Done> done;
    HWND hwnd = nullptr;
  };
  std::shared_ptr<Shared> shared_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_OCR_READER_H_
