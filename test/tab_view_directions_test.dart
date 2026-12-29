// 谱面跳转记号的绘制（2026-12-07，制谱基准 画法对照）：文字写法、符号、
// 落位、放不下不画、与结尾括号和点弦 T 的避让、不产生墨重叠。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:guitarbar/core/score/score_ir.dart';
import 'package:guitarbar/ui/scores/tab_layout.dart';
import 'package:guitarbar/ui/scores/tab_view.dart';
import 'package:guitarbar/ui/theme.dart';

import 'font_setup.dart';
import 'overlap_probe_lib.dart';

const _note = NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
    technique: null, confidence: null);
const _tapNote = NoteIr(beat: 0, duration: 1, string: 3, fret: 5,
    technique: null, confidence: null, tap: true);

ScoreIr irOf(List<MeasureIr> measures) => ScoreIr(
      version: 1,
      title: 'T',
      tempo: 90,
      timeSignature: '4/4',
      tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
      capo: 0,
      tracks: [TrackIr(name: '主旋律', measures: measures)],
    );

MeasureIr bar(int index,
        {List<String> dirs = const [],
        List<int> endings = const [],
        bool repeatEnd = false,
        bool repeatStart = false,
        String? sig,
        List<NoteIr> notes = const [_note]}) =>
    MeasureIr(
        index: index,
        confidence: 1,
        failed: false,
        notes: notes,
        directions: dirs,
        endings: endings,
        repeatEnd: repeatEnd,
        repeatStart: repeatStart,
        timeSignature: sig);

/// 渲染整张谱，返回布局（行、小节 x 由此查）。
Future<TabLayout> pump(WidgetTester tester, ScoreIr ir,
    {double width = 1100}) async {
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  // 与生产同源：字号按宽度取（<= 760 用 13px）。
  final layout = TabLayout(ir, fontSize: TabLayout.fontSizeFor(width));
  final h = layout.sizeFor(width).height + 100;
  tester.view.physicalSize = Size(width, h);
  await tester.pumpWidget(MaterialApp(
    theme: GuitarBarTheme.light(),
    home: Scaffold(
      body: SizedBox(width: width, height: h, child: TabView(ir: ir)),
    ),
  ));
  await tester.pumpAndSettle();
  return layout;
}

List<TabPaintedText> painted(String text) => [
      for (final t in TabViewDebug.lastPaintedTexts)
        if (t.text == text) t
    ];

const _allTexts = [
  'Da Capo', // daCapo
  'D.C. al Coda', // daCapoAlCoda
  'D.C. al Double Coda', // daCapoAlDoubleCoda
  'D.C. al Fine', // daCapoAlFine
  'Dal Segno', // daSegno
  'D.S. al Coda', // daSegnoAlCoda
  'D.S. al Double Coda', // daSegnoAlDoubleCoda
  'D.S. al Fine', // daSegnoAlFine
  'Dal Segno Segno', // daSegnoSegno
  'D.S.S. al Coda', // daSegnoSegnoAlCoda
  'D.S.S. al Double Coda', // daSegnoSegnoAlDoubleCoda
  'D.S.S. al Fine', // daSegnoSegnoAlFine
  'Da Coda', // daCoda
  'Da Double Coda', // daDoubleCoda
  'fine', // fine
];
const _allTextDirections = [
  'daCapo', 'daCapoAlCoda', 'daCapoAlDoubleCoda', 'daCapoAlFine',
  'daSegno', 'daSegnoAlCoda', 'daSegnoAlDoubleCoda', 'daSegnoAlFine',
  'daSegnoSegno', 'daSegnoSegnoAlCoda', 'daSegnoSegnoAlDoubleCoda',
  'daSegnoSegnoAlFine', 'daCoda', 'daDoubleCoda', 'fine',
];

