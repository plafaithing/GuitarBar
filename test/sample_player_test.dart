import 'dart:async';

import 'dart:typed_data';

import 'package:flutter_soloud/flutter_soloud.dart'
    show AudioSource, SoundHash, SoundHandle;
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_player.dart';
import 'package:guitarbar/audio/play_metronome.dart';
import 'package:guitarbar/audio/score_player.dart' show ScorePlayback;
import 'package:guitarbar/audio/sound_engine.dart'
    show OutputDeviceStartFailure;
import 'package:guitarbar/core/score/score_ir.dart';

import 'score_player_test.dart' show FakeEngine;

/// 实时采样播放器：FakeEngine + 假 assetLoader（不触 soloud/assets），
/// onTick 直测（Timer 周期在测试里难控，先例见 score_player_test）。
void main() {
  NoteIr n(double beat, int string, int fret,
          {String? technique, bool palmMute = false, bool tap = false}) =>
      NoteIr(
          beat: beat,
          duration: 1,
          string: string,
          fret: fret,
          technique: technique,
          palmMute: palmMute,
          tap: tap);

  ScoreIr buildIr(List<NoteIr> notes, {bool failedMeasure = false}) => ScoreIr(
        version: 1,
        title: 't',
        tempo: 60, // 1 拍 = 1s，心算友好
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            MeasureIr(
                index: 0,
                confidence: failedMeasure ? 0 : 1,
                failed: failedMeasure,
                notes: notes),
          ]),
        ],
      );

  /// 四分音符四枚（beat 0/1/2/3，全 6 弦空弦），时长 = 4 拍 + 1.2s 尾音。
  ScoreIr fourNotes() => buildIr([n(0, 6, 0), n(1, 6, 0), n(2, 6, 0), n(3, 6, 0)]);

  (SampleScorePlayer, _KeyEngine, SteelSampleBank) make(
      {Future<ByteData> Function(String)? loader, void Function()? onEnded}) {
    final engine = _KeyEngine();
    final bank = SteelSampleBank(engine,
        assetLoader: loader ?? ((_) async => ByteData(4)));
    final player = SampleScorePlayer(engine, bank, onEnded: onEnded)
      ..tickMode = TickMode.off; // 本测试聚焦音符调度；count-in/打点另测
    return (player, engine, bank);
  }

  test('play：预载 + 前瞻调度（窗口内事件钉到引擎时钟，scale 接线）', () async {
    final (player, engine, _) = make();
    final ok = await player.play(fourNotes());
    expect(ok, isTrue);
    expect(player.playing, isTrue);
    // 四枚同弦空弦 → 交替拨弦 Up/Down 两文件各载一次（2026-11-01 技法音效）。
    expect(engine.oggCount, 2);
    // 前瞻窗口 2.0s（2026-11-24：0.5s 窗口被 GC/内存压力拖过即断流——
    // 事件全驻内存，提前钉到引擎时钟零成本）：beat 0/1/2（t=0/1/2s）
    // 起播即入队，beat 3（t=3s）在窗外。
    expect(engine.scheduleLog, [
      (Duration.zero, Duration.zero),
      (const Duration(seconds: 1), Duration.zero),
      (const Duration(seconds: 2), Duration.zero),
    ]);
    expect(engine.lastScale, 1.0); // 空弦精确命中
    // 普通音不按时值截停：duration=zero 完整自然衰减（2026-11-25 用户
    // 对照 制谱基准 实证——同弦连拨叠振不断音；仅 staccato/grace 等保留短值）。
    expect(engine.lastDuration, Duration.zero);
    expect(player.durationSeconds, 5.2); // 4 拍 + 1.2 尾音

    // 时间推进到 1.2s：beat 3（time 3.0）进入前瞻窗口入队。
    engine.engineTimeValue = const Duration(milliseconds: 1200);
    player.onTick();
    expect(engine.scheduleCount, 4);
    expect(engine.lastAt, const Duration(seconds: 3));
    expect(player.positionSeconds.value, 1.2);
    await player.stop();
  });

  test('ScorePlayback 公共面：SampleScorePlayer 与 ScorePlayer 同构', () {
    final (player, _, _) = make();
    expect(player, isA<ScorePlayback>());
  });

  test('PitchShift 滤镜只激活在用到的音源上（滑音 / 揉弦 / 弯音 / 颤音）',
      () async {
    // 滤镜一旦激活，该音源的每个声部每帧都跑拉伸器（shift=1.0 也不跳过）：
    // 普通音不该激活——iPad 上全曲激活会把音频线程压到打点发毛。
    final (player, engine, _) = make();
    expect(await player.play(fourNotes()), isTrue);
    expect(engine.pitchActivateCount, 0);
    await player.stop();

    final (player2, engine2, _) = make();
    final ir = buildIr([
      n(0, 6, 0),
      NoteIr(beat: 1, duration: 1, string: 5, fret: 0, vibrato: true),
    ]);
    expect(await player2.play(ir), isTrue);
    expect(engine2.pitchActivateCount, 1, reason: '只有揉弦那条用的采样激活');
    await player2.stop();
  });

  test('曲终：时间轴越过时长 → onEnded + playing 归假 + position 归零', () async {
    var ended = 0;
    final (player, engine, _) = make(onEnded: () => ended++);
    await player.play(fourNotes());
    engine.engineTimeValue = const Duration(seconds: 6); // > 5.2
    player.onTick();
    expect(ended, 1);
    expect(player.playing, isFalse);
    expect(player.positionSeconds.value, 0);
    // 曲终不切余振：句柄留给下一轮 play/stop 收割。
    expect(engine.stopCount, 0);
  });

  test('预载失败（资源缺失）：play 返回 false，零调度', () async {
    final (player, engine, _) = make(loader: (path) async {
      if (path.contains('6E40')) throw Exception('missing');
      return ByteData(4);
    });
    final ok = await player.play(fourNotes());
    expect(ok, isFalse);
    expect(player.playing, isFalse);
    expect(engine.scheduleCount, 0);
  });

  test('预载失败：不残留起播记忆（否则下次被当成插针）', () async {
    // 12-03 复核探针实锤：页面总是把起播点作为 startAt 传入，play 的
    // 失败出口不清 _pendingSeek → 停止后没有新插针时，下一次起播仍从
    // 旧位置开始。（先 seekToSecond 再 play 不触发：play 开头的 stop
    // 会清掉。）
    final (player, _, _) = make(loader: (path) async => throw Exception('x'));
    expect(await player.play(fourNotes(), startAt: 6), isFalse);
    expect(player.pendingSeek, isNull,
        reason: '起播失败后不应残留起播记忆');
  });

  test('无可发音符（全 failed 小节）：play 返回 false → 调用方降级 KS', () async {
    final (player, engine, _) = make();
    final ok = await player.play(buildIr(const [], failedMeasure: true));
    expect(ok, isFalse);
    expect(engine.scheduleCount, 0);
  });

  test('坏调弦（非 6 弦）：play 返回 false', () async {
    final (player, _, _) = make();
    final ir = ScoreIr(
        version: 1,
        title: 't',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3'],
        capo: 0,
        tracks: [
          TrackIr(name: 'b', measures: [
            MeasureIr(
                index: 0, confidence: 1, failed: false, notes: [n(0, 4, 0)]),
          ]),
        ]);
    expect(await player.play(ir), isFalse);
  });

  // —— 死音 x 打板采样（2026-12-14 V1.4 规格 3.2）：technique == 'x' 改播
  // 真实拇指拍弦闷音采样（perc_dead_slap）；有音高的音/闷音/点弦不受影响。

  test('死音 x：装载打板采样一次，1.0 原速自然播完，力度沿用 0.7', () async {
    final (player, engine, _) = make();
    await player.play(buildIr([n(0, 6, 0, technique: 'x')]));
    // 只装载拍弦采样一枚（拨弦采样不再装载）。
    expect(engine.oggCount, 1);
    expect(engine.oggKeys, ['perc_dead_slap']);
    // 发声时刻照常按事件轴（beat 0 = 起播即响）。
    expect(engine.lastAt, Duration.zero);
    // 播放速率 1.0 不移调；自然播完不截短（0.3s 截短只留给兜底路径）。
    expect(engine.lastScale, 1.0);
    expect(engine.lastDuration, Duration.zero);
    // 音量沿用死音力度比例 0.7。
    expect(engine.scheduleVolumes.single, closeTo(0.7, 1e-9));
    await player.stop();
  });

  test('死音 x 同曲多枚：打板采样只装载一次，发声时刻照常排布', () async {
    final (player, engine, _) = make();
    await player.play(buildIr([
      n(0, 6, 0, technique: 'x'),
      n(1, 5, 0, technique: 'x'),
      n(2, 6, 0, technique: 'x'),
    ]));
    expect(engine.oggCount, 1, reason: '同一曲谱只装载一次（缓存命中）');
    expect(engine.scheduleLog.length, 3);
    expect(
        [for (final (at, _) in engine.scheduleLog) at.inMicroseconds / 1e6],
        [0, 1, 2].map((t) => closeTo(t.toDouble(), 1e-6)).toList(),
        reason: '发声时刻照常按事件轴（tempo 60：1 拍 = 1s）');
    await player.stop();
  });

  test('有音高的音 / 闷音 / 点弦仍走拨弦采样，不走打板采样', () async {
    final (player, engine, _) = make();
    await player.play(buildIr([
      n(0, 6, 0),
      n(1, 6, 0, palmMute: true),
      n(2, 6, 0, tap: true),
    ]));
    // 全部是拨弦采样（同弦交替 Up/Down 两文件），无打板采样键。
    expect(engine.oggKeys, everyElement(startsWith('Mrg12-Pck-Sus')));
    expect(engine.oggCount, 2);
    await player.stop();
  });

  test('打板采样装载失败：退回闷音拨弦 0.3s 截短，播放不中断', () async {
    var percAttempts = 0;
    final (player, engine, _) = make(loader: (path) async {
      if (path.contains('sounds/perc')) {
        percAttempts++;
        throw Exception('perc missing');
      }
      return ByteData(4);
    });
    await player.play(buildIr([
      n(0, 6, 0, technique: 'x'),
      n(1, 6, 0, technique: 'x'),
    ]));
    expect(percAttempts, 1, reason: '失败负缓存：同一失败采样不重复尝试');
    // 两枚死音退回闷音拨弦（同弦交替 Up/Down 两文件），播放照常。
    expect(engine.oggCount, 2);
    expect(player.playing, isTrue);
    expect(engine.lastDuration, const Duration(milliseconds: 300));
    await player.stop();
  });

  test('跳转记号：音符按回头后的顺序排入时间轴，播放头反查跟随跳转', () async {
    // | Segno A | To Coda B | D.S. al Coda C | Coda D | E → 播放 A B C A B D E
    // （各小节 4 拍、每小节第 1 拍一个音；tempo 60 → 1 拍 = 1s）。
    final (player, engine, _) = make();
    MeasureIr bar(int index, List<String> dirs) => MeasureIr(
        index: index,
        confidence: 1,
        failed: false,
        notes: [n(0, 6, 0)],
        directions: dirs);
    final ir = ScoreIr(
        version: 1,
        title: 't',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: 'b', measures: [
            bar(0, ['segno']),
            bar(1, ['daCoda']),
            bar(2, ['daSegnoAlCoda']),
            bar(3, ['coda']),
            bar(4, []),
          ]),
        ]);
    expect(await player.play(ir), isTrue);
    // 7 个播放小节：最后一个音在 24s，时长 = 24 + 1（时值）+ 1.2（尾音）。
    expect(player.durationSeconds, closeTo(26.2, 1e-6));
    // 时间推进到 25s：全部 7 个音（最后一个在 24s）都已进入前瞻窗口。
    engine.engineTimeValue = const Duration(seconds: 25);
    player.onTick();
    expect(engine.scheduleLog, [
      for (var k = 0; k < 7; k++) (Duration(seconds: 4 * k), Duration.zero),
    ]);
    // 播放头反查：12–16s 是重奏的 A（线性第 1 小节），20–24s 是尾声 D
    // （线性第 4 小节）。
    expect(player.linearBeatAt(13), 1);
    expect(player.linearBeatAt(21), 13);
    await player.stop();
  });

  test('pause/resume：切声部 + 时间轴零点搬移 + 指针回卷重排被切音', () async {
    final (player, engine, _) = make();
    await player.play(fourNotes());
    expect(engine.scheduleCount, 3); // beat 0/1/2（前瞻窗口 2s）
    player.pause();
    expect(player.paused, isTrue);
    expect(player.playing, isTrue); // 暂停≠停止
    expect(engine.stopCount, 3); // 窗口内 3 个声部被切（句柄有效 → stop）
    // 暂停中 tick 是空操作。
    engine.engineTimeValue = const Duration(seconds: 3);
    player.onTick();
    expect(engine.scheduleCount, 3);
    expect(player.positionSeconds.value, 0); // 冻结在暂停点

    player.resume();
    expect(player.paused, isFalse);
    player.onTick(); // t0 = 引擎现在(3s) - 暂停点(0) → beat 0/1/2 重排（被切过）
    expect(engine.scheduleCount, 6);
    // 从暂停点起推进 1.2s（引擎时钟 4.2s，绝对时钟不回拨）：beat 3 入队。
    engine.engineTimeValue = const Duration(milliseconds: 4200);
    player.onTick();
    expect(engine.scheduleCount, 7);
    // 引擎时刻 = 新零点(3s) + 事件轴时间(3s)——绝对时钟不回拨。
    expect(engine.lastAt, const Duration(seconds: 6));
    expect(player.positionSeconds.value, 1.2);
    await player.stop();
  });

  test('stop：playing 归假、position 归零、句柄收割；可重播（缓存命中）', () async {
    final (player, engine, _) = make();
    await player.play(fourNotes());
    await player.stop();
    expect(player.playing, isFalse);
    expect(player.positionSeconds.value, 0);
    expect(engine.stopCount, 3); // 窗口内 3 个句柄被收割
    // 重播：预载命中缓存（oggCount 不增——首遍已载 Up/Down 两文件），
    // 调度重新开始（beat 0/1/2 再入队）。
    final ok = await player.play(fourNotes());
    expect(ok, isTrue);
    expect(engine.oggCount, 2);
    expect(engine.scheduleCount, 6);
    await player.stop();
  });

  test('预载期间被 stop：放弃起播（代际守卫）', () async {
    final engine = FakeEngine();
    final gate = Completer<void>();
    final bank = SteelSampleBank(engine,
        assetLoader: (_) => gate.future.then((_) => ByteData(4)));
    final player = SampleScorePlayer(engine, bank)
      ..tickMode = TickMode.off; // 本测试聚焦音符调度；count-in/打点另测
    final playFuture = player.play(fourNotes());
    // 让 play 走到预载挂起点（gen 已捕获、等 gate 放行）。
    await pumpEventQueue();
    await player.stop(); // 预载挂起中停止 → 代际递增
    gate.complete();
    expect(await playFuture, isFalse);
    expect(player.playing, isFalse);
    expect(engine.scheduleCount, 0);
  });

  test('变速轴一致（2026-11-11；12-02 位置轴改谱面秒；12-14 变速不变调）：scale 与倍速无关 + 音乐位置连续 + 不误判曲终',
      () async {
    final (player, engine, _) = make();
    await player.play(fourNotes());
    expect(engine.lastScale, 1.0);
    // 播放到谱面 1.2s（beat 1 已调度）后切 2x：
    engine.engineTimeValue = const Duration(milliseconds: 1200);
    player.onTick();
    expect(player.positionSeconds.value, 1.2);
    player.setRate(2.0);
    expect(player.rate, 2.0);
    // 位置 = 谱面秒：变速瞬间数值不变，**音乐内容也不跳**（谱面 1.2s
    // 的音此刻仍在响）；时长不随 rate 缩放（与 KS 路径同口径）。
    expect(player.positionSeconds.value, closeTo(1.2, 1e-9));
    expect(player.durationSeconds, closeTo(4.0 + 1.2, 1e-9));
    expect(player.playing, isTrue); // 未被误判停止（⑤ 根因回归）
    // 时间再推进 1s（引擎 2.2s）：2x 下谱面秒每真实秒走 2 → 3.2。
    engine.engineTimeValue = const Duration(milliseconds: 2200);
    player.onTick();
    expect(player.positionSeconds.value, closeTo(3.2, 1e-5));
    // 变速时窗口内被切的谱面 2/3s 两音按新速重排：at = 1.2 + (谱面秒 −
    // 1.2)/2 → 1.6 / 2.1，全在未来（旧轴 2x 时 at 落在过去 → 挤响）。
    expect(engine.scheduleCount, 6, reason: '首排 4 + 重排 2');
    expect(engine.lastAt, const Duration(milliseconds: 2100));
    // 变速不变调（2026-12-14 规格 2.1）：scale 只随品位/跨采样移调，
    // 与倍速无关——空弦移调比恒 1.0。
    expect(engine.lastScale, closeTo(1.0, 1e-9));
    await player.stop();
  });
