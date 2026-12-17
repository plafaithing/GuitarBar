#include "ocr_reader.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <winrt/base.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Globalization.h>
#include <winrt/Windows.Graphics.Imaging.h>
#include <winrt/Windows.Media.Ocr.h>
#include <winrt/Windows.Storage.Streams.h>

#include <algorithm>
#include <cmath>
#include <optional>
#include <thread>
#include <utility>
#include <vector>

namespace {

std::string WideToUtf8(const std::wstring& w) {
  if (w.empty()) return std::string();
  const int size = ::WideCharToMultiByte(CP_UTF8, 0, w.data(),
                                         static_cast<int>(w.size()), nullptr, 0,
                                         nullptr, nullptr);
  if (size <= 0) return std::string();
  std::string out(static_cast<size_t>(size), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()),
                        out.data(), size, nullptr, nullptr);
  return out;
}

// 选择识别语言：中文优先（曲谱标注混中文，如「调弦」「变调夹」），
// 英文兜底（音名/数字都认英文；英文组件在全部 Win10 上存在），最后
// 用系统用户语言配置的默认引擎。都不可用返回 null。
winrt::Windows::Media::Ocr::OcrEngine CreateEngine() {
  using winrt::Windows::Globalization::Language;
  using winrt::Windows::Media::Ocr::OcrEngine;
  try {
    for (const wchar_t* tag : {L"zh-Hans-CN", L"zh-Hans", L"en-US"}) {
      Language lang(tag);
      if (OcrEngine::IsLanguageSupported(lang)) {
        auto engine = OcrEngine::TryCreateFromLanguage(lang);
        if (engine) return engine;
      }
    }
  } catch (...) {
  }
  try {
    return OcrEngine::TryCreateFromUserProfileLanguages();
  } catch (...) {
    return nullptr;
  }
}

// 后台线程：PNG 字节 → 识别文字（逐行 \n 连接）。失败返回 nullopt。
// 调用前线程上没有初始化过 WinRT——init_apartment 每线程只生效一次。
std::optional<std::string> RecognizePng(const std::vector<uint8_t>& bytes) {
  try {
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    auto engine = CreateEngine();
    if (!engine) return std::nullopt;

    using winrt::Windows::Storage::Streams::DataWriter;
    using winrt::Windows::Storage::Streams::InMemoryRandomAccessStream;
    InMemoryRandomAccessStream stream;
    DataWriter writer(stream.GetOutputStreamAt(0));
    writer.WriteBytes(winrt::array_view<uint8_t const>(
        bytes.data(), bytes.data() + bytes.size()));
    writer.StoreAsync().get();
    writer.FlushAsync().get();
    stream.Seek(0);

    auto decoder =
        winrt::Windows::Graphics::Imaging::BitmapDecoder::CreateAsync(stream)
            .get();
    auto bitmap = decoder.GetSoftwareBitmapAsync().get();
    // 遵循系统 OCR 的图片尺寸上限（旧版 Win10 历史上限 2600，新版 10000；
    // 超限时 RecognizeAsync 直接抛异常、识别静默失败——2026-12-15 走查
    // #1）。宽或高超限时按比例缩到上限内再识别。
    const uint32_t max_dim =
        winrt::Windows::Media::Ocr::OcrEngine::MaxImageDimension();
    const uint32_t bw = bitmap.PixelWidth();
    const uint32_t bh = bitmap.PixelHeight();
    if (max_dim > 0 && (bw > max_dim || bh > max_dim)) {
      const double scale =
          static_cast<double>(max_dim) / static_cast<double>(std::max(bw, bh));
      winrt::Windows::Graphics::Imaging::BitmapTransform transform;
      transform.ScaledWidth(
          std::max<uint32_t>(1, static_cast<uint32_t>(bw * scale)));
      transform.ScaledHeight(
          std::max<uint32_t>(1, static_cast<uint32_t>(bh * scale)));
      transform.InterpolationMode(
          winrt::Windows::Graphics::Imaging::BitmapInterpolationMode::Fant);
      bitmap = decoder
                   .GetSoftwareBitmapAsync(
                       winrt::Windows::Graphics::Imaging::BitmapPixelFormat::
                           Bgra8,
                       winrt::Windows::Graphics::Imaging::BitmapAlphaMode::
                           Premultiplied,
                       transform,
                       winrt::Windows::Graphics::Imaging::ExifOrientationMode::
                           IgnoreExifOrientation,
                       winrt::Windows::Graphics::Imaging::ColorManagementMode::
                           DoNotColorManage)
                   .get();
    }
    auto result = engine.RecognizeAsync(bitmap).get();

    // 按版面坐标（先上后下、再左后右）重排行序：WinRT 的 Lines() 是
    // 识别原序，标题常夹在谱面数字中间，下游按行解析会错位
    // （2026-12-15「Ape in Snow」实测：「Freely ♩=75」被拆散且顺序乱）。
    // 高度相近（top 差 ≤6px）的两行视为同一排版行，按 left 排。
    std::vector<std::pair<winrt::Windows::Foundation::Rect, std::string>> rows;
    for (const auto& line : result.Lines()) {
      // OcrLine 本身没有坐标（BoundingRect 在 OcrWord 上）：取行首词。
      winrt::Windows::Foundation::Rect rect{};
      const auto words = line.Words();
      if (words.Size() > 0) {
        rect = words.GetAt(0).BoundingRect();
      }
      rows.emplace_back(rect, WideToUtf8(std::wstring(line.Text().c_str())));
    }
    std::stable_sort(rows.begin(), rows.end(), [](const auto& a, const auto& b) {
      if (std::abs(a.first.Y - b.first.Y) > 6.0f) {
        return a.first.Y < b.first.Y;
      }
      return a.first.X < b.first.X;
    });
    std::string out;
    for (const auto& row : rows) {
      out += row.second;
      out += '\n';
    }
    return out;
  } catch (...) {
    return std::nullopt;
  }
}

}  // namespace

