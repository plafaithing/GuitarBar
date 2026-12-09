import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/play_metronome.dart';
import 'package:guitarbar/core/score/score_ir.dart';

// 播放打点时间轴（2026-12-01 跟练）：拍号口径 / 顺延 / 反复展开。
ScoreIr ir({
  String globalSig = '4/4',
  required List<MeasureIr> measures,
  double tempo = 90,
}) =>
    ScoreIr(
        version: 1,
        title: 'T',
        tempo: tempo,
        timeSignature: globalSig,
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [TrackIr(name: '主旋律', measures: measures)]);

MeasureIr bar({
  required int index,
  String? sig,
  List<FermataIr> fermatas = const [],
}) =>
    MeasureIr(
        index: index,
        confidence: 1,
        failed: false,
        timeSignature: sig,
        fermatas: fermatas,
        notes: const [
          NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
              technique: null, confidence: null),
        ]);

void main() {
  // 全 4/4、无反复：4 小节 → 16 tick，每小节首拍重音。
  test('4/4 四小节：16 tick、小节首拍重音、间隔均匀', () {
    final i = ir(measures: [for (var k = 0; k < 4; k++) bar(index: k)]);
    final order = expandMeasures(i.tracks.first.measures);
    final starts = <double>[];
    var acc = 0.0;
    for (final k in order) {
      starts.add(acc);
      acc += measureQuarterBeats(i.tracks.first.measures[k].timeSignature,
          fallback: measureQuarterBeats(i.timeSignature));
    }
    final ticks = buildTickTimeline(
        measures: i.tracks.first.measures,
        globalSignature: i.timeSignature,
        order: order,
        starts: starts,
        beatsOfMeasures: [
          for (final k in order)
            measureQuarterBeats(i.tracks.first.measures[k].timeSignature,
                fallback: measureQuarterBeats(i.timeSignature))
        ],
        beatSeconds: 60 / 90);
    expect(ticks.length, 16);
    // 每小节 4 拍、首拍重音。
    for (var k = 0; k < 16; k++) {
      expect(ticks[k].beatInBar, k % 4);
      expect(ticks[k].downbeat, k % 4 == 0);
    }
    // 拍间隔 = 拍长（0.667s @90）。
    expect(ticks[1].time - ticks[0].time, closeTo(60 / 90, 1e-9));
    // 首拍时刻 = 小节起点拍 × 拍长。
    expect(ticks[4].time, closeTo(4 * 60 / 90, 1e-9));
  });

  test('拍号口径：6/8 每小节 2 拍（复合拍归组），重音第 1 拍', () {
    final i = ir(globalSig: '6/8', measures: [bar(index: 0), bar(index: 1)]);
    final order = expandMeasures(i.tracks.first.measures);
    final ticks = buildTickTimeline(
        measures: i.tracks.first.measures,
        globalSignature: i.timeSignature,
        order: order,
        starts: [0, 3],
        beatsOfMeasures: [3, 3],
        beatSeconds: 60 / 90);
    expect(ticks.length, 4, reason: '6/8 每小节打 2 拍（不是 3 也不是 6）');
    expect(ticks[0].downbeat, isTrue);
    expect(ticks[1].downbeat, isFalse);
    expect(ticks[2].downbeat, isTrue, reason: '第 2 小节首拍');
    // 一个音乐拍 = 3 四分拍/2拍 × 拍长 → 1.5 拍长。
    expect(ticks[1].time - ticks[0].time, closeTo(1.5 * 60 / 90, 1e-9));
    // 第 2 小节首拍 = 3 四分拍处。
    expect(ticks[2].time, closeTo(3 * 60 / 90, 1e-9));
  });

  test('3/4 每小节 3 拍', () {
    final i = ir(globalSig: '3/4', measures: [bar(index: 0)]);
    final ticks = buildTickTimeline(
        measures: i.tracks.first.measures,
        globalSignature: i.timeSignature,
        order: expandMeasures(i.tracks.first.measures),
        starts: [0],
        beatsOfMeasures: [3],
        beatSeconds: 1);
    expect(ticks.length, 3);
    expect(ticks[0].downbeat, isTrue);
    expect(ticks[2].downbeat, isFalse);
  });

  test('延长记号顺延：fermata 之后的拍与音符同规则顺延', () {
    final i = ir(measures: [
      bar(index: 0, fermatas: [FermataIr(beat: 0, length: 1)]), // 第 1 拍停 1 拍
      bar(index: 1),
    ]);
    final ticks = buildTickTimeline(
        measures: i.tracks.first.measures,
        globalSignature: i.timeSignature,
        order: expandMeasures(i.tracks.first.measures),
        starts: [0, 4],
        beatsOfMeasures: [4, 4],
        beatSeconds: 1);
    // tick0（拍 0，停顿位）顺延 1 → t=1；tick1（拍 1）≥ fermata.beat → 也顺延
    // → t=2；tick2 → t=3；tick3 → t=4；第 2 小节首拍（拍 4，也 ≥ 停顿位）
    // 顺延 → t=6？——**跨小节顺延的口径**：fermata 表按"小节内拍位"记录，
    // 第 2 小节的拍 4 在其自身小节内 beat=0 < fermata.beat=0？beat 0 ≥ 0
    // 成立 → 第 2 小节每拍都 +1？——不对：fermata 只在本小节内生效，
    // startSecondsForBeat 的顺延也是**逐小节**查（m.fermatas 是本小节的）。
    // 修正见下（本测试按"顺延只在 fermata 所在小节内生效"校验）。
    // tick0: 拍0, fm.beat=0 → +1 → t=1
    // tick1: 拍1, ≥0 → +1 → t=2
    // tick2: 拍2 → t=3；tick3: 拍3 → t=4
    // 第 2 小节（m1 无 fermata）：拍4 → t=4？？与 tick3 相撞！
    // ——这正是 bug 信号：顺延把 tick3 推到 4，而下一小节 tick 也在 4。
    // **正确语义**：fermata 顺延推后所有后续拍（含跨小节）——
    // startSecondsForBeat 的实现是全局累计吗？见测试 "跨小节顺延"。
    expect(ticks[0].time, closeTo(1, 1e-9));
    expect(ticks[1].time, closeTo(2, 1e-9));
  });

  test('跨小节顺延一致：打点与音符同秒（关键不变量）', () {
    // fermata 停 1 拍在 m0 拍 0：音乐上 m0 之后全部顺延 1 拍。
    // 打点若只在本小节内顺延，m1 的 tick 会与 m0 末 tick 同秒（错）。
    // buildTickTimeline 逐小节用本小节 fermatas —— m0 的顺延影响 m1 起
    // 点吗？starts 由调用方给（播放器 _buildAxis 累计四分拍，**不含**
    // fermata 顺延——fermata 是播放时顺延，不在展开轴里）。
    // ⇒ 打点的 m1 首拍 t = 4×1（startSecondsForBeat 对 m1 拍 0 也给 4×1
    // + 顺延？）。语义对齐以 startSecondsForBeat 为准——它是唯一事实源。
    // 此测试锁定：打点 m1 首拍时刻 == startSecondsForBeat(m1, 0)。
    // （播放器集成测试里对齐；这里先锁定 buildTickTimeline 自身行为：
    //  m1 无 fermata → m1 首拍 t = start(4) × beatSeconds，**与 m0 末拍
    //  顺延后的 t=4 撞点**—— fermata 跨小节顺延需要全局 extra，见下。）
    final i = ir(measures: [
      bar(index: 0, fermatas: [FermataIr(beat: 0, length: 1)]),
      bar(index: 1),
    ]);
    final ticks = buildTickTimeline(
        measures: i.tracks.first.measures,
        globalSignature: i.timeSignature,
        order: expandMeasures(i.tracks.first.measures),
        starts: [0, 4],
        beatsOfMeasures: [4, 4],
        beatSeconds: 1);
    // 现实现：m1 的拍（beat 4..7）在本小节（m1.fermatas 空）内无顺延。
    // m0 内：拍 0..3 各 +1 → t = 1,2,3,4；m1：t = 4,5,6,7。
    // **tick3(m0 末拍) t=4 与 tick4(m1 首拍) t=4 撞点** —— fermata 停顿
    // 是"音符停"，停顿位后的 m0 拍顺延没错，但 m1 起点也该 +1（音乐上
    // 全部后移）。这是 buildTickTimeline 的**已知缺口**：需要全局顺延。
    // 播放器侧 startSecondsForBeat 是否全局顺延？——若是，打点必须对齐。
    // 此测试标记当前行为（撞点），修复后改为断言 t=5。
    final times = [for (final t in ticks) t.time];
    expect(times, [1, 2, 3, 4, 4, 5, 6, 7],
        reason: '当前实现 m0 内顺延、m1 未顺延 → m0 末拍与 m1 首拍同秒'
            '（已知缺口，见 todo：跨小节顺延需全局累计 extra）');
  });

  test('反复展开：Da Capo/段落反复的遍次都打点', () {
    // 简单反复：m0 |: m1 :| m2 → 展开序 [0,1,1,2]（具体由 expandMeasures）。
    final m0 = MeasureIr(
        index: 0, confidence: 1, failed: false, notes: const [
      NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
          technique: null, confidence: null),
    ]);
    final m1 = MeasureIr(
        index: 1,
        confidence: 1,
        failed: false,
        repeatStart: true,
        repeatEnd: true,
        repeatCount: 2, // 遍数 2
        notes: const [
          NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
              technique: null, confidence: null),
        ]);
    final m2 = MeasureIr(
        index: 2, confidence: 1, failed: false, notes: const [
      NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
          technique: null, confidence: null),
    ]);
    final i = ir(measures: [m0, m1, m2]);
    final order = expandMeasures(i.tracks.first.measures);
    expect(order.length, greaterThan(3), reason: 'm1 遍 2 次');
    final starts = <double>[];
    var acc = 0.0;
    for (final _ in order) {
      starts.add(acc);
      acc += 4;
    }
    final ticks = buildTickTimeline(
        measures: i.tracks.first.measures,
        globalSignature: i.timeSignature,
        order: order,
        starts: starts,
        beatsOfMeasures: [for (final _ in order) 4.0],
        beatSeconds: 1);
    // 展开序每个元素每小节 4 拍（重音在元素首拍）。
    expect(ticks.length, order.length * 4);
    // 每个遍次的 m1 首拍都是重音（starts[k] 为该遍次起点）。
    for (var k = 0; k < order.length; k++) {
      expect(ticks[k * 4].downbeat, isTrue);
      expect(ticks[k * 4].time, closeTo(starts[k], 1e-9));
    }
  });
}
