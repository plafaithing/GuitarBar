#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // 注册调音器的 WASAPI 采集事件通道。约定（见 wasapi_capture.h）：
  // 监听参数为 {deviceId: 设备终结点 id（空串=默认设备）, preferRaw: bool}；
  // 首个事件是采集格式映射，之后每个事件是一块交错样本字节，打开失败发
  // 错误映射，Dart 据此回退到录音插件通道。
  wasapi_capture_.SetNotifyWindow(GetHandle());
  capture_channel_ =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "guitarbar/wasapi_capture",
          &flutter::StandardMethodCodec::GetInstance());
  capture_channel_->SetStreamHandler(
      std::make_unique<flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
          [this](const flutter::EncodableValue* arguments,
                 std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&&
                     events)
              -> std::unique_ptr<
                  flutter::StreamHandlerError<flutter::EncodableValue>> {
            std::wstring device_id;
            bool prefer_raw = true;
            if (arguments &&
                std::holds_alternative<flutter::EncodableMap>(*arguments)) {
              const auto& map = std::get<flutter::EncodableMap>(*arguments);
              auto id = map.find(flutter::EncodableValue("deviceId"));
              if (id != map.end() &&
                  std::holds_alternative<std::string>(id->second)) {
                device_id = Utf8ToWide(std::get<std::string>(id->second));
              }
              auto pr = map.find(flutter::EncodableValue("preferRaw"));
              if (pr != map.end() &&
                  std::holds_alternative<bool>(pr->second)) {
                prefer_raw = std::get<bool>(pr->second);
              }
            }
            wasapi_capture_.Start(std::move(events), device_id, prefer_raw);
            return nullptr;
          },
          [this](const flutter::EncodableValue* arguments)
              -> std::unique_ptr<
                  flutter::StreamHandlerError<flutter::EncodableValue>> {
            wasapi_capture_.Stop();
            return nullptr;
          }));

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // 注册系统 OCR 通道（PDF / 图片曲谱的参数自动识别）。
  ocr_reader_ = std::make_unique<OcrReader>(GetHandle());
  ocr_reader_->Register(flutter_controller_->engine()->messenger());

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // 先停采集线程再拆 Flutter 引擎，保证退出时不挂起。
  wasapi_capture_.Stop();
  // OCR 后台线程在窗口销毁后完成时会自行丢结果（见 ocr_reader.h）。
  ocr_reader_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case kWasapiCaptureDataMessage:
      // 采集线程通知：在平台线程上把积压的样本块发给 Dart。
      wasapi_capture_.Drain();
      break;
    case kOcrDoneMessage:
      // OCR 后台线程完成：在平台线程上把结果交回 Dart。
      if (ocr_reader_) ocr_reader_->Drain();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