test('count-in：预备拍先响、音符全部排在预备时长之后（首小节不被跳过）',
    () async {
  final engine = FakeEngine();
  final bank = SteelSampleBank(engine,
      assetLoader: (_) async => ByteData(4));
  final player = SampleScorePlayer(engine, bank); // 打点默认开（产品语义）
  final ok = await player.play(fourNotes()); // 谱面 tempo=60：拍长 1.0s
  expect(ok, isTrue);
  // count-in = 一小节 4 拍 × 1.0s = 4s；音乐起播点推迟到此时长之后。
  const countSec = 4 * 60 / 60;
  // 起播瞬间只排入 4 声预备拍（音符在其出声前 2s 内才入窗——预备期
  // 间不排音乐）。**预备区间 [0, countSec) 内必须恰好 4 条**（预备拍）；
  // 音符排进预备区间即首小节被跳过（2026-12-01 用户实测根因：_t0
  // 符号写反）。
  List<double> logAts() => [
        for (final (at, _) in engine.scheduleLog) at.inMicroseconds / 1e6
      ]..sort();
  var ats = logAts();
  expect(ats.length, 4, reason: 'log=${engine.scheduleLog}');
  final preCount = ats.where((t) => t < countSec - 1e-6).length;
  expect(preCount, 4, reason: '预备区间内只有 4 条预备拍——多了说明音符/常规'
      'tick 被排进了预备区间（首小节被跳过）');
  expect(ats.first, closeTo(0, 1e-6), reason: '第一个预备拍即刻响');
  // 播放头：预备中停在起播点 0（UI 契约——notifier 恒 ≥ 0）。
  expect(player.positionSeconds.value, 0.0);
  // 推进到预备结束前 1s：音乐首拍入窗——打点与音符对齐不变量：音乐
  // 第 1 拍（countSec）时刻至少 2 条同刻（该拍的常规打点 + 首音）。
  engine.engineTimeValue = const Duration(milliseconds: 3000);
  player.onTick();
  ats = logAts();
  final atCountSec = ats.where((t) => (t - countSec).abs() < 1e-5).length;
  expect(atCountSec, greaterThanOrEqualTo(2),
      reason: '音乐首拍的打点与音符必须同刻（打点对齐） ats=$ats');
  await player.stop();
});

  // —— count-in 真实秒口径（R≠1，2026-12-02 实测"开渐进后打点与曲谱
  // 声音均消失"引出的口径修正守卫）——预备拍 at = _t0 + time/rate，
  // 推迟量必须按 rate 缩放（真实秒），否则 R≠1 时前几拍落在过去。

  /// 8 拍双小节谱（tempo 60，1 拍 = 1s）。
  ScoreIr twoBars() => ScoreIr(
        version: 1,
        title: 't',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            for (var m = 0; m < 2; m++)
              MeasureIr(
                  index: m,
                  confidence: 1,
                  failed: false,
                  notes: [
                    for (var b = 0; b < 4; b++)
                      n(b.toDouble(), 6, 0),
                  ]),
          ]),
        ],
      );

  (SampleScorePlayer, FakeEngine, SteelSampleBank) metMake() {
    final engine = FakeEngine();
    final bank = SteelSampleBank(engine,
        assetLoader: (_) async => ByteData(4));
    return (SampleScorePlayer(engine, bank), engine, bank);
  }

  List<double> sortedAts(FakeEngine e) => [
        for (final (at, _) in e.scheduleLog) at.inMicroseconds / 1e6
      ]..sort();

  /// 第 [from] 条之后新增的调度（引擎时刻秒，升序）——"这一步排了什么"。
  List<double> addedAts(FakeEngine e, int from) => [
        for (final (at, _) in e.scheduleLog.sublist(from))
          at.inMicroseconds / 1e6
      ]..sort();

  test('预备拍收尾：inCountIn 状态 + 临近结束一次回调（干录静音对时用）',
      () async {
    final (p, e, _) = metMake();
    var fired = 0;
    p.onCountInEnding = () => fired++;
    expect(await p.play(twoBars()), isTrue);
    expect(p.inCountIn, isTrue, reason: '起播即在预备拍中');
    expect(fired, 0, reason: '预备拍开始时不触发');
    // count-in 4s：还差 100ms 时不触发。
    e.engineTimeValue = const Duration(milliseconds: 3900);
    p.onTick();
    expect(fired, 0);
    // 临近结束（50ms 提前量内）触发一次；音乐尚未起播、播放头停在起播点。
    e.engineTimeValue = const Duration(milliseconds: 3960);
    p.onTick();
    expect(fired, 1, reason: '临近结束触发一次');
    expect(p.inCountIn, isTrue, reason: '音乐尚未起播');
    expect(p.positionSeconds.value, 0.0, reason: '预备中播放头停在起播点');
    // 越过边界：状态归假，回调不再重复。
    e.engineTimeValue = const Duration(milliseconds: 4100);
    p.onTick();
    expect(fired, 1, reason: '只触发一次');
    expect(p.inCountIn, isFalse, reason: '音乐已起播');
    expect(p.positionSeconds.value, closeTo(0.1, 1e-9));
    await p.stop();
    expect(p.inCountIn, isFalse, reason: '停止后预备状态不残留');
  });

  test('R≠1 起播 count-in：0.75x 预备拍全未来、首拍立即、间隔 = 拍长/rate',
      () async {
    final (p, e, _) = metMake();
    p.setRate(0.75);
    expect(await p.play(twoBars()), isTrue);
    var ats = sortedAts(e);
    // 预备拍 4 声：at = 0, 1.333, 2.667, 4（间隔 = 1s / 0.75）。
    expect(ats[0], closeTo(0, 1e-6), reason: '首拍立即 ats=$ats');
    expect(ats[1], closeTo(4 / 3, 1e-6));
    expect(ats[2], closeTo(8 / 3, 1e-6));
    expect(ats[3], closeTo(4, 1e-6));
    // 无过去拍；起播瞬间预备区间内恰 4 条（音符出声前 2s 才入窗）。
    expect(ats.where((t) => t < -1e-6), isEmpty);
    expect(ats.where((t) => t < 16 / 3 - 1e-6).length, 4, reason: 'ats=$ats');
    // 推进到音乐入窗：音乐起播 at = 一小节/rate = 5.333（该拍 tick+音符
    // ≥2 条同刻）。
    e.engineTimeValue = const Duration(milliseconds: 4500);
    p.onTick();
    ats = sortedAts(e);
    expect(ats.where((t) => (t - 16 / 3).abs() < 1e-5).length,
        greaterThanOrEqualTo(2), reason: 'ats=$ats');
    await p.stop();
  });

  test('R≠1 AB 回跳 count-in：0.75x 预备拍全未来、首拍立即、音乐音不落预备区间',
      () async {
    final (p, e, _) = metMake();
    p.setRate(0.75);
    expect(await p.play(twoBars()), isTrue);
    p.loopA = 0.5; // 谱面 0.5s
    p.loopB = 1.0; // 谱面 1.0s
    // 推过起播预备（4/0.75 = 5.333s）与 B 点（谱面 1.0 ⇔ engine 6.667s）。
    e.engineTimeValue = const Duration(milliseconds: 7000);
    p.onTick(); // 回跳 + 预备
    // 推进到 A 点之后的音入窗（A=0.5 后下一个事件 = 谱面 1.0s）。
    e.engineTimeValue = const Duration(milliseconds: 11100);
    p.onTick();
    final ats = sortedAts(e);
    // at 经微秒取整，首拍可能早 1µs——过滤边界留 2µs 余量。
    final after = ats.where((t) => t >= 7 - 2e-6).toList();
    // 恰好 6 条：预备拍 at = 7（立即）、8.333、9.667、11（间隔 1.333），
    // 然后音乐从 A 点续：谱面 1.0s 的 tick + 音符同刻排在
    // 11 + 1/0.75 = 13（紧随末拍一拍——不在预备区间内、也没有空档）。
    expect(after.length, 6, reason: 'after=$after');
    expect(after[0], closeTo(7, 1e-5), reason: '首拍立即 after=$after');
    expect(after[1], closeTo(7 + 4 / 3, 1e-5), reason: 'after=$after');
    expect(after[2], closeTo(7 + 8 / 3, 1e-5), reason: 'after=$after');
    expect(after[3], closeTo(11, 1e-5), reason: 'after=$after');
    expect(after[4], closeTo(13, 1e-5), reason: 'after=$after');
    expect(after[5], closeTo(13, 1e-5), reason: 'after=$after');
    expect(ats.where((t) => t < -1e-6), isEmpty);
    await p.stop();
  });

  // —— 位置轴 = 谱面秒（2026-12-02 根治；用户实测"开渐进后无声音、片段
  // 反复播放"的**真根因**）——位置/时长/AB 点/点音起播一律谱面秒（与
  // 页面层、KS 路径同口径）；rate 只决定谱面秒走多快。此前位置 = 流逝
  // 秒 ÷ rate²、重锚又按 位置×rate 取事件，三者互相矛盾：0.75x 下回 A
  // 实际落在 A×0.75、每个重锚点后静音 位置×(1-rate) 秒、播放头跑到
  // 声音前面 1/rate² 倍、慢速时曲终提前。

  /// n 小节 4/4 四分音符谱（tempo 60：谱面秒 = 拍序号）。
  ScoreIr barsIr(int bars) => ScoreIr(
        version: 1,
        title: 't',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            for (var m = 0; m < bars; m++)
              MeasureIr(
                  index: m,
                  confidence: 1,
                  failed: false,
                  notes: [
                    for (var b = 0; b < 4; b++) n(b.toDouble(), 6, 0),
                  ]),
          ]),
        ],
      );

  test('位置轴=谱面秒：0.5x 播放位置与出声一致、曲终不提前', () async {
    final (p, e, _) = metMake();
    p.tickMode = TickMode.off; // 隔离预备拍：只看位置与出声的关系
    p.setRate(0.5);
    expect(await p.play(barsIr(8)), isTrue); // 谱面 32s + 1.2s 尾音
    // 时长不随 rate 缩放（谱面秒）。
    expect(p.durationSeconds, closeTo(32 + 1.2, 1e-9));
    // 引擎 10s：0.5x 下声音走到谱面 5s——位置必须也是 5（旧轴显示 20，
    // 播放头跑到声音的 4 倍处）。
    e.engineTimeValue = const Duration(seconds: 10);
    p.onTick();
    expect(p.positionSeconds.value, closeTo(5, 1e-9));
    // 真实 32.6s 时音乐才到谱面 16.3s：仍在播（旧轴此处误判曲终）。
    e.engineTimeValue = const Duration(milliseconds: 32600);
    p.onTick();
    expect(p.playing, isTrue, reason: '0.5x 全曲应播满 2×32s 才结束');
    expect(p.positionSeconds.value, closeTo(16.3, 1e-9));
    await p.stop();
  });

  test('变速瞬间音乐位置连续：0.75x 续播无静音、AB 回跳落在 A 点', () async {
    final (p, e, _) = metMake();
    p.tickMode = TickMode.off; // 隔离 count-in，只看音符轴
    expect(await p.play(barsIr(8)), isTrue);
    p.loopA = 8; // 第 3 小节
    p.loopB = 16; // 第 5 小节
    // 原速播到谱面 12s，切 0.75x。
    e.engineTimeValue = const Duration(seconds: 12);
    p.onTick();
    final mark = e.scheduleLog.length;
    p.setRate(0.75);
    expect(p.positionSeconds.value, closeTo(12, 1e-9), reason: '谱面位置不跳');
    // 续播：谱面 12s 的音此刻发声（at=12，立即），之后谱面 13s →
    // 12 + 1/0.75（旧轴：先静音 12×(1-0.75)=3s）。
    final added = addedAts(e, mark);
    expect(added[0], closeTo(12, 1e-6), reason: 'added=$added');
    expect(added[1], closeTo(12 + 1 / 0.75, 1e-6), reason: 'added=$added');
    // 2 个谱面秒之后（真实 2/0.75s）位置 = 14。
    e.engineTimeValue =
        Duration(microseconds: ((12 + 2 / 0.75) * 1e6).round());
    p.onTick();
    // （引擎时刻经微秒取整，位置带 ~1e-7 误差。）
    expect(p.positionSeconds.value, closeTo(14, 1e-5));
    // 越过 B（谱面 16s）回 A：位置 = A=8（旧轴落到 8×0.75=6），A 点的音
    // 在回跳时刻立即续上（旧轴：静音 8×(1-0.75)=2s 后才从谱面 6s 起播）。
    final markWrap = e.scheduleLog.length;
    e.engineTimeValue = const Duration(seconds: 30);
    p.onTick();
    expect(p.positionSeconds.value, closeTo(8, 1e-5), reason: '回跳落在 A 点');
    // 回跳这一步排入：谱面 8s → at=30.0（立即）、谱面 9s → 30 + 1/0.75。
    final atWrap = addedAts(e, markWrap);
    expect(atWrap.length, greaterThanOrEqualTo(2), reason: 'atWrap=$atWrap');
    expect(atWrap[0], closeTo(30.0, 1e-6), reason: 'atWrap=$atWrap');
    expect(atWrap[1], closeTo(30 + 1 / 0.75, 1e-6), reason: 'atWrap=$atWrap');
    await p.stop();
  });

  test('预备中变速（点音起播 count-in 内开渐进）：预备按新速重铺、音乐仍从起播点开始',
      () async {
    final (p, e, _) = metMake();
    // 从谱面 4s 起播（第 2 小节）：预备拍 0/1/2/3s，音乐 4s 起。
    expect(await p.play(twoBars(), startAt: 4), isTrue);
    // 预备中（3.5s）开渐进 → setRate(0.75)：预备按 0.75x 从此刻重铺，
    // 音乐仍从起播点 4s 开始（旧实现取钳 0 的位置重锚 → 音乐从曲首
    // 立即炸出、剩余预备拍被切）。
    e.engineTimeValue = const Duration(milliseconds: 3500);
    p.progressiveOn = true;
    expect(p.rate, 0.75);
    // 音乐起播时刻 = 3.5 + 一小节/0.75。
    const musicAt = 3.5 + 16 / 3;
    var after = sortedAts(e).where((t) => t >= 3.5 - 1e-6).toList();
    // 此刻只有 4 声预备拍（3.5 起、间隔 1/0.75），没有任何音乐。
    expect(after.length, 4, reason: 'after=$after');
    expect(after[0], closeTo(3.5, 1e-6));
    expect(after[3], closeTo(3.5 + 3 * 4 / 3, 1e-6));
    expect(p.positionSeconds.value, 4.0, reason: '预备中播放头停在起播点');
    // 推进到音乐入窗：起播点 4s 的打点与音符同刻排在 musicAt。
    e.engineTimeValue = const Duration(milliseconds: 7500);
    p.onTick();
    after = sortedAts(e).where((t) => t >= 3.5 - 1e-6).toList();
    expect(after.where((t) => (t - musicAt).abs() < 1e-6).length, 2,
        reason: '起播点的 tick + 音符同刻 after=$after');
    // 预备区间 (3.5, musicAt) 内除 4 声预备拍外无音乐。
    expect(after.where((t) => t > 7.5 + 1e-6 && t < musicAt - 1e-6),
        isEmpty, reason: 'after=$after');
    await p.stop();
  });

  test('预备中关闭打点：已排入的预备拍即时切掉、灯排灭，音乐照常起播',
      () async {
    final (p, e, _) = metMake();
    expect(await p.play(twoBars()), isTrue);
    expect(sortedAts(e).length, 4, reason: '起播瞬间已排入 4 声预备拍');
    p.tickBeat.value = -2; // posTimer 未跑（测试直调），模拟灯排预备态
    await p.setTickMode(TickMode.off);
    expect(e.stopCount, 4, reason: '已排入的 4 声预备拍全部被切（即关即停）');
    expect(p.tickBeat.value, -1);
    // 预备时段过后音乐照常开始（无打点）：谱面位置从 0 起走。
    e.engineTimeValue = const Duration(milliseconds: 4200);
    p.onTick();
    expect(p.playing, isTrue);
    expect(p.positionSeconds.value, closeTo(0.2, 1e-5));
    await p.stop();
  });

  test('预备中暂停再恢复：从音乐起播点直接续播（不补预备拍、不回曲首）',
      () async {
    final (p, e, _) = metMake();
    expect(await p.play(twoBars(), startAt: 4), isTrue); // 音乐从谱面 4s 起
    e.engineTimeValue = const Duration(milliseconds: 3500);
    p.pause();
    expect(p.positionSeconds.value, 4.0, reason: '预备中播放头停在起播点');
    final mark = e.scheduleLog.length;
    e.engineTimeValue = const Duration(seconds: 5);
    p.resume();
    // 恢复瞬间谱面 4s 的音符 + 打点此刻发声（at=5），其后谱面 5s/6s
    // 各在 1s/2s 后（出声前 2s 内的入窗）；没有补铺的预备拍。
    final added = addedAts(e, mark);
    expect(added, [5, 5, 6, 6, 7, 7].map((t) => closeTo(t, 1e-5)).toList(),
        reason: 'added=$added');
    await p.stop();
  });

  test('暂停中变速：续播点仍是暂停位置（不把暂停时长算进去）', () async {
    final (p, e, _) = metMake();
    p.tickMode = TickMode.off;
    expect(await p.play(barsIr(8)), isTrue);
    e.engineTimeValue = const Duration(seconds: 5);
    p.onTick();
    p.pause(); // 暂停在谱面 5s
    // 暂停期间引擎时钟继续走（60s）——变速不得把暂停时长算进续播点
    //（dsh 终测实锤的旧缺陷：续播点被推到 65s，恢复即曲终）。
    e.engineTimeValue = const Duration(seconds: 65);
    p.setRate(0.5);
    expect(p.positionSeconds.value, closeTo(5, 1e-5));
    p.resume();
    expect(p.playing, isTrue, reason: '恢复后不应直接曲终');
    expect(p.positionSeconds.value, closeTo(5, 1e-5));
    // 续播：谱面 5s 的音此刻发声，谱面 6s 的在 1/0.5 = 2s 后。
    expect(e.lastAt, const Duration(seconds: 67));
    await p.stop();
  });

  // —— 变速不变调（2026-12-14 规格 2.1，全路径一致）——

  test('变速不变调：0.5/0.75/1.5x 下 scale 与 1.0x 相同，发声时刻严格按倍速缩放',
      () async {
    // 6 弦空弦的移调 speed 恒 1.0：任何倍速传给引擎的 scale 都必须是
    // 1.0（音高不随变速漂移），发声时刻 = 谱面秒 / rate。
    for (final r in [0.5, 0.75, 1.5]) {
      final (p, e, _) = metMake();
      p.tickMode = TickMode.off; // 隔离预备拍，只看音符调度
      p.setRate(r);
      expect(await p.play(twoBars()), isTrue);
      expect(e.lastScale, closeTo(1.0, 1e-9),
          reason: 'rate=$r 的采样 scale 必须与 1.0x 相同');
      final ats = sortedAts(e);
      expect(ats, isNotEmpty);
      for (var k = 0; k < ats.length; k++) {
        expect(ats[k], closeTo(k / r, 1e-6),
            reason: 'rate=$r 谱面 ${k}s 的音应排在真实 ${k / r}s');
      }
      await p.stop();
    }
  });

  test('快放柔和淡出：>1.1x 普通音挂音量 ramp（尾长按倍率缩放）；1.0x / 0.5x 不挂',
      () async {
    // 同弦 1s 间隔的普通音：余振窗口 noteSeconds = 1.0（谱面秒）。
    final (p1, _, _) = metMake();
    p1.tickMode = TickMode.off;
    expect(await p1.play(twoBars()), isTrue);
    expect(p1.volumeRampCount, 0, reason: '1.0x 无淡出：完整自然衰减');
    await p1.stop();
    final (p2, _, _) = metMake();
    p2.tickMode = TickMode.off;
    p2.setRate(1.5);
    expect(await p2.play(twoBars()), isTrue);
    // 入窗音符（谱面 ≤ 2×1.5 = 3s）各挂一条 ramp；步数 = 窗口/1.5 折
    // 16ms 步进（前半段满音量、后半段线性淡到 0，不硬截停）。
    expect(p2.volumeRampCount, 4, reason: '谱面 0/1/2/3s 四音各一条');
    expect(p2.lastVolumeRampSteps,
        (1.0 / 1.5 * 500 / 16).round(), reason: '尾长 = 1s 谱面 / 1.5x');
    await p2.stop();
    final (p3, _, _) = metMake();
    p3.tickMode = TickMode.off;
    p3.setRate(0.5);
    expect(await p3.play(twoBars()), isTrue);
    expect(p3.volumeRampCount, 0, reason: '慢速不截尾：普通音完整自然衰减');
    await p3.stop();
  });

  // —— 循环间预备拍开关（设置页，12-02 用户需求）——用户口径："只有第一次
  // 打点多一小节，其余循环没有"。"第一次" = 每次开始播放后**第一次回到
  // A 点**（用户把循环回 A 重新开始叫"开始播放"）；从循环段内起播时，
  // 起播那一小节就是第一次。首版误做成"只在点播放时打"，用户实测推翻。

  test('循环间预备拍关闭：从循环段之前起播 → 第一次回到 A 打一小节，之后不再打',
      () async {
    final (p, e, _) = metMake();
    p.countInOnLoops = false;
    p.loopA = 8;
    p.loopB = 16;
    expect(await p.play(barsIr(8)), isTrue);
    // 起播预备拍照常（4 声，音乐从 4s 起）。
    expect(sortedAts(e).length, 4, reason: '起播预备拍保留');
    // 第一次回到 A（引擎 25s 时谱面 21s 已越过 B）：先打一小节预备拍
    //（25/26/27/28s 四声），音乐再从 A 点起。
    e.engineTimeValue = const Duration(seconds: 25);
    p.onTick();
    var added = addedAts(e, 4);
    expect(added.length, 4, reason: '第一次回 A：一小节预备拍 added=$added');
    expect(added, [25, 26, 27, 28].map((t) => closeTo(t, 1e-5)).toList(),
        reason: 'added=$added');
    expect(p.positionSeconds.value, 8.0, reason: '预备中播放头停在 A 点');
    // 第二次回到 A（引擎 45s 时谱面 24s 又越过 B）：不再打预备拍，直接
    // 从 A 点续播——这一步只排入 A 点起的音符与打点（谱面 8/9/10s）。
    final mark = e.scheduleLog.length;
    e.engineTimeValue = const Duration(seconds: 45);
    p.onTick();
    added = addedAts(e, mark);
    expect(added, [45, 45, 46, 46, 47, 47].map((t) => closeTo(t, 1e-5)).toList(),
        reason: '第二次回 A：无预备拍 added=$added');
    await p.stop();
  });

  test('循环间预备拍关闭：整曲重播（restartFrom）后第一次回到 A 仍打一小节',
      () async {
    // 整曲重播 = 又从 AB 段之前开始，应与从曲首起播同一口径：这一轮
    // 第一次回到 A 点打一小节预备拍（此前重播会把"第一次"的标记用掉）。
    final (p, e, _) = metMake();
    p.countInOnLoops = false;
    p.loopA = 8;
    p.loopB = 16;
    expect(await p.play(barsIr(8)), isTrue); // 从曲首（AB 段之前）起播
    e.engineTimeValue = const Duration(seconds: 8); // 谱面 4s
    p.onTick();
    final mark = e.scheduleLog.length;
    p.restartFrom(0);
    expect(addedAts(e, mark), [8, 9, 10, 11].map((t) => closeTo(t, 1e-5)).toList(),
        reason: '整曲重播：先打一小节预备拍，音乐从引擎 12s（谱面 0）起');
    // 越过 B（谱面 16s ⇔ 引擎 28s）：本轮第一次回到 A，打一小节预备拍。
    final mark2 = e.scheduleLog.length;
    e.engineTimeValue = const Duration(seconds: 30);
    p.onTick();
    final added = addedAts(e, mark2);
    expect(added.take(4).toList(), [30, 31, 32, 33].map((t) => closeTo(t, 1e-5)).toList(),
        reason: '整曲重播后第一次回 A 应打预备拍 added=$added');
    await p.stop();
  });

  test('循环间预备拍关闭：从 A 点起播 → 起播那一小节即"第一次"，之后回 A 不再打',
      () async {
    final (p, e, _) = metMake();
    p.countInOnLoops = false;
    p.loopA = 8;
    p.loopB = 16;
    expect(await p.play(barsIr(8), startAt: 8), isTrue);
    // 起播预备拍（4 声），音乐从 4s 起即 A 点。
    expect(sortedAts(e).length, 4);
    // 越过 B（谱面 16s ⇔ 引擎 12s）回到 A：不再打预备拍。
    final mark = e.scheduleLog.length;
    e.engineTimeValue = const Duration(seconds: 20);
    p.onTick();
    final added = addedAts(e, mark);
    expect(added, [20, 20, 21, 21, 22, 22].map((t) => closeTo(t, 1e-5)).toList(),
        reason: 'added=$added');
    await p.stop();
  });

  test('循环间预备拍开启（默认）：每次回到 A 都打一小节', () async {
    final (p, e, _) = metMake();
    p.loopA = 8;
    p.loopB = 16;
    expect(await p.play(barsIr(8)), isTrue);
    // 第一次回 A：预备拍。
    e.engineTimeValue = const Duration(seconds: 25);
    p.onTick();
    expect(addedAts(e, 4).length, 4, reason: '第一次回 A 有预备拍');
    // 第二次回 A（上一次预备后音乐从 29s 起，谱面 16s ⇔ 引擎 37s）。
    final mark = e.scheduleLog.length;
    e.engineTimeValue = const Duration(seconds: 45);
    p.onTick();
    final added = addedAts(e, mark);
    expect(added.length, 4, reason: '第二次回 A 仍有预备拍 added=$added');
    expect(added.first, closeTo(45, 1e-5), reason: 'added=$added');
    await p.stop();
  });

  test('AB 已设且从 B 点之后起播：直接按回到 A 起播，只有一组预备拍（无幽灵打点）',
      () async {
    final (p, e, _) = metMake();
    p.countInOnLoops = false;
    p.loopA = 8;
    p.loopB = 16;
    expect(await p.play(barsIr(8), startAt: 20), isTrue);
    // 起播点在 B 之后：播放一开始就会回到 A——只有"回到 A"这一组 4 声
    // 预备拍，音乐随后从 A 点起。此前起播预备拍会按被回跳改写过的零点
    // 再铺一遍，落进 A 之后的音乐中间（复核探针实锤的幽灵打点）。
    final ats = sortedAts(e);
    expect(ats.length, 4, reason: 'ats=$ats');
    expect(ats.last, closeTo(3, 1e-5), reason: 'ats=$ats');
    expect(p.positionSeconds.value, 8.0, reason: '预备中播放头停在 A 点');
    // 预备结束（4s）：谱面 8s 的音符与打点同刻开始。
    e.engineTimeValue = const Duration(milliseconds: 4100);
    p.onTick();
    expect(addedAts(e, 4).first, closeTo(4, 1e-5));
    // 这次起播就是开关关时的"第一次"：之后回到 A 不再打预备拍。
    final mark = e.scheduleLog.length;
    e.engineTimeValue = const Duration(seconds: 20); // 谱面 24s ≥ B
    p.onTick();
    final added = addedAts(e, mark);
    expect(added, [20, 20, 21, 21, 22, 22].map((t) => closeTo(t, 1e-5)).toList(),
        reason: 'added=$added');
    await p.stop();
  });

  test('播放中开启渐进提速：回到 A 点、按新速度打一小节预备拍，再从 A 循环',
      () async {
    // 12-03 用户需求：开启渐进 = "打点 → A 段循环提速"，而不是把速度降
    // 下来后从当前位置接着播。
    final (p, e, _) = metMake();
    p.countInOnLoops = false;
    p.loopA = 8;
    p.loopB = 16;
    expect(await p.play(barsIr(8)), isTrue);
    // 播到谱面 10s（循环段内）。
    e.engineTimeValue = const Duration(seconds: 14);
    p.onTick();
    expect(p.positionSeconds.value, closeTo(10, 1e-5));
    final mark = e.scheduleLog.length;
    p.progressiveOn = true;
    expect(p.rate, 0.75, reason: '原速开启 → 降到 0.75 起步');
    // 回到 A：预备中播放头停在 A 点。
    expect(p.positionSeconds.value, 8.0, reason: '应回到 A 点');
    // 预备拍 4 声，从开启时刻起、按新速度（间隔 1/0.75）。
    final added = addedAts(e, mark);
    expect(added.length, 4, reason: 'added=$added');
    expect(added[0], closeTo(14, 1e-5), reason: 'added=$added');
    expect(added[3], closeTo(14 + 3 / 0.75, 1e-5), reason: 'added=$added');
    // 预备结束后音乐从 A 点（谱面 8s）起：14 + 4/0.75 时刻打点与音符同刻。
    e.engineTimeValue =
        Duration(microseconds: ((14 + 4 / 0.75 - 0.5) * 1e6).round());
    p.onTick();
    final atA = addedAts(e, mark + added.length);
    expect(atA.where((t) => (t - (14 + 4 / 0.75)).abs() < 1e-5).length, 2,
        reason: 'A 点的打点与音符同刻排在预备之后 atA=$atA');
    await p.stop();
  });

  // —— 打点三态（2026-12-07）：关 / 仅视觉 / 声音+视觉 ——

  test('打点仅视觉：有预备拍节律、不出声、不加载打点音源；切到声音+视觉后开始响',
      () async {
    final (p, e, _) = metMake();
    p.tickMode = TickMode.visual;
    expect(await p.play(barsIr(8), startAt: 4), isTrue);
    // 预备拍期间播放头停在起播点（节律仍在），但没有任何打点入队。
    expect(p.positionSeconds.value, 4.0);
    expect(e.scheduleLog, isEmpty, reason: '仅视觉：预备拍不出声');
    expect(e.loadCount, 0, reason: '仅视觉不需要打点音源');
    // 推进到音乐入窗：只有音符（谱面 4/5/6s），没有打点。
    e.engineTimeValue = const Duration(milliseconds: 4500);
    p.onTick();
    expect(e.scheduleLog.length, 3, reason: 'only notes: ${e.scheduleLog}');
    // 播放中切到声音+视觉：补载音源，之后的拍开始响。
    await p.setTickMode(TickMode.full);
    expect(e.loadCount, 2, reason: '切到有声音的档位才加载打点音源');
    final mark = e.scheduleLog.length;
    e.engineTimeValue = const Duration(milliseconds: 5000);
    p.onTick();
    // 此刻谱面位置 1.0s、窗口到 3.0s：拍 1/2/3s（引擎 5/6/7s）入队，
    // 音符 0/1/2s 上一步已入队，音符 3s（引擎 7s）这一步入队。
    expect(addedAts(e, mark), [5.0, 6.0, 7.0, 7.0]);
    await p.stop();
  });

  test('打点播放中切到仅视觉：已排入的打点被切，之后只排音符', () async {
    final (p, e, _) = metMake();
    expect(await p.play(barsIr(8)), isTrue);
    expect(e.scheduleLog.length, 4, reason: '起播预备拍 4 声已排入');
    final stopBefore = e.stopCount;
    await p.setTickMode(TickMode.visual);
    expect(e.stopCount, greaterThan(stopBefore), reason: '已排入的预备拍被切');
    e.engineTimeValue = const Duration(milliseconds: 4100);
    p.onTick();
    // 窗口内只有音符（谱面 0/1/2s），没有打点。
    expect(e.scheduleLog.length, 4 + 3,
        reason: '仅视觉：不再排入打点 ${e.scheduleLog}');
    await p.stop();
  });

  test('打点播放中切到关：已排入的打点被切、灯排熄灭', () async {
    final (p, e, _) = metMake();
    expect(await p.play(barsIr(8)), isTrue);
    final stopBefore = e.stopCount;
    await p.setTickMode(TickMode.off);
    expect(e.stopCount, greaterThan(stopBefore));
    expect(p.tickBeat.value, -1, reason: '关：灯排熄灭');
    await p.stop();
  });

  test('打点播放中 仅视觉 → 声音+视觉：从当前位置起的拍立即恢复出声', () async {
    // 独立测试发现：不出声的档位下指针每帧快进到前瞻窗口沿；仅视觉
    // 切回有声音时若不把指针拉回当前位置，接下来约 2 秒的拍已被跳过。
    final (p, e, _) = metMake();
    expect(await p.play(barsIr(8)), isTrue); // 预备拍 4 声，音乐从引擎 4.0s 起
    e.engineTimeValue = const Duration(milliseconds: 4100);
    p.onTick();
    await p.setTickMode(TickMode.visual); // 已排入的打点被切
    e.engineTimeValue = const Duration(milliseconds: 4300);
    p.onTick(); // 仅视觉：窗口内（谱面 2.3s 前）的拍被跳过
    await p.setTickMode(TickMode.full);
    final mark = e.scheduleLog.length;
    e.engineTimeValue = const Duration(milliseconds: 4500);
    p.onTick(); // 谱面位置 0.5s，窗口到 2.5s：拍 1.0s、2.0s 入队
    expect(addedAts(e, mark), [5.0, 6.0], reason: '引擎时刻 = 4.0 + 谱面秒');
    await p.stop();
  });

  // —— 输出设备与引擎时钟（2026-12-09 用户实测"点击播放没响应"）——
  // 真引擎在最后一个声部结束后约 0.5s 自动停掉输出设备，引擎时钟随之
  // 冻结。这里验证播放器对设备的开关时序；真引擎下时钟确实推进见
  // sample_player_device_test。

  test('起播先启动输出设备、播放期间保持运行；暂停/停止恢复空闲自停',
      () async {
    final (p, e, _) = metMake();
    p.tickMode = TickMode.visual; // 起播瞬间没有任何声部可排的档位
    expect(await p.play(barsIr(2)), isTrue);
    expect(e.startDeviceCalls, 1, reason: '起播前显式启动设备');
    expect(e.keepAlive, isTrue, reason: '播放期间设备保持运行');
    p.pause();
    expect(e.keepAlive, isFalse, reason: '暂停：设备可空闲自停');
    p.resume();
    expect(e.keepAlive, isTrue, reason: '恢复：设备保持运行');
    await p.stop();
    expect(e.keepAlive, isFalse, reason: '停止：设备恢复空闲自停');
  });

  test('曲终：设备恢复空闲自停', () async {
    final (p, e, _) = metMake();
    expect(await p.play(barsIr(2)), isTrue); // 预备 4s + 谱面 8s + 尾音 1.2s
    e.engineTimeValue = const Duration(seconds: 14);
    p.onTick();
    expect(p.playing, isFalse);
    expect(e.keepAlive, isFalse, reason: '曲终后设备不应一直运行');
  });

  test('输出设备启动失败：play 抛出，不停在假播放态', () async {
    final (p, e, _) = metMake();
    e.failStartDevice = true;
    await expectLater(
        p.play(barsIr(2)), throwsA(isA<OutputDeviceStartFailure>()));
    expect(p.playing, isFalse);
    expect(e.scheduleCount, 0, reason: '时间轴未启动：没有任何声部入队');
    expect(e.keepAlive, isFalse);
  });

  test('启动设备期间被 stop（页面关闭）：play 返回 false，不排声部，设备不保持运行',
      () async {
    final (p, e, _) = metMake();
    e.startDeviceGate = Completer<void>();
    final pending = p.play(barsIr(2));
    // 等起播走到"正在等设备启动"这一步，再停掉播放器。
    while (e.startDeviceCalls == 0) {
      await Future<void>.delayed(Duration.zero);
    }
    await p.stop();
    e.startDeviceGate!.complete();
    expect(await pending, isFalse, reason: '中止起播以 false 返回（页面据此不降级）');
    expect(p.playing, isFalse);
    expect(e.scheduleCount, 0, reason: '中止后不排任何声部');
    expect(e.keepAlive, isFalse, reason: '中止后不保持设备运行');
  });

  // —— 曲谱播放音量（2026-12-07）：音符与打点都按总音量出声 ——

  test('曲谱播放音量：打点与音符入队时乘以总音量；播放中调整立即改写已排声部',
      () async {
    final (p, e, _) = metMake();
    p.volume = 0.5;
    expect(await p.play(barsIr(8)), isTrue);
    // 起播预备拍 4 声：原始音量 1.0 × 0.5。
    expect(e.scheduleVolumes, [0.5, 0.5, 0.5, 0.5]);
    // 入窗的音符与打点同样乘以总音量。
    e.engineTimeValue = const Duration(milliseconds: 4100);
    p.onTick();
    expect(e.scheduleVolumes.length, greaterThan(4));
    expect(e.scheduleVolumes.skip(4), everyElement(0.5));
    final scheduledBefore = e.scheduleVolumes.length;
    // 播放中调到 0.8：已在响/已排队的声部立即跟随（原始音量 × 0.8）。
    p.volume = 0.8;
    expect(e.lastVoiceVolume.values, isNotEmpty,
        reason: '播放中调音量应改写已在响的声部');
    expect(e.lastVoiceVolume.values.last, closeTo(0.8, 1e-9));
    // 之后再入队的声部按新音量（谱面 3s 的音符与打点入窗）。
    e.engineTimeValue = const Duration(milliseconds: 5500);
    p.onTick();
    expect(e.scheduleVolumes.length, greaterThan(scheduledBefore),
        reason: '应有新的声部入队');
    expect(e.scheduleVolumes.skip(scheduledBefore), everyElement(0.8));
    // 越界值被限制在 0–1。
    p.volume = 2.0;
    expect(p.volume, 1.0);
    p.volume = -1;
    expect(p.volume, 0.0);
    await p.stop();
  });

  test('扫弦/琶音的弦序 = 谱面箭头的走向：箭头朝上（向下扫弦）6 弦先响，朝下反之',
      () async {
    // 2026-12-07 自查定案：IR 的 brush/arpeggio 'up'|'down' 表示六线谱上
    // 箭头的朝向（高音弦在上方）——'up' = 从 6 弦扫向 1 弦。此前扫弦按
    // 动作名称理解（'down' → 6 弦先响），与显示口径相反：所有曲谱的
    // 扫弦都被反向播放。
    ScoreIr strum(String? brush, String? arpeggio) => ScoreIr(
        version: 1,
        title: 't',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            MeasureIr(index: 0, confidence: 1, failed: false, notes: [
              for (final s in [4, 5, 6])
                NoteIr(
                    beat: 0,
                    duration: 1,
                    string: s,
                    fret: 0,
                    technique: null,
                    confidence: null,
                    brush: brush,
                    arpeggio: arpeggio),
            ]),
          ]),
        ]);
    // 按调度时刻排序 = 实际发声的弦序（引擎按弦号区分采样并记录每次
    // 调度的时刻与弦号）。
    for (final (brush, arp, want) in [
      ('up', null, [6, 5, 4]),
      ('down', null, [4, 5, 6]),
      (null, 'up', [6, 5, 4]),
      (null, 'down', [4, 5, 6]),
    ]) {
      final engine = _StringEngine();
      final bank = SteelSampleBank(engine,
          assetLoader: (_) async => ByteData(4));
      final p = SampleScorePlayer(engine, bank)..tickMode = TickMode.off;
      expect(await p.play(strum(brush, arp)), isTrue);
      final sounding = [...engine.scheduled]
        ..sort((a, b) => a.$1.compareTo(b.$1));
      expect([for (final x in sounding) x.$2], want,
          reason: 'brush=$brush arpeggio=$arp 的发声弦序 sounding=$sounding');
      await p.stop();
    }
  });
}

