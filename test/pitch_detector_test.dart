import 'dart:math' as math;
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/pitch_detector.dart';

List<double> sine(double freq, int sampleRate, int n, {double amp = 0.8}) =>
    [for (var i = 0; i < n; i++) amp * math.sin(2 * math.pi * freq * i / sampleRate)];

void main() {
  const sr = 44100;
  test('检测低音 E2 ≈ 82.41 Hz', () {
    final f = detectPitch(sine(82.41, sr, 4096), sr);
    expect(f, isNotNull);
    expect(f!, closeTo(82.41, 0.5));
  });
  test('检测 E4 ≈ 329.63 Hz', () {
    final f = detectPitch(sine(329.63, sr, 4096), sr);
    expect(f!, closeTo(329.63, 1.0));
  });
  test('检测谐波丰富信号 A2 ≈ 110 Hz（基频+2f+3f+4f）', () {
    final sig = [
      for (var i = 0; i < 4096; i++)
        1.0 * math.sin(2 * math.pi * 110 * i / sr) +
            0.5 * math.sin(2 * math.pi * 220 * i / sr) +
            0.25 * math.sin(2 * math.pi * 330 * i / sr) +
            0.125 * math.sin(2 * math.pi * 440 * i / sr),
    ];
    expect(detectPitch(sig, sr)!, closeTo(110.0, 0.5));
  });
  test('检测低幅度信号（拨弦衰减尾段 amp 0.05）', () {
    expect(detectPitch(sine(110, sr, 4096, amp: 0.05), sr)!, closeTo(110.0, 0.5));
  });
  test('静音返回 null', () {
    expect(detectPitch(List.filled(4096, 0.0), sr), isNull);
  });

  // —— 带可信度、限定频率范围的接口（2026-12-11 调音器稳定性升级）——
  group('detectPitchDetailed', () {
    const sr48 = 48000;
    test('范围内正常检测，并给出可信度（PD-01 的补充）', () {
      for (final f in [82.41, 110.0, 196.0, 329.63, 1100.0]) {
        final e = detectPitchDetailed(sine(f, sr48, 4096), sr48)!;
        expect(e.freq, closeTo(f, f * 0.01), reason: '$f Hz');
        expect(e.confidence, greaterThan(0.85), reason: '$f Hz 的可信度');
      }
    });
    test('50Hz 工频被挡在范围外（PD-02）', () {
      // 下限 55Hz：50Hz 的周期（960 个样本）比搜索范围长，误差在范围
      // 上沿还在下降——不能把范围边缘当成 55Hz 返回。
      expect(detectPitchDetailed(sine(50, sr48, 4096), sr48, minFreq: 55), isNull);
    });
    test('2400Hz 高频杂散被挡在范围外（PD-03）', () {
      // 2400Hz 的两个周期正好是 1200Hz 的一个周期，会落进搜索范围。
      expect(detectPitchDetailed(sine(2400, sr48, 4096), sr48, maxFreq: 1200), isNull);
    });
    test('可信度区分：纯正弦高、白噪声检测不到（PD-04）', () {
      final clean = detectPitchDetailed(sine(110, sr48, 4096), sr48)!;
      expect(clean.confidence, greaterThan(0.85));
      final rnd = math.Random(7);
      final noise = [for (var i = 0; i < 4096; i++) (rnd.nextDouble() * 2 - 1) * 0.5];
      final n = detectPitchDetailed(noise, sr48);
      expect(n == null || n.confidence < 0.7, isTrue);
    });
    test('略高于上限的频率不算在范围内（44.1kHz 下的 1225Hz，上限 1200Hz）', () {
      expect(detectPitchDetailed(sine(1225, 44100, 4096), 44100, maxFreq: 1200), isNull);
      // 上限本身仍然可以检测。
      expect(detectPitchDetailed(sine(1190, 44100, 4096), 44100)!.freq,
          closeTo(1190, 12));
    });
    test('原 detectPitch：短缓冲区里周期接近可检测下限的音仍然正常返回', () {
      // 512 个样本时搜索范围的最后一个位置对应约 173Hz。周期正好落在
      // 那里的音，插值要读范围右边的一格——不能因此越界。
      final f = detectPitch(sine(173.6, 44100, 512), 44100);
      expect(f, closeTo(173.6, 2.0));
    });
  });
}
