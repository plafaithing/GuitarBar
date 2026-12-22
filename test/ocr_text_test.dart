import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/ocr_text.dart';
import 'package:image/image.dart' as imgpkg;

/// 可编程的 OCR 后端替身：记录调用、可注入文本 / 异常。
class FakeBackend implements OcrBackend {
  FakeBackend({this.available = true, this.text, this.throwOnRecognize = false});

  final bool available;
  final String? text;
  final bool throwOnRecognize;

  int recognizeCalls = 0;
  Uint8List? lastPng;

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<List<OcrLine>?> recognizeLayout(Uint8List png) async => null;

  @override
  Future<String?> recognizePng(Uint8List png) async {
    recognizeCalls++;
    lastPng = png;
    if (throwOnRecognize) throw StateError('boom');
    return text;
  }
}

Uint8List pngOf(int width, int height) {
  final img = imgpkg.Image(width: width, height: height);
  return Uint8List.fromList(imgpkg.encodePng(img));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('recognizePageText', () {
    test('后端不可用：不调用识别、返回 null', () async {
      final b = FakeBackend(available: false, text: 'Tuning: Standard');
      expect(await recognizePageText(b, pngOf(10, 14)), isNull);
      expect(b.recognizeCalls, 0);
    });

    test('小图先放大到目标宽再识别', () async {
      final b = FakeBackend(text: 'Tuning: Standard');
      final text = await recognizePageText(b, pngOf(100, 140));
      expect(text, 'Tuning: Standard');
      expect(b.recognizeCalls, 1);
      final decoded = imgpkg.decodePng(b.lastPng!)!;
      expect(decoded.width, 3700);
    });

    test('只送顶部 40% 去识别（2026-12-15 走查 #1）', () async {
      final b = FakeBackend(text: 'ok');
      final src = pngOf(1000, 2000);
      expect(await recognizePageText(b, src), 'ok');
      final decoded = imgpkg.decodePng(b.lastPng!)!;
      expect(decoded.width, 3700);
      // 原图 2000 高裁到顶部 40%（800px），再按宽放大 3.7 倍：
      // 800 * 3.7 = 2960。
      expect(decoded.height, closeTo(2960, 2));
    });

    test('已经够宽（≥ 目标宽）的图不放大，但仍裁顶部', () async {
      final b = FakeBackend(text: 'ok');
      final src = pngOf(4000, 1000);
      expect(await recognizePageText(b, src), 'ok');
      final decoded = imgpkg.decodePng(b.lastPng!)!;
      expect(decoded.width, 4000);
      expect(decoded.height, 400, reason: '顶部 40%');
    });

    test('后端抛错：返回 null 不向外抛', () async {
      final b = FakeBackend(throwOnRecognize: true);
      expect(await recognizePageText(b, pngOf(10, 10)), isNull);
    });

    test('后端返回 null（识别失败）：原样返回 null', () async {
      final b = FakeBackend(text: null);
      expect(await recognizePageText(b, pngOf(10, 10)), isNull);
    });
  });

  group('WindowsOcrBackend（方法通道）', () {
    const channel = MethodChannel('guitarbar/ocr');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('available → true / recognize → 文本', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'available') return true;
        if (call.method == 'recognize') return 'Tuning （ 6 一 1 ） D A D F# B D';
        return null;
      });
      final b = WindowsOcrBackend(channel: channel);
      expect(await b.isAvailable(), isTrue);
      expect(await b.recognizePng(pngOf(10, 10)), 'Tuning （ 6 一 1 ） D A D F# B D');
    });

    test('平台异常 / 无实现：available false、recognize null', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'ocr_failed');
      });
      final b = WindowsOcrBackend(channel: channel);
      expect(await b.isAvailable(), isFalse);
      expect(await b.recognizePng(pngOf(10, 10)), isNull);

      // 没有平台端（返回 null → MissingPluginException）。
      messenger.setMockMethodCallHandler(channel, null);
      final missing = WindowsOcrBackend(channel: const MethodChannel('guitarbar/ocr_missing'));
      expect(await missing.isAvailable(), isFalse);
      expect(await missing.recognizePng(pngOf(10, 10)), isNull);
    });

    test('识别结果为空串 / 全空白：归一为 null', () async {
      messenger.setMockMethodCallHandler(channel, (call) async => '  \n ');
      final b = WindowsOcrBackend(channel: channel);
      expect(await b.recognizePng(pngOf(10, 10)), isNull);
    });
  });

  test('不可用平台后端', () async {
    const b = UnavailableOcrBackend();
    expect(await b.isAvailable(), isFalse);
    expect(await b.recognizePng(pngOf(10, 10)), isNull);
  });
}