OcrReader::OcrReader(HWND hwnd) : shared_(std::make_shared<Shared>()) {
  shared_->hwnd = hwnd;
}

OcrReader::~OcrReader() {
  // 先注销通道 handler（2026-12-15 走查 D1）：Flutter 契约里析构
  // MethodChannel 不会注销 handler，残留 handler 捕获的 this 会悬垂。
  if (channel_) channel_->SetMethodCallHandler(nullptr);
  // 摘掉窗口句柄：还在跑的后台线程完成时 PostMessage 会失败、结果丢弃；
  // 限时运行的识别（一次页面）随进程退出自然结束。
  std::lock_guard<std::mutex> lock(shared_->mutex);
  shared_->hwnd = nullptr;
  shared_->done.clear();
}

void OcrReader::Register(flutter::BinaryMessenger* messenger) {
  channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "guitarbar/ocr",
          &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "available") {
          // IsLanguageSupported 只做本地查询，平台线程直接答。
          result->Success(flutter::EncodableValue(CreateEngine() != nullptr));
          return;
        }
        if (call.method_name() == "recognize") {
          const auto* bytes =
              std::get_if<std::vector<uint8_t>>(call.arguments());
          if (bytes == nullptr) {
            result->Error("bad_args", "recognize expects PNG bytes");
            return;
          }
          StartRecognize(std::move(result), *bytes);
          return;
        }
        result->NotImplemented();
      });
}

void OcrReader::StartRecognize(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
    std::vector<uint8_t> bytes) {
  // 后台线程跑 WinRT 识别（.get() 会阻塞，不能占平台线程）；完成后入队
  // 并通知平台线程。捕获 shared 而不是 this：窗口先销毁也安全。
  // result 用 shared_ptr 中转：线程创建失败时还能回错误（走查 D3，
  // 线程构造可抛 system_error，异常穿出 handler 会 std::terminate）。
  auto shared = shared_;
  auto reply = std::make_shared<
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>>(
      std::move(result));
  try {
    std::thread([shared, reply, bytes = std::move(bytes)]() mutable {
      std::string text;
      std::string error;
      if (auto recognized = RecognizePng(bytes)) {
        text = std::move(*recognized);
      } else {
        error = "ocr_failed";
      }
      HWND hwnd = nullptr;
      {
        std::lock_guard<std::mutex> lock(shared->mutex);
        shared->done.push_back(
            Done{std::move(*reply), std::move(text), std::move(error)});
        hwnd = shared->hwnd;
      }
      if (hwnd != nullptr) {
        ::PostMessage(hwnd, kOcrDoneMessage, 0, 0);
      }
      // 句柄为空（窗口已销毁）：Done 随 shared 析构释放，结果丢弃。
    }).detach();
  } catch (...) {
    (*reply)->Error("ocr_failed", "cannot start OCR worker");
  }
}

void OcrReader::Drain() {
  std::deque<Done> batch;
  {
    std::lock_guard<std::mutex> lock(shared_->mutex);
    batch.swap(shared_->done);
  }
  for (auto& d : batch) {
    if (d.error.empty()) {
      d.result->Success(flutter::EncodableValue(d.text));
    } else {
      d.result->Error(d.error, "OCR failed");
    }
  }
}
