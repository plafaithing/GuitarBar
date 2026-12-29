// 窄宽保 3 小节（2026-12-28 规格 tab_narrow_3bar_layout_spec.md）：
// ① 泛音括号分体瘦身（全端通用，品数数字不缩）；② maxWidth <= 900 紧凑
// 排布（宽比上限放宽、舒适余量 2.0，不混淆底线不动）；③ maxWidth <= 760
// 字号 13px（2026-12-29 规格 2.4）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/score_ir.dart';
import 'package:guitarbar/ui/scores/tab_layout.dart';

import 'font_setup.dart';
import 'overlap_probe_lib.dart' show parseScore;

NoteIr h(double beat, int string, {double duration = 0.5, int fret = 12}) =>
    NoteIr(
        beat: beat,
        duration: duration,
        string: string,
        fret: fret,
        technique: 'H');

NoteIr n(double beat, int string, int fret, {double duration = 0.5}) =>
    NoteIr(beat: beat, duration: duration, string: string, fret: fret);

MeasureIr m(int i, List<NoteIr> notes) =>
    MeasureIr(index: i, confidence: 0, failed: false, notes: notes);

ScoreIr scoreOf(List<MeasureIr> measures) => ScoreIr(
      version: 1,
      title: 'T',
      tempo: 90,
      timeSignature: '4/4',
      tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
      capo: 0,
      tracks: [TrackIr(name: 'T', measures: measures)],
    );

/// 与 Like A Star 前 10 小节同结构：稀疏 3 音 + 泛音密集交替。
ScoreIr lsaLike() {
  final denseA = [
    h(0.0, 2, duration: 0.125),
    n(0.125, 2, 2),
    n(0.125, 6, 0),
    h(0.625, 4),
    h(1.125, 2),
    h(1.625, 3),
    h(2.125, 4, fret: 4),
    n(2.125, 6, 2),
    h(2.625, 3),
    h(3.125, 1),
    h(3.625, 3),
    n(3.625, 6, 4),
  ];
  final denseB = [
    h(0.0, 4, duration: 0.125),
    n(0.125, 4, 2),
    n(0.125, 6, 0),
    n(0.625, 5, 12),
    h(1.125, 2, duration: 0.125),
    n(1.25, 2, 2),
    h(1.75, 4),
    h(2.25, 2),
    n(2.25, 6, 2),
    h(2.75, 4),
    h(3.25, 3),
    h(3.75, 3),
  ];
  return ScoreIr(
    version: 1,
    title: 'T',
    tempo: 90,
    timeSignature: '4/4',
    tuning: const ['C2', 'G2', 'D3', 'G3', 'A3', 'D4'],
    capo: 0,
    tracks: [
      TrackIr(name: 'T', measures: [
        m(0, [h(2.5, 4), h(3.0, 3), h(3.5, 2)]),
        m(1, denseA),
        m(2, [
          h(0.5, 5, fret: 4),
          h(1.0, 4, fret: 4),
          h(1.5, 3, duration: 1.0),
          h(2.5, 4),
          h(3.0, 3),
          h(3.5, 2),
        ]),
        m(3, denseA),
        m(4, [
          h(0.5, 5, fret: 4),
          h(1.0, 4, fret: 4),
          h(1.5, 3, duration: 1.0),
          h(2.5, 4),
          h(3.5, 2),
        ]),
        m(5, [
          h(0.0, 1, fret: 2),
          n(0.0, 6, 0),
          h(0.5, 3),
          h(1.0, 1),
          h(1.5, 4),
          h(2.0, 2),
          n(2.0, 6, 2),
          h(2.5, 3),
          h(3.0, 4, fret: 4),
          h(3.5, 3),
          n(3.5, 6, 4),
        ]),
        m(6, [
          h(0.5, 4),
          h(1.0, 3),
          h(1.5, 1),
          h(2.0, 2, duration: 0.125),
          n(2.125, 2, 2),
          n(2.125, 5, 0),
          h(2.625, 4),
          h(3.125, 2),
          h(3.625, 3),
        ]),
        m(7, denseB),
        m(8, [
          n(0.0, 5, 0),
          n(0.5, 4, 0),
          n(1.0, 3, 0),
          n(1.5, 1, 0),
          n(1.5, 2, 0),
          h(2.5, 4),
          h(3.0, 3),
          h(3.5, 2),
        ]),
        m(9, denseB),
      ]),
    ],
  );
}

