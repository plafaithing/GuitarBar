import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_soloud/flutter_soloud.dart'
    show AudioSource, SoundHandle, SoundHash;
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/metronome_engine.dart';
import 'package:guitarbar/audio/sound_engine.dart';

/// SoundEngine 假实现（结构参考 sample_player_test 的 FakeEngine）：
/// 时钟手拨 + scheduleAt 全量记录。loadPcm 依次装载 click 三种音源
///（下标 = kind：0 重音 / 1 强拍 / 2 弱拍），据此断言各拍用的音型。
class _FakeSoundEngine implements SoundEngine {
  Duration engineTimeValue = Duration.zero;
  bool keepAlive = false;
  int startDeviceCalls = 0;
  int stopCount = 0;
  int disposeCount = 0;

  /// 不为空时，每次装载音源都先等它完成（模拟装载需要时间）。
  Completer<void>? loadGate;

  /// 装载到第几个音源时失败（从 0 数）；null = 都成功。
  int? failLoadAt;

  /// 依次装载的音源（下标即 click kind）。
  final List<AudioSource> loaded = [];

  /// scheduleAt 全量记录（音源下标, 引擎时刻）。
  final List<(int, Duration)> scheduled = [];

  @override
  Duration engineNow() => engineTimeValue;

  @override
  bool get deviceRunning => true;

  @override
  Future<AudioSource> loadPcm(Int16List samples) async {
    if (loadGate != null) await loadGate!.future;
    if (loaded.length == failLoadAt) throw StateError('装载失败');
    // AudioSource/SoundHash 构造为 @internal：测试替身必须构造，
    // 局部 ignore（仅本文件）。
    // ignore: invalid_use_of_internal_member
    final src = AudioSource(SoundHash(loaded.length + 1));
    loaded.add(src);
    return src;
  }

  @override
  SoundHandle scheduleAt(AudioSource src,
      {required Duration atTime,
      double scale = 1,
      Duration? duration,
      double volume = 1}) {
    scheduled.add((loaded.indexOf(src), atTime));
    return const SoundHandle(1);
  }

  @override
  Future<void> startDevice() async => startDeviceCalls++;

  @override
  void setDeviceKeepAlive(bool on) => keepAlive = on;

  @override
  Future<void> stop(SoundHandle h) async => stopCount++;

  @override
  Future<void> disposeSource(AudioSource src) async => disposeCount++;

  // —— 节拍器用不到的成员，置空 ——
  @override
  Future<void> init() async {}
  @override
  SoundHandle play(AudioSource src, {bool loop = false}) =>
      const SoundHandle(0);
  @override
  SoundHandle playScaled(AudioSource src,
          {double scale = 1, double volume = 1}) =>
      const SoundHandle(0);
  @override
  Duration position(SoundHandle h) => Duration.zero;
  @override
  Future<void> shutdown() async {}
  @override
  bool getIsValidVoiceHandle(SoundHandle h) => false;
  @override
  void setPause(SoundHandle h, bool paused) {}
  @override
  Future<AudioSource> loadOgg(String key, Uint8List bytes) async {
    // ignore: invalid_use_of_internal_member
    return AudioSource(const SoundHash(99));
  }

  @override
  void setVoiceSpeed(SoundHandle h, double speed) {}
  @override
  void setMaxActiveVoiceCount(int count) {}
  @override
  void seek(SoundHandle h, Duration time) {}
  @override
  void activatePitchShift(AudioSource src) {}
  @override
  void setPitchShift(AudioSource src, SoundHandle h, double v) {}
  @override
  void setVoiceVolume(SoundHandle h, double v) {}
}

(MetronomeEngine, _FakeSoundEngine) make(
    {double bpm = 60, int beats = 4, int sub = 1}) {
  final sound = _FakeSoundEngine();
  final engine = MetronomeEngine(sound)
    ..cfg = MetronomeConfig(bpm: bpm, beatsPerBar: beats, subdivision: sub);
  return (engine, sound);
}