// —— 播放打点 / count-in（2026-12-01 跟练；用户实测"第一小节被跳过"
// 的守卫测试）——

/// 记录 loadOgg 键名的假引擎（死音打板采样接线断言用：键标识采样——
/// 拨弦采样 = bank 文件名 Mrg12-…，打板采样 = perc_dead_slap）。
class _KeyEngine extends FakeEngine {
  final oggKeys = <String>[];

  @override
  Future<AudioSource> loadOgg(String key, Uint8List bytes) {
    oggKeys.add(key);
    return super.loadOgg(key, bytes);
  }
}

/// 按弦号区分采样、并记录每次调度（时刻 + 弦号）的假引擎：扫弦/琶音
/// 测试据此还原"实际发声的弦序"（按时刻排序）。采样文件名含弦号（如
/// …-6E40-… = 6 弦）。
class _StringEngine extends FakeEngine {
  final _hashToString = <int, int>{};
  final scheduled = <(Duration at, int string)>[];

  @override
  Future<AudioSource> loadOgg(String key, Uint8List bytes) {
    final s = int.parse(RegExp(r'-(\d)[A-G]').firstMatch(key)!.group(1)!);
    // ignore: invalid_use_of_internal_member
    final src = AudioSource(SoundHash(_hashToString.length + 1));
    _hashToString[src.soundHash.hash] = s;
    return Future.value(src);
  }

  @override
  SoundHandle scheduleAt(AudioSource src,
      {required Duration atTime,
      double scale = 1,
      Duration? duration,
      double volume = 1}) {
    scheduled.add((atTime, _hashToString[src.soundHash.hash] ?? -1));
    return super.scheduleAt(src,
        atTime: atTime, scale: scale, duration: duration, volume: volume);
  }
}