void main() {
  setUpAll(loadScoreFonts);

  testWidgets('文字写法照制谱基准：单独的指令写全称，带收束方式的用缩写，Fine 小写',
      (tester) async {
    const width = 1700.0;
    final layout = await pump(
        tester,
        irOf([
          for (var i = 0; i < _allTextDirections.length; i++)
            bar(i, dirs: [_allTextDirections[i]]),
        ]),
        width: width);
    // 谱面有最大排版宽度，小节位置按排版宽算；每行 5 小节，共 3 行。
    final w = TabLayout.effectiveWidth(width);
    final rows = layout.rowsFor(w);
    for (var i = 0; i < _allTexts.length; i++) {
      final hits = painted(_allTexts[i]);
      expect(hits, hasLength(1), reason: _allTexts[i]);
      final r = rows.indexWhere((row) => row.contains(i));
      // 普通小节：文字在弦线上方 45px 的一行，横向在本小节内居中。
      expect(hits.single.centerY, layout.stringY(1, r) - 45, reason: _allTexts[i]);
      final mx = layout.measureX(i, w);
      final mw = layout.measureWidthAt(i, w);
      if (_allTexts[i] == 'fine') {
        // fine 靠小节末端。
        expect(hits.single.centerX + hits.single.halfW, closeTo(mx + mw - 4, 1));
      } else {
        expect(hits.single.centerX, closeTo(mx + mw / 2, 1), reason: _allTexts[i]);
      }
    }
  });

  testWidgets('符号记号：Segno / Segno Segno / Coda / Double Coda 画成符号并登记墨盒',
      (tester) async {
    const signs = ['segno', 'segnoSegno', 'coda', 'doubleCoda'];
    final layout = await pump(
        tester, irOf([for (var i = 0; i < signs.length; i++) bar(i, dirs: [signs[i]])]),
        width: 1300);
    final rowTop = layout.stringY(1, 0);
    for (var i = 0; i < signs.length; i++) {
      final hits = painted(signs[i]);
      expect(hits, hasLength(1), reason: signs[i]);
      // 符号靠小节左端，中心在弦线上方 48.5px（比文字高，底部不压 T）。
      expect(hits.single.centerY, rowTop - 48.5, reason: signs[i]);
      expect(hits.single.centerX - hits.single.halfW,
          closeTo(layout.measureX(i, 1300) + 4, 0.01),
          reason: signs[i]);
      expect(hits.single.halfH, greaterThan(4.32), reason: '${signs[i]} 是符号，不是文字');
    }
  });

  testWidgets('同一小节既有符号又有指令：符号在左，文字在其余空间居中', (tester) async {
    await pump(tester, irOf([bar(0, dirs: ['coda', 'daCapoAlFine']), bar(1)]),
        width: 1100);
    final coda = painted('coda').single;
    final text = painted('D.C. al Fine').single;
    expect(text.centerX - text.halfW, greaterThan(coda.centerX + coda.halfW));
    expect(findViolations(TabViewDebug.lastPaintedTexts), isEmpty);
  });

  testWidgets('没有跳转记号的曲谱：不多画任何记号', (tester) async {
    await pump(tester, irOf([bar(0), bar(1, endings: [1], repeatEnd: true)]));
    final texts = {for (final t in TabViewDebug.lastPaintedTexts) t.text};
    for (final t in [..._allTexts, 'segno', 'segnoSegno', 'coda', 'doubleCoda']) {
      expect(texts, isNot(contains(t)), reason: t);
    }
  });

  testWidgets('文字放不下就不画；相邻小节没有记号时可以借用它的空位', (tester) async {
    // 窄窗口下一行 5 小节，每小节不到 100px，"D.S.S. al Double Coda"
    // （约 130px 宽）自己那一个小节放不下。
    const width = 520.0;
    ScoreIr five(List<MeasureIr> side) => irOf([
          side[0],
          bar(1, dirs: ['daSegnoSegnoAlDoubleCoda']),
          side[1],
          side[2],
          side[3],
        ]);
    List<MeasureIr> plain() => [bar(0), bar(2), bar(3), bar(4)];
    final layout = await pump(tester, five(plain()), width: width);
    final w = TabLayout.effectiveWidth(width);
    expect(layout.rowsFor(w).single, hasLength(5), reason: '前提：5 小节在同一行');
    expect(layout.measureWidthAt(1, w), lessThan(140), reason: '前提：小节比文字窄');
    expect(painted('D.S.S. al Double Coda'), hasLength(1), reason: '两侧小节没有记号：借用空位');

    await pump(
        tester,
        five([
          bar(0, endings: [1], repeatEnd: true),
          bar(2, endings: [2], repeatEnd: true),
          bar(3, endings: [1], repeatEnd: true),
          bar(4, endings: [2], repeatEnd: true),
        ]),
        width: width);
    expect(painted('D.S.S. al Double Coda'), isEmpty, reason: '两侧都有结尾括号：无处可借');
  });

  testWidgets('带结尾括号的小节：记号画到括号下方、小节号同一行，并避让点弦 T',
      (tester) async {
    final layout = await pump(
        tester,
        irOf([
          bar(0, repeatStart: true),
          bar(1, endings: [1], repeatEnd: true),
          bar(2, endings: [2], dirs: ['fine'], notes: const [_tapNote, _tapNote]),
        ]),
        width: 1100);
    final rowTop = layout.stringY(1, 0);
    final fine = painted('fine');
    expect(fine, hasLength(1));
    expect(fine.single.centerY, rowTop - 26, reason: '与小节号同一行');
    // 同拍两个 tap 音只画一个 T（同 x）；fine 落在它的右侧。
    final t = painted('(T)');
    expect(t, hasLength(1));
    expect(fine.single.centerX - fine.single.halfW,
        greaterThan(t.single.centerX + 6.5));
    expect(findViolations(TabViewDebug.lastPaintedTexts), isEmpty);
  });

  testWidgets('两侧小节为空时，放得下的文字仍在本小节居中（不借位、不压小节线）',
      (tester) async {
    const width = 1100.0;
    final layout = await pump(
        tester,
        irOf([bar(0), bar(1, dirs: ['daCoda']), bar(2), bar(3)]),
        width: width);
    final w = TabLayout.effectiveWidth(width);
    final hits = painted('Da Coda');
    expect(hits, hasLength(1));
    expect(hits.single.centerX,
        closeTo(layout.measureX(1, w) + layout.measureWidthAt(1, w) / 2, 1));
  });

  testWidgets('fine 靠小节末端（制谱基准 同款）', (tester) async {
    const width = 1100.0;
    final layout = await pump(tester, irOf([bar(0, dirs: ['fine']), bar(1)]),
        width: width);
    final w = TabLayout.effectiveWidth(width);
    final fine = painted('fine').single;
    final barRight = layout.measureX(0, w) + layout.measureWidthAt(0, w);
    expect(barRight - (fine.centerX + fine.halfW), inInclusiveRange(4.0, 12.0));
    expect(fine.centerX, greaterThan(layout.measureX(0, w) + layout.measureWidthAt(0, w) / 2));
  });

  testWidgets('顶部留白：第一行画有记号或结尾括号时多留空间，符号不被顶边裁掉',
      (tester) async {
    // 没有记号、没有结尾括号：画面与以前一致。
    final plain = TabLayout(irOf([bar(0), bar(1)]));
    expect(plain.topInset, 0);
    expect(plain.stringY(1, 0), TabLayout.topPad);

    final layout = await pump(
        tester,
        irOf([bar(0, dirs: ['segno']), bar(1, dirs: ['coda'])]),
        width: 1100);
    expect(layout.topInset, 24);
    for (final sign in ['segno', 'coda']) {
      final s = painted(sign).single;
      expect(s.centerY - s.halfH, greaterThanOrEqualTo(0), reason: '$sign 顶端在画布内');
    }
    // 只有结尾括号在第一行时同样多留（括号编号此前被顶边裁掉）。
    final volta = TabLayout(irOf([bar(0, repeatStart: true), bar(1, endings: [1], repeatEnd: true)]));
    expect(volta.topInset, 24);
    // 记号不在第一行（第 6 小节起）时不留。
    final later = TabLayout(irOf([
      for (var i = 0; i < 8; i++) bar(i, dirs: i == 6 ? ['fine'] : const []),
    ]));
    expect(later.topInset, 0);
  });

  testWidgets('借用邻小节空位后不得与其他记号重叠：不横跨本小节的符号，不与相邻小节的文字互压',
      (tester) async {
    // 独立测试发现的两个形态（520–900 宽复现，786 是平板竖屏宽度）：
    // ① 同一小节既有符号又有长文字，借位后文字横跨到符号上；
    // ② 相邻小节的长文字借用了同一片空位，彼此压住。
    final cases = [
      // 形态 ①：第 2 小节 = Segno Segno 符号 + 最长的指令文字。
      [
        bar(0),
        bar(1, dirs: ['segnoSegno', 'daSegnoSegnoAlDoubleCoda']),
        bar(2),
        bar(3),
        bar(4),
      ],
      // 形态 ②：多处符号 + 长文字，中间夹着空小节。
      [
        bar(0, dirs: ['coda', 'daCapoAlCoda']),
        bar(1, dirs: ['doubleCoda']),
        bar(2, dirs: ['segnoSegno', 'daSegnoSegno']),
        bar(3),
        bar(4, dirs: ['daDoubleCoda']),
        bar(5, dirs: ['coda']),
      ],
    ];
    for (final measures in cases) {
      for (final width in [520.0, 650.0, 786.0, 900.0, 1100.0, 1500.0]) {
        await pump(tester, irOf(measures), width: width);
        expect(findViolations(TabViewDebug.lastPaintedTexts), isEmpty,
            reason: '宽 $width：${measures.length} 小节');
      }
    }
  });

  testWidgets('重叠探针：带记号、结尾括号、点弦、力度记号的曲谱没有墨重叠',
      (tester) async {
    const note = NoteIr(beat: 0, duration: 1, string: 2, fret: 7,
        technique: null, confidence: null, tap: true, dynamicMark: 'mf');
    for (final width in [786.0, 1100.0, 1500.0]) {
      final ir = irOf([
        bar(0, dirs: ['segno'], notes: const [note, _note]),
        bar(1, repeatStart: true),
        bar(2, endings: [1], repeatEnd: true),
        bar(3, endings: [2], dirs: ['daCapoAlCoda'], notes: const [note]),
        bar(4, dirs: ['daCoda']),
        bar(5, dirs: ['coda', 'fine']),
        bar(6),
      ]);
      await pump(tester, ir, width: width);
      expect(findViolations(TabViewDebug.lastPaintedTexts), isEmpty,
          reason: '宽 $width');
    }
  });
}
