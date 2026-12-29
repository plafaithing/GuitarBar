// 小节线保护（2026-12-29）：拍首宽标签（`‹12›` 等）不压左竖线——整小节
// 内容右移到左墨缘距线 ≥5px，不压缩拍距；右移以右墨缘距右线 ≥5px、
// repeatEnd 保留 18px 净空为限；右侧标注绘制时收在右竖线内。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/score_ir.dart';
import 'package:guitarbar/ui/scores/row_flow.dart';
import 'package:guitarbar/ui/scores/tab_layout.dart';
import 'package:guitarbar/ui/scores/tab_view.dart';
import 'package:guitarbar/ui/theme.dart';

import 'font_setup.dart';
import 'tab_layout_compact_test.dart' show h, m, n, scoreOf;

/// 小节 i 的左线在 i × 200（首小节从 0 起算，测试里不加 leftPad）。
List<RowFlowNote> _flowOf(
    List<MeasureIr> measures, List<int> row, List<double> widths) {
  final xOf = <int, double>{};
  var acc = 0.0;
  for (var c = 0; c < row.length; c++) {
    xOf[row[c]] = acc;
    acc += widths[c];
  }
  double beatX(int mi, double beat) =>
      xOf[mi]! +
      TabLayout.notePad +
      beat * (widths[mi] - TabLayout.notePad * 2) / 4;
  return buildRowFlow(
    measures: measures,
    row: row,
    notePad: TabLayout.notePad,
    graceAsNormal: false,
    measureX: (mi) => xOf[mi]!,
    measureWidth: (mi) => widths[mi],
    noteX: beatX,
    stringY: (_) => 0,
    inkHalf: TabLayout.inkHalf,
  );
}

List<MeasureIr> _plainRow() =>
    scoreOf([m(0, [n(0, 1, 0), n(1, 2, 3), n(2, 3, 5), n(3, 4, 7)])])
        .tracks
        .first
        .measures;