void main() {
  setUpAll(loadScoreFonts);

  test('泛音括号分体：括号 0.78 倍字号半粗字重，品数数字不缩', () {
    const base = TextStyle(fontSize: 14, fontWeight: FontWeight.w600);
    final span = TabLayout.tabTextSpan(h(0, 1, fret: 12), base) as TextSpan;
    expect(span.children, hasLength(3));
    final left = span.children![0] as TextSpan;
    final mid = span.children![1] as TextSpan;
    final right = span.children![2] as TextSpan;
    expect(left.text, '‹');
    expect(right.text, '›');
    expect(left.style!.fontSize, closeTo(14 * 0.78, 1e-9));
    expect(left.style!.fontWeight, FontWeight.w600);
    expect(right.style!.fontSize, closeTo(14 * 0.78, 1e-9));
    expect(mid.text, '12');
    expect(mid.style!.fontSize, 14);
    expect(mid.style!.fontWeight, FontWeight.w600);
    // 墨宽比整串同字号窄（微软雅黑 14px 下 27.6 → 约 25.3）。
    expect(TabLayout.inkHalf(h(0, 1, fret: 12)) * 2,
        lessThan(TabLayout.textInkWidth('‹12›', 14)));
    // 非泛音：单段。
    final plain = TabLayout.tabTextSpan(n(0, 1, 3), base) as TextSpan;
    expect(plain.children, isNull);
    expect(plain.text, '3');
    // 带泛音的幽灵音：标签是 `(N)`，不拆段（按 technique 拆会错拆）。
    final ghost = NoteIr(
        beat: 0,
        duration: 0.5,
        string: 1,
        fret: 5,
        technique: 'H',
        ghost: true);
    final ghostSpan = TabLayout.tabTextSpan(ghost, base) as TextSpan;
    expect(ghostSpan.children, isNull);
    expect(ghostSpan.text, '(5)');
    // 带锚点的泛音延续音：标签是裸数字，不拆段（一位数按 technique 拆会越界）。
    final tied = NoteIr(
        beat: 1,
        duration: 0.5,
        string: 1,
        fret: 5,
        technique: 'H',
        tieEnd: true,
        vibrato: true);
    expect(TabLayout.tabLabel(tied), '5');
    final tiedSpan = TabLayout.tabTextSpan(tied, base) as TextSpan;
    expect(tiedSpan.children, isNull);
    expect(tiedSpan.text, '5');
    // 同一标签的墨宽与绘制同源：幽灵音与普通幽灵音同宽。
    final plainGhost = NoteIr(
        beat: 0, duration: 0.5, string: 1, fret: 5, ghost: true);
    expect(TabLayout.inkHalf(ghost), TabLayout.inkHalf(plainGhost));
  });

  test('紧凑判定：maxWidth <= 900（与全局宽窄断点一致）', () {
    expect(TabLayout.isCompact(900), isTrue);
    expect(TabLayout.isCompact(725), isTrue);
    expect(TabLayout.isCompact(900.5), isFalse);
    expect(TabLayout.isCompact(920), isFalse);
  });

  test('紧凑口径只收舒适余量：不混淆底线（最小宽）不变', () {
    // 相邻两列都是 `‹12›`、相隔 1/4 拍：最小宽按 nearColNeed 算，紧凑口径
    // 的舒适宽按 2.0 余量算——底线不随紧凑口径变化。
    final a = h(0, 2, duration: 0.25);
    final b = h(0.25, 3, duration: 0.25);
    final l = TabLayout(scoreOf([
      m(0, [a, b, n(3.5, 1, 0)]),
    ]));
    expect(
        l.minInfoForTest(0).min,
        closeTo(
            TabLayout.nearColNeed(a, b) / 0.25 * 4 + TabLayout.notePad * 2,
            1e-6));
    expect(
        l.comfyWidthForTest(0, compact: true),
        closeTo(
            (TabLayout.comfortNeed(a, b,
                        margin: TabLayout.comfortMarginCompact) -
                    TabLayout.comfortTolerance) /
                    0.25 *
                    4 +
                TabLayout.notePad * 2,
            1e-6));
    expect(l.comfyWidthForTest(0, compact: true),
        lessThan(l.comfyWidthForTest(0)));
  });

  test('紧凑口径放宽宽比上限：2.5~3.0 之间的行紧凑下可取、桌面口径拒行', () {
    // 宽比阈值：两小节宽 290 / 100（比 2.9）——桌面口径（上限 2.5）判
    // 'ratio'，紧凑口径（上限 3.0）放行；3.1 两者都拒。
    final l = TabLayout(scoreOf([
      m(0, [n(0, 1, 0, duration: 4)]),
      m(1, [n(0, 1, 0, duration: 4)]),
    ]));
    expect(l.rowOverfullWhy([0, 1], [290, 100], compact: false), 'ratio');
    expect(l.rowOverfullWhy([0, 1], [290, 100], compact: true), isNull);
    expect(l.rowOverfullWhy([0, 1], [310, 100], compact: true), 'ratio');
    // 分配层峰值钳制：密集小节（8 列两位数）配稀疏小节（1 个音），行宽
    // 充裕时桌面口径峰值不超过谷值的 2.4 倍、紧凑口径不超过 2.9 倍。
    final mixed = TabLayout(scoreOf([
      m(0, [
        for (var k = 0; k < 8; k++)
          n(k * 0.5, k.isEven ? 2 : 3, 12, duration: 0.5),
      ]),
      m(1, [n(0, 1, 0, duration: 4)]),
    ]));
    final desk = mixed.rowWidthsForTest([0, 1], 632, compact: false);
    final compact = mixed.rowWidthsForTest([0, 1], 632, compact: true);
    expect(desk[0] / desk[1], lessThanOrEqualTo(2.4 + 1e-9));
    expect(compact[0] / compact[1], lessThanOrEqualTo(2.9 + 1e-9));
    expect(compact[0] / compact[1], greaterThan(desk[0] / desk[1]));
  });

  test('LSA 同结构：890 宽（13 寸竖屏 1.15x）主体段 3 小节一行，零叠字违例', () {
    final l = TabLayout(lsaLike());
    expect(l.rowsFor(890).map((r) => r.length), [3, 3, 3, 1]);
    expect(l.hasOverfullMeasure(890), isFalse);
  });

  test('LSA 同结构：1038 / 1200 宽行划分与改动前一致', () {
    // 改动前实测（同一夹具、微软雅黑）：1038 → [3,3,3,1]，1200 → [4,4,2]。
    final l = TabLayout(lsaLike());
    expect(l.rowsFor(1038).map((r) => r.length), [3, 3, 3, 1]);
    expect(l.rowsFor(1200).map((r) => r.length), [4, 4, 2]);
    expect(l.hasOverfullMeasure(1038), isFalse);
    expect(l.hasOverfullMeasure(1200), isFalse);
  });

  test('超窄等效宽字号：maxWidth <= 760 用 13px，否则 14px；13px 排版更窄', () {
    expect(TabLayout.fontSizeFor(760), 13.0);
    expect(TabLayout.fontSizeFor(725), 13.0);
    expect(TabLayout.fontSizeFor(760.5), 14.0);
    final small = TabLayout(lsaLike(), fontSize: TabLayout.fontSizeFor(725));
    final normal = TabLayout(lsaLike());
    expect(small.fontSize, 13.0);
    expect(small.graceFontSize, closeTo(13.0 * 10 / 14, 1e-9));
    final harm = h(0, 1, fret: 12);
    expect(small.inkHalfOf(harm), lessThan(normal.inkHalfOf(harm)));
    expect(small.comfyWidthForTest(0, compact: true),
        lessThan(normal.comfyWidthForTest(0, compact: true)));
    // 14px 静态基准与默认实例一致。
    expect(TabLayout.inkHalf(harm), normal.inkHalfOf(harm));
  });

  test('LSA 同结构：725 宽（11 寸竖屏 1.15x）13px 字号，前两行 3 小节一行，零叠字违例', () {
    // 规格 2.4：maxWidth <= 760 用 13px 字号（可用宽 693px）。14px 时这里
    // 放不下（带"拍首泛音 + 同弦紧邻音"的小节光底线就要约 234px）。
    // 2026-12-29 方案 A（括号 0.78 倍半粗）后第 3 行三个小节需
    // 258.1 + 220.1 + 239.7 = 717.9px > 693px，物理放不下 → [3,3,2,2]。
    final l = TabLayout(lsaLike(), fontSize: TabLayout.fontSizeFor(725));
    expect(l.rowsFor(725).map((r) => r.length), [3, 3, 2, 2]);
    expect(l.hasOverfullMeasure(725), isFalse);
  });

  test('边界行保底分配：725 宽第 4–6 小节所需宽度放得下就判舒适', () {
    // 旧的"逐个抬高 + 余量按权重分"在边界上把邻小节挤成偏挤而放弃（这行
    // 判偏挤 → 折成 2 小节）。保底分配下 284.2 + 188.0 + 220.1 = 692.3px
    // ≤ 693px，三个小节都达到舒适标准。
    final l = TabLayout(lsaLike(), fontSize: TabLayout.fontSizeFor(725));
    final sol = l.solveRowForTest([3, 4, 5], 725);
    expect(sol.why, isNull);
    expect(sol.comfort, isTrue);
    expect(l.flowCheckForTest([3, 4, 5], sol.widths, compact: true).tight,
        isEmpty);
  });

  test('边界行保底分配：首轮就试保底分配（偏挤小节的所需宽度已在保底内）', () {
    // 行首小节首音在第 0 拍（保底含贴线占宽），偏挤的那一对在后面、所需
    // 宽度 220.1 低于保底宽度 226.9：只在"所需宽度高于保底"时才试分配的
    // 话这行永远不会被试到；旧的逐个抬高又把邻小节挤成偏挤，仍判偏挤而折行。
    final ms = lsaLike().tracks.first.measures;
    final l = TabLayout(scoreOf([
      m(0, [h(0, 1), h(2.0, 3), h(2.5, 4), h(3.5, 5)]),
      m(1, ms[4].notes),
      m(2, ms[2].notes),
    ]), fontSize: TabLayout.fontSizeFor(671));
    final sol = l.solveRowForTest([0, 1, 2], 671);
    expect(sol.why, isNull);
    expect(sol.comfort, isTrue);
    expect(l.rowsFor(671).map((r) => r.length), [3]);
  });

  test('真实 LSA（应用曲库，存在时）：890 宽开篇段 3 小节一行；725 宽第 3 行物理放不下', () {
    // 开篇"稀疏 + 泛音密集交替"段：890 宽稳定 3 小节一行；725 宽在 0.78 倍
    // 半粗括号下第 3 行需 717.9px > 693px，物理放不下（3 小节行 11 → 9，
    // 总行数 44 → 45）。后面连续 16 分和弦的密集段按规则仍 2 小节一行。
    final f = File(
        r'D:\workplace\code\GuitarBar\build\windows\x64\runner\Release\data\scores\102\source.gpx');
    if (!f.existsSync()) {
      markTestSkipped('应用曲库里没有 LSA');
      return;
    }
    final ir = parseScore(f.readAsBytesSync(), f.path)!;
    final first5 = <double, List<int>>{
      725.0: [3, 3, 2, 3, 3],
      890.0: [3, 3, 3, 3, 3],
    };
    for (final e in first5.entries) {
      final l = TabLayout(ir, fontSize: TabLayout.fontSizeFor(e.key));
      expect(l.rowsFor(e.key).take(5).map((r) => r.length), e.value,
          reason: 'w=${e.key}');
      expect(l.hasOverfullMeasure(e.key), isFalse);
    }
  });
}
