// 真引擎回归（heavy：需要本机有可用的音频输出设备，全程音量 0）。
//
// soloud 在最后一个声部结束约 0.5s 后自动停掉输出设备，引擎时钟随之
// 冻结。2026-12-09 用户实测"点击播放没响应"的一类根因：起播瞬间没有
// 声部可排时（仅视觉档的预备拍不出声、一小节又长于 2s 前瞻窗），没人
// 把设备拉起来，时间轴永远停在起播点。暂停后恢复、关打点后的长休止
// 也是同一机制。假引擎的时钟恒走，测不出这一类问题，所以这条用例必须
// 跑真引擎。
@Tags(['heavy'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_soloud/flutter_soloud.dart'
    show AudioDeviceState, SoLoud;
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/play_metronome.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_player.dart';
import 'package:guitarbar/audio/sound_engine.dart';
import 'package:guitarbar/core/score/score_ir.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_soloud 初始化时要临时目录（path_provider）：测试环境没有
  // 插件，改给系统临时目录。
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => Directory.systemTemp.path);

  /// 75 BPM：一小节 3.2s，长于 2s 前瞻窗；每拍一个 6 弦空弦音，共 4 小节。
  ScoreIr dense() => ScoreIr(
        version: 1,
        title: 't',
        tempo: 75,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            for (var m = 0; m < 4; m++)
              MeasureIr(
                  index: m,
                  confidence: 1,
                  failed: false,
                  notes: [
                    for (var b = 0; b < 4; b++)
                      NoteIr(beat: b.toDouble(), duration: 1, string: 6, fret: 0),
                  ]),
          ]),
        ],
      );

  /// 长休止谱：第 1、4 小节各一个全音符，中间两小节休止（75 BPM，共 14 秒）。
  ScoreIr rests() => ScoreIr(
        version: 1,
        title: 't',
        tempo: 75,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            for (var m = 0; m < 4; m++)
              MeasureIr(
                  index: m,
                  confidence: 1,
                  failed: false,
                  notes: m == 0 || m == 3
                      ? const [
                          NoteIr(
                              beat: 0, duration: 4, string: 6, fret: 0)
                        ]
                      : const []),
          ]),
        ],
      );

  /// 最多等 [limit]，直到 [ready] 成立。
  Future<bool> until(bool Function() ready,
      {Duration limit = const Duration(seconds: 6)}) async {
    final end = DateTime.now().add(limit);
    while (DateTime.now().isBefore(end)) {
      if (ready()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return ready();
  }

  test('真引擎：设备空闲自停后起播，仅视觉档与声音档的时间轴都能推进', () async {
    final engine = SoundEngine.I;
    final bank = SteelSampleBank(engine, assetLoader: rootBundle.load);
    var ended = 0;
    final player = SampleScorePlayer(engine, bank, onEnded: () => ended++)
      ..volume = 0;
    await bank.preloadFor(dense());

    for (final mode in [TickMode.visual, TickMode.full]) {
      // 等设备空闲自停（引擎时钟冻结）——用户按播放时的常态。
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final frozen = engine.engineNow();
      expect(SoLoud.instance.getAudioDeviceState(), AudioDeviceState.stopped,
          reason: '前提：输出设备已空闲自停');
      expect(engine.engineNow(), frozen, reason: '前提：引擎时钟已冻结');

      player.tickMode = mode;
      expect(await player.play(dense()), isTrue);
      expect(await until(() => engine.engineNow() != frozen,
          limit: const Duration(seconds: 2)), isTrue,
          reason: '$mode：起播后引擎时钟必须推进');
      expect(await until(() => player.positionSeconds.value > 0.5), isTrue,
          reason: '$mode：一小节预备拍之后音乐开始，位置离开起播点');
      await player.stop();
    }

    // 停止后设备恢复默认：余音过后空闲自停，时钟再次冻结。
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final resting = engine.engineNow();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(engine.engineNow(), resting, reason: '停止后设备不应一直运行');

    // 打点关：暂停后恢复、长休止都靠设备保持运行推进到曲终（此前这两种
    // 情况下没有声部可排，时钟冻结，永远到不了曲终）。
    player.tickMode = TickMode.off;
    expect(await player.play(rests()), isTrue);
    // 暂停点取在 2 秒之后：恢复若错误地从头开始，要 2 秒多才会重新越过
    // 暂停点，下面"1 秒内越过"的断言就能拦住。
    expect(await until(() => player.positionSeconds.value > 2.0), isTrue);
    player.pause();
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(SoLoud.instance.getAudioDeviceState(), AudioDeviceState.stopped,
        reason: '前提：暂停期间设备已空闲自停');
    final pausedAt = player.positionSeconds.value;
    player.resume();
    expect(
        await until(() => player.positionSeconds.value > pausedAt,
            limit: const Duration(seconds: 1)),
        isTrue,
        reason: '暂停后恢复：1 秒内从暂停位置继续推进（不是从头重播）');
    expect(player.positionSeconds.value, lessThan(pausedAt + 1.0),
        reason: '恢复点连续：不跳到别处');
    // 之后是谱面 3.2–9.6 秒的长休止（没有任何音）：时间轴照常推进到曲终。
    expect(await until(() => ended > 0, limit: const Duration(seconds: 30)),
        isTrue,
        reason: '越过长休止并曲终');
    expect(player.playing, isFalse);
    await bank.dispose();
    await engine.shutdown();
  }, timeout: const Timeout(Duration(minutes: 3)));
}
