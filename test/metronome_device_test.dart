// 真引擎回归（heavy：需要本机有可用的音频输出设备，全程音量 0）。
//
// 节拍器已改为 scheduleAt 前瞻逐拍调度：验证真引擎上起播拉起设备、
// 引擎时钟推进、拍点按 BPM 间隔触发；运行中改 BPM 间隔立即减半；
// 停止后设备恢复空闲自停、时钟冻结。假引擎时钟恒走，测不出设备冻结
// 一类问题，所以这条用例必须跑真引擎（先例见 sample_player_device_test）。
@Tags(['heavy'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/metronome_engine.dart';
import 'package:guitarbar/audio/sound_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_soloud 初始化时要临时目录（path_provider）：测试环境没有
  // 插件，改给系统临时目录。
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => Directory.systemTemp.path);

  /// 最多等 [limit]，直到 [ready] 成立。
  Future<bool> until(bool Function() ready,
      {Duration limit = const Duration(seconds: 6)}) async {
    final end = DateTime.now().add(limit);
    while (DateTime.now().isBefore(end)) {
      if (ready()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return ready();
  }

  /// 记录 currentTick 跳变的墙钟时刻（秒）。UI 由 30ms 定时器轮询边界
  /// 游标发布，跳变时刻与 scheduleAt 钉的时刻同源（同一引擎时钟），
  /// 误差容忍 0.15s。
  Future<List<double>> collectTickTimes(
      MetronomeEngine met, int count, Stopwatch sw) async {
    final times = <double>[];
    var last = met.currentTick.value;
    while (times.length < count) {
      if (sw.elapsed > const Duration(seconds: 12)) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (met.currentTick.value != last) {
        times.add(sw.elapsedMicroseconds / 1e6);
        last = met.currentTick.value;
      }
    }
    return times;
  }

  test('真引擎：拍点按 BPM 间隔触发，运行中改 BPM 立即生效', () async {
    final engine = SoundEngine.I;
    final met = MetronomeEngine(engine)..volume = 0; // 静音跑
    met.cfg =
        const MetronomeConfig(bpm: 60, beatsPerBar: 4, subdivision: 1);

    // 等设备空闲自停（引擎时钟冻结）——用户按播放时的常态。
    await engine.init();
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final frozen = engine.engineNow();

    await met.start();
    expect(await until(() => engine.engineNow() != frozen), isTrue,
        reason: '起播后引擎时钟必须推进（设备被拉起）');

    // 60 BPM：相邻拍跳变间隔 ≈ 1s。
    final sw = Stopwatch()..start();
    final times = await collectTickTimes(met, 5, sw);
    expect(times.length, 5, reason: '5s 内应走满 5 拍');
    for (var i = 1; i < times.length; i++) {
      expect(times[i] - times[i - 1], closeTo(1.0, 0.15),
          reason: '拍点间隔应与 60 BPM 一致');
    }

    // 运行中改 BPM → 间隔减半（改完至少再走 3 拍）。
    met.cfg =
        const MetronomeConfig(bpm: 120, beatsPerBar: 4, subdivision: 1);
    final fast = await collectTickTimes(met, 4, sw);
    expect(fast.length, 4);
    for (var i = 1; i < fast.length; i++) {
      expect(fast[i] - fast[i - 1], closeTo(0.5, 0.15),
          reason: '改 BPM 后拍点间隔应立即减半');
    }

    await met.stop();
    // 停止后设备恢复默认：空闲自停，时钟再次冻结。
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final resting = engine.engineNow();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(engine.engineNow(), resting, reason: '停止后设备不应一直运行');
    await engine.shutdown();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
