import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:image/image.dart' as imgpkg;

/// 平台文字识别（OCR）后端：页面图片 → 文字。
///
/// **分平台实现、接口固定**（调用方只认这个抽象，换平台不动业务代码）：
/// - Windows：系统 OCR（Windows.Media.Ocr，通道 `guitarbar/ocr`，
///   原生在 windows/runner/ocr_reader.cpp；离线、免费、Win10+ 自带）；
/// - iPad / iPhone：Apple Vision（`VNRecognizeTextRequest`，iOS 14+ 支持
///   中文，系统内置零体积；原生在 ios/Runner/AppDelegate.swift，同名通道）；
/// - Android（未做，预留）：ML Kit 文字识别（离线）+ Tesseract 兜底。
///
/// 没有实现的平台返回"不可用"，上层静默跳过自动预填（手动参数卡兜底）。
abstract class OcrBackend {
  /// 本平台是否有可用的 OCR 能力（含语言组件）。失败返回 false。
  Future<bool> isAvailable();

  /// PNG 字节 → 识别出的文字（逐行以 \n 连接）。不可用或失败返回 null，
  /// 不抛错。
  Future<String?> recognizePng(Uint8List png);

  /// 带版面坐标的识别（每行的归一化位置，原点左上）。仅 iOS Vision 提供；
  /// 其他后端返回 null。图片导入用它挑曲名（页面上方最大字号一行）。
  Future<List<OcrLine>?> recognizeLayout(Uint8List png) async => null;
}

/// 一行识别结果：文字 + 归一化包围盒（0–1，原点左上，相对整张图）。
class OcrLine {
  const OcrLine(this.text, this.x, this.y, this.w, this.h);
  final String text;
  final double x;
  final double y;
  final double w;
  final double h;

  factory OcrLine.fromMap(Map<Object?, Object?> m) => OcrLine(
        (m['text'] ?? '').toString(),
        (m['x'] as num?)?.toDouble() ?? 0,
        (m['y'] as num?)?.toDouble() ?? 0,
        (m['w'] as num?)?.toDouble() ?? 0,
        (m['h'] as num?)?.toDouble() ?? 0,
      );
}

/// 按平台选后端（接口预留：新平台在这里挂实现）。
OcrBackend createOcrBackend() {
  if (Platform.isWindows) return WindowsOcrBackend();
  if (Platform.isIOS) return IosOcrBackend();
  return UnavailableOcrBackend();
}

/// 没有实现 OCR 的平台。
class UnavailableOcrBackend implements OcrBackend {
  const UnavailableOcrBackend();

  @override
  Future<bool> isAvailable() async => false;

  @override
  Future<String?> recognizePng(Uint8List png) async => null;

  @override
  Future<List<OcrLine>?> recognizeLayout(Uint8List png) async => null;
}

/// iPad / iPhone：Apple Vision（原生在 ios/Runner/AppDelegate.swift）。通道
/// 方法：`available → bool`；`recognize(字节) → String`；
/// `recognizeLayout(字节) → [{text,x,y,w,h}]`（归一化、原点左上）。
class IosOcrBackend implements OcrBackend {
  IosOcrBackend({this.channel = const MethodChannel('guitarbar/ocr')});

  final MethodChannel channel;

  @override
  Future<bool> isAvailable() async {
    try {
      return await channel.invokeMethod<bool>('available') ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> recognizePng(Uint8List png) async {
    try {
      final text = await channel
          .invokeMethod<String>('recognize', png)
          .timeout(const Duration(seconds: 20));
      return (text == null || text.trim().isEmpty) ? null : text;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<List<OcrLine>?> recognizeLayout(Uint8List png) async {
    try {
      final raw = await channel
          .invokeMethod<List<Object?>>('recognizeLayout', png)
          .timeout(const Duration(seconds: 20));
      if (raw == null || raw.isEmpty) return null;
      return [
        for (final e in raw)
          if (e is Map) OcrLine.fromMap(e)
      ];
    } catch (_) {
      return null;
    }
  }
}

/// Windows：系统 OCR（WinRT）。通道方法：
/// `available → bool`；`recognize(Uint8List png) → String?`。
class WindowsOcrBackend implements OcrBackend {
  WindowsOcrBackend({this.channel = const MethodChannel('guitarbar/ocr')});

  final MethodChannel channel;

  @override
  Future<bool> isAvailable() async {
    try {
      return await channel.invokeMethod<bool>('available') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      // 无 Flutter 绑定（纯 Dart 测试）等环境异常：一律当不可用。
      return false;
    }
  }

  @override
  Future<String?> recognizePng(Uint8List png) async {
    try {
      // 超时兜底（2026-12-15 走查 D2）：原生侧任一环丢失回复都不能让
      // 导入流程永久挂起——超时当识别失败，走"不填 + 提示补充"。
      final text = await channel
          .invokeMethod<String>('recognize', png)
          .timeout(const Duration(seconds: 20));
      return (text == null || text.trim().isEmpty) ? null : text;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on TimeoutException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Windows 后端不提供版面坐标（曲名 OCR 仅 iOS 启用）。
  @override
  Future<List<OcrLine>?> recognizeLayout(Uint8List png) async => null;
}

/// 最近一次页面识别的原始文字（诊断用：个人中心「OCR 诊断」里看）。
/// iPad 上识别不出调弦时，靠它看到识别引擎实际吐出的文字。
String? lastOcrText;

/// 页面图 → 文字。识别前把图放宽到约 [targetWidth]：
/// 200 DPI 的谱面里 ♩=76 这类小标注直接识别不出来，放大 1.5 倍后稳定
/// 识别（2026-12-15 用转曲 PDF 实测；「= 76」这行在原尺寸下整行丢失）。
/// 放大走后台 isolate（package:image 纯 Dart，不冻界面）。
Future<String?> recognizePageText(
  OcrBackend backend,
  Uint8List pagePng, {
  int targetWidth = 3700,
}) async {
  try {
    if (!await backend.isAvailable()) {
      lastOcrText = '（本机 OCR 不可用）';
      return null;
    }
    final png = await Isolate.run(() => _prepared(pagePng, targetWidth));
    final text = await backend.recognizePng(png);
    lastOcrText = text ?? '（识别结果为空）';
    return text;
  } catch (_) {
    lastOcrText = '（识别过程出错）';
    return null;
  }
}

/// 解码 → 裁顶部页眉区 → 放大到目标宽 → 重新编码 PNG。
///
/// 调弦 / Capo / 速度都印在页首标题区，解析层也只读前 800 字符，所以只
/// 送顶部 40% 去识别（2026-12-15 走查 #1）：像素量降一半以上，旧系统
/// OCR 尺寸上限（Historically 2600）的机器更不容易越界；原生侧另有
/// MaxImageDimension 钳制兜底。解码失败原样返回。
Uint8List _prepared(Uint8List png, int targetWidth) {
  final img = imgpkg.decodePng(png);
  if (img == null) return png;
  final header = (img.height * 0.4).round();
  var out = header > 0 && header < img.height
      ? imgpkg.copyCrop(img, x: 0, y: 0, width: img.width, height: header)
      : img;
  if (out.width < targetWidth) {
    out = imgpkg.copyResize(out,
        width: targetWidth, interpolation: imgpkg.Interpolation.cubic);
  }
  return imgpkg.encodePng(out);
}