void main() {
  test('tickKind：小节头重音 / 其余正拍强拍 / 细分弱拍', () {
    const cfg = MetronomeConfig(bpm: 120, beatsPerBar: 4, subdivision: 2);
    expect(tickKind(0, cfg), 0); // 小节头
    expect(tickKind(1, cfg), 2); // 细分
    expect(tickKind(2, cfg), 1); // 正拍非小节头
    expect(tickKind(8, cfg), 0); // 下一小节头
    const sig68 = MetronomeConfig(bpm: 120, beatsPerBar: 6, subdivision: 1);
    expect(tickKind(6, sig68), 0);
  });

  test('start：起设备 + 保活 + 首窗按拍距铺点', () async {
    final (engine, sound) = make(); // 60bpm 单细分：拍距 1s
    await engine.start();
    expect(sound.startDeviceCalls, 1);
    expect(sound.keepAlive, isTrue);
    expect(sound.loaded.length, 3); // 重音/强拍/弱拍三种 click
    // 前瞻窗 2s：0/1/2s 三拍入窗；tick0 = 小节头重音。
    expect(sound.scheduled.map((e) => e.$2), const [
      Duration.zero,
      Duration(seconds: 1),
      Duration(seconds: 2),
    ]);
    expect(sound.scheduled.map((e) => e.$1), [0, 1, 1]);
    expect(engine.currentTick.value, 0);
    await engine.stop();
  });

  test('推进时钟：后续拍间隔与 BPM 一致（逐拍误差远小于 1ms）', () async {
    final (engine, sound) = make(bpm: 120, sub: 2); // tick 0.25s
    await engine.start();
    expect(sound.scheduled.length, 9); // 0..2.0s 共 9 拍
    for (var i = 0; i < 9; i++) {
      expect(sound.scheduled[i].$2, Duration(milliseconds: 250 * i));
    }
    sound.engineTimeValue = const Duration(milliseconds: 4300);
    engine.onTick();
    // 卡了两秒多：中间错过的拍（晚超过半个拍距）不补响，只从当前这一拍
    // （4.25s，晚 50ms，不到半个拍距）接着往后铺，间隔仍精确 250ms。
    final rest = sound.scheduled.sublist(9);
    expect(rest.first.$2, const Duration(milliseconds: 4250));
    for (var i = 1; i < rest.length; i++) {
      expect(rest[i].$2.inMicroseconds - rest[i - 1].$2.inMicroseconds,
          250000);
    }
    // tick 8 = 第 3 小节头（重音）；tick 17 = 4.25s 处的细分弱拍。
    expect(sound.scheduled[8].$1, 0);
    expect(rest.first.$1, 2);
    await engine.stop();
  });

  test('运行中改 BPM：相位连续重排，间隔立即变', () async {
    final (engine, sound) = make(bpm: 60);
    await engine.start(); // 铺 0/1/2s
    sound.engineTimeValue = const Duration(milliseconds: 3200);
    engine.onTick(); // 续铺 3/4/5s
    expect(sound.scheduled.length, 6);
    // 3.3s（已过拍 3 的 30%）改到 120bpm：剩余 70% 按新拍距 0.35s 走完，
    // 下一拍 3.65s 起、间隔 0.5s。
    sound.engineTimeValue = const Duration(milliseconds: 3300);
    engine.cfg =
        const MetronomeConfig(bpm: 120, beatsPerBar: 4, subdivision: 1);
    expect(sound.stopCount, 2); // 未响的 4s/5s 两拍被取消
    final newTicks = sound.scheduled.sublist(6);
    expect(newTicks.map((e) => e.$2), const [
      Duration(milliseconds: 3650),
      Duration(milliseconds: 4150),
      Duration(milliseconds: 4650),
      Duration(milliseconds: 5150),
    ]);
    // 新 BPM 下的间隔 0.5s；tick 4 = 第 2 小节头 → 重音。
    expect(newTicks[1].$2 - newTicks[0].$2, const Duration(milliseconds: 500));
    expect(newTicks[0].$1, 0);
    await engine.stop();
  });

  test('运行中改细分：间隔减半', () async {
    final (engine, sound) = make(bpm: 60);
    await engine.start();
    sound.engineTimeValue = const Duration(milliseconds: 1300);
    // 单细分改八分细分：当前拍剩余 70% 按 0.35s 走完，后续间隔 0.5s。
    engine.cfg =
        const MetronomeConfig(bpm: 60, beatsPerBar: 4, subdivision: 2);
    final newTicks = sound.scheduled.sublist(3); // 首窗 0/1/2s 共 3 拍
    expect(newTicks.first.$2, const Duration(milliseconds: 1650));
    for (var i = 1; i < newTicks.length; i++) {
      expect(newTicks[i].$2.inMicroseconds - newTicks[i - 1].$2.inMicroseconds,
          500000);
    }
    await engine.stop();
  });

  test('运行中改拍号：后续重音按新拍号落位', () async {
    final (engine, sound) = make(bpm: 60); // 4/4：tick 4 本该是重音
    await engine.start();
    sound.engineTimeValue = const Duration(milliseconds: 3200);
    engine.onTick();
    sound.engineTimeValue = const Duration(milliseconds: 3300);
    engine.cfg =
        const MetronomeConfig(bpm: 60, beatsPerBar: 3, subdivision: 1);
    // 改成 3/4 后：tick 4/5 都不是 3 的倍数 → 强拍而非重音。
    final newTicks = sound.scheduled.sublist(6);
    expect(newTicks.map((e) => e.$1), [1, 1]);
    await engine.stop();
  });

  test('静音小节：每 4 小节的第 4 小节不出声、灯照常走', () async {
    final (engine, sound) = make(); // 60bpm 4/4：bar3 = tick 12..15
    engine.muteFourthBar = true;
    await engine.start();
    for (var s = 1; s <= 17; s++) {
      sound.engineTimeValue = Duration(seconds: s);
      engine.onTick();
    }
    final seconds = sound.scheduled.map((e) => e.$2.inSeconds).toSet();
    expect(seconds.contains(11), isTrue); // 第 3 小节末拍照常
    expect(seconds.contains(12), isFalse); // 第 4 小节整小节静音
    expect(seconds.contains(15), isFalse);
    expect(seconds.contains(16), isTrue); // 第 5 小节恢复出声
    // 灯走边界游标：静音小节里 currentTick 照常推进（只亮灯不出声）。
    expect(engine.currentTick.value, 17);
    await engine.stop();
  });

  test('stop：取消未响声部、释放音源、设备恢复空闲自停', () async {
    final (engine, sound) = make();
    await engine.start();
    sound.engineTimeValue = const Duration(milliseconds: 300);
    engine.onTick();
    await engine.stop();
    expect(engine.running, isFalse);
    expect(engine.currentTick.value, -1);
    expect(sound.stopCount, 2); // 未响的 1s/2s 两拍被取消
    expect(sound.disposeCount, 3); // 三种 click 音源释放
    expect(sound.keepAlive, isFalse);
  });

  test('bpmFromTaps', () {
    final base = DateTime(2026, 10, 25);
    final taps = [base, base.add(const Duration(milliseconds: 500)),
        base.add(const Duration(seconds: 1)),
        base.add(const Duration(milliseconds: 1500))];
    expect(bpmFromTaps(taps), closeTo(120, 0.1));
    expect(bpmFromTaps(taps.sublist(0, 1)), 0);
  });

  test('tap 间隔超 2 秒被忽略', () {
    final base = DateTime(2026, 10, 25);
    final taps = [base, base.add(const Duration(milliseconds: 500)),
        base.add(const Duration(seconds: 5)),
        base.add(const Duration(seconds: 5, milliseconds: 500))];
    expect(bpmFromTaps(taps), closeTo(120, 0.1)); // 只用最后两个
  });

  test('起播过程中被要求停止：等待结束后不起播，并清理干净', () async {
    final (engine, sound) = make();
    sound.loadGate = Completer<void>();
    final starting = engine.start();
    await Future<void>.delayed(Duration.zero); // 让 start 进入装载等待
    await engine.stop();
    sound.loadGate!.complete();
    await starting;

    expect(engine.running, isFalse);
    expect(sound.scheduled, isEmpty, reason: '不起播，不排任何拍');
    expect(sound.disposeCount, 3, reason: '已经装入的音源全部释放');
    expect(sound.keepAlive, isFalse, reason: '设备恢复空闲自停');
  });

  test('装载音源失败：已装入的音源被释放，设备恢复空闲自停', () async {
    final (engine, sound) = make();
    sound.failLoadAt = 1; // 第二个音源装载失败
    await expectLater(engine.start(), throwsStateError);
    expect(engine.running, isFalse);
    expect(sound.disposeCount, 1);
    expect(sound.keepAlive, isFalse);
  });

  test('主线程卡顿后，错过的拍不挤在一起补响', () async {
    final (engine, sound) = make(); // 60 BPM：拍距 1 秒
    await engine.start();
    final before = sound.scheduled.length;

    // 主线程卡了 10 秒（引擎时钟照走），下一次调度时中间已经错过 7 拍。
    sound.engineTimeValue = const Duration(seconds: 10);
    engine.onTick();

    final added = sound.scheduled.skip(before).toList();
    expect(added, isNotEmpty, reason: '现在之后的拍照常排');
    for (final (_, at) in added) {
      expect(at, greaterThan(const Duration(seconds: 9, milliseconds: 900)),
          reason: '错过的拍不排在过去的时刻');
    }
  });
}