void main() {
  setUpAll(loadScoreFonts);

  test('小节线保护：拍首宽标签不压左竖线，整小节右移不压缩拍距', () {
    final ms = scoreOf([
      m(0, [n(0, 1, 0), n(1, 2, 3), n(2, 3, 5), n(3, 4, 7)]),
      m(1, [h(0, 2), h(1, 3), h(2, 4), h(3, 5)]),
      m(2, [n(0, 1, 0), n(1, 2, 3), n(2, 3, 5), n(3, 4, 7)]),
    ]).tracks.first.measures;
    final flow = _flowOf(ms, [0, 1, 2], [200.0, 200.0, 200.0]);

    // 每个小节的标签墨缘距两侧竖线 ≥5px。
    for (final f in flow) {
      final mx = f.mIdx * 200.0;
      expect(f.x - TabLayout.inkHalf(f.note),
          greaterThanOrEqualTo(mx + 5 - 1e-9),
          reason: 'm${f.mIdx} 左墨缘压线');
      expect(f.x + TabLayout.inkHalf(f.note),
          lessThanOrEqualTo(mx + 200 - 5 + 1e-9),
          reason: 'm${f.mIdx} 右墨缘压线');
    }

    // 中间小节（拍首 ‹12›）整小节同量右移：拍距与线性拍距一致。
    final mid = flow.where((f) => f.mIdx == 1).toList();
    expect(mid.first.mShift, greaterThan(0));
    for (final f in mid) {
      expect(f.mShift, mid.first.mShift);
      expect(f.x - mid.first.mShift,
          closeTo(200.0 + TabLayout.notePad + f.note.beat * 45.0, 1e-9));
    }
  });

  test('小节线保护：右侧放不下就右移多少算多少（不压右线、不越右界）', () {
    // 拍首与末拍都是 ‹12›：末音墨缘离右线越近，能右移的越少。
    final ms = scoreOf([
      m(0, [n(0, 1, 0), n(1, 2, 3), n(2, 3, 5), n(3, 4, 7)]),
      m(1, [h(0, 2), h(3.875, 5)]),
    ]).tracks.first.measures;
    // 末音墨缘正好落在右线 5px 处的小节宽（拍位线性：10 + 3.875/4 × (w−20)）。
    final w0 = 32 * (TabLayout.inkHalf(h(0, 2)) - 4.375);
    for (final w in [w0, w0 + 35.2]) {
      final flow = _flowOf(ms, [0, 1], [200.0, w]);
      final mid = flow.where((f) => f.mIdx == 1).toList();
      // 末音墨缘距右线 ≥5px、音中心在右界内 12px。
      for (final f in mid) {
        expect(f.x + TabLayout.inkHalf(f.note),
            lessThanOrEqualTo(200.0 + w - 5 + 1e-6),
            reason: 'w=$w 右墨缘压线');
        expect(f.x, lessThanOrEqualTo(200.0 + w - 12 + 1e-6),
            reason: 'w=$w 越右界');
      }
      // w0 宽时末音墨缘正好在右线 5px 处：无处可移。宽 35.2px 多出 1.1px。
      expect(mid.last.mShift,
          w == w0 ? lessThanOrEqualTo(1e-9) : closeTo(1.1, 0.01));
    }
  });

  test('小节线保护：没有数字的延音延续音不占墨位，不限制右移', () {
    final hidden = NoteIr(
        beat: 3.875, duration: 0.125, string: 5, fret: 12, tieEnd: true);
    expect(TabLayout.tabLabel(hidden), isEmpty);
    final ms = scoreOf([
      m(0, [n(0, 1, 0), n(1, 2, 3), n(2, 3, 5), n(3, 4, 7)]),
      m(1, [h(0, 2), hidden]),
    ]).tracks.first.measures;
    final flow = _flowOf(ms, [0, 1], [200.0, 150.0]);
    final mid = flow.where((f) => f.mIdx == 1).toList();
    // 首音 ‹12› 左墨缘到左线 5px：右移量 = 墨半 + 5 − notePad。
    expect(mid.first.mShift,
        closeTo(TabLayout.inkHalf(h(0, 2)) + 5 - TabLayout.notePad, 1e-9));
    expect(mid.last.mShift, mid.first.mShift);
  });

  testWidgets('小节线保护：P.M. 段头标签被收在本小节右竖线内', (tester) async {
    final ir = scoreOf([
      m(0, [n(0, 1, 0), n(1, 2, 3), n(2, 3, 5), n(3, 4, 7)]),
      m(1, [
        h(0, 2),
        NoteIr(
            beat: 3.5, duration: 0.5, string: 5, fret: 2, palmMute: true),
      ]),
    ]);
    await tester.pumpWidget(MaterialApp(
      theme: GuitarBarTheme.light(),
      home: Scaffold(body: SizedBox(width: 400, height: 300, child: TabView(ir: ir))),
    ));
    await tester.pumpAndSettle();
    final labels = TabViewDebug.lastPaintedTexts
        .where((t) => t.text == 'P.M.')
        .toList();
    expect(labels, hasLength(1));
    // 整小节右移后末音在右线附近：标签中心收到 mr − 20，右缘不出右竖线。
    final l = TabLayout(ir);
    final lw = TabLayout.effectiveWidth(400);
    final mr = l.measureX(1, lw) + l.measureWidthAt(1, lw);
    expect(labels.first.centerX + labels.first.halfW, lessThanOrEqualTo(mr));
  });

  test('小节线保护：repeatEnd 小节保留末组 18px 净空', () {
    final ms = [
      _plainRow().first,
      MeasureIr(
          index: 1,
          confidence: 0,
          failed: false,
          notes: [h(0, 2), n(3.75, 5, 2)],
          repeatEnd: true),
    ];
    final flow = _flowOf(ms, [0, 1], [200.0, 220.0]);
    final mid = flow.where((f) => f.mIdx == 1).toList();
    // 反复记号趟把末组拉到 x + 8 = 右线 − 18：没有余量，不右移。
    expect(mid.last.x + 8, closeTo(200.0 + 220.0 - 18, 1e-9));
    expect(mid.last.mShift, 0);
  });
}
