import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_player.dart';
import 'package:guitarbar/audio/score_player.dart' show ScorePlayback;
import 'package:guitarbar/core/score/score_ir.dart';

import 'score_player_test.dart' show FakeEngine;

/// 实时采样播放器：FakeEngine + 假 assetLoader（不触 soloud/assets），
/// onTick 直测（Timer 周期在测试里难控，先例见 score_player_test）。
void main() {
  NoteIr n(double beat, int string, int fret, {String? technique}) =>
      NoteIr(
          beat: beat,
          duration: 1,
          string: string,
          fret: fret,
          technique: technique);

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

  (SampleScorePlayer, FakeEngine, SteelSampleBank) make(
      {Future<ByteData> Function(String)? loader, void Function()? onEnded}) {
    final engine = FakeEngine();
    final bank = SteelSampleBank(engine,
        assetLoader: loader ?? ((_) async => ByteData(4)));
    final player = SampleScorePlayer(engine, bank, onEnded: onEnded)
      ..metronomeOn = false; // 本测试聚焦音符调度；count-in/打点另测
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

  test('闷音 x：scheduleAt 带 0.3s 截短（与 KS 路径同款）', () async {
    final (player, engine, _) = make();
    await player.play(buildIr([n(0, 6, 0, technique: 'x')]));
    expect(engine.lastDuration, const Duration(milliseconds: 300));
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
      ..metronomeOn = false; // 本测试聚焦音符调度；count-in/打点另测
    final playFuture = player.play(fourNotes());
    // 让 play 走到预载挂起点（gen 已捕获、等 gate 放行）。
    await pumpEventQueue();
    await player.stop(); // 预载挂起中停止 → 代际递增
    gate.complete();
    expect(await playFuture, isFalse);
    expect(player.playing, isFalse);
    expect(engine.scheduleCount, 0);
  });

  test('变速轴一致（2026-11-11；12-02 位置轴改谱面秒）：scale × rate + 音乐位置连续 + 不误判曲终',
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
    expect(engine.lastScale, closeTo(2.0, 1e-9));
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
    p.metronomeOn = false; // 隔离预备拍：只看位置与出声的关系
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
    p.metronomeOn = false; // 隔离 count-in，只看音符轴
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
    await p.setMetronomeOn(false);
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
    p.metronomeOn = false;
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

}

// —— 播放打点 / count-in（2026-12-01 跟练；用户实测"第一小节被跳过"
// 的守卫测试）——
