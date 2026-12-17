#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/standard_method_codec.h>

#include <memory>

#include "ocr_reader.h"
#include "wasapi_capture.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // 调音器的原生 WASAPI 采集通道（原始信号模式优先，绕过系统降噪）。
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>>
      capture_channel_;
  WasapiCapture wasapi_capture_;

  // 系统 OCR 通道（PDF / 图片曲谱的调弦、变调夹、速度自动识别）。
  std::unique_ptr<OcrReader> ocr_reader_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
