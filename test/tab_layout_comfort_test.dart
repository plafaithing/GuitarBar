// 行内小节分配的音列间距舒适标准（2026-12-07 用户反馈："每小节音都不少，
// 但是还是要强行 5 小节，导致每小节音列间距过窄……还是要尽量音列间距
// 要有的，太窄会出现分辨错误"）。
//
// 规则：相邻两列的数字之间（字边到字边）至少留 TabLayout.comfortMargin。
// 达不到的行不算违例，但当前行已有 2 小节以上时就换行（每行最少 2
// 小节）；行内还有富余宽度时先分给偏挤的小节。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/score_ir.dart';
import 'package:guitarbar/ui/scores/tab_layout.dart';

import 'font_setup.dart';
import 'overlap_probe_lib.dart' show parseScore;

ScoreIr scoreOf(List<MeasureIr> measures) => ScoreIr(
      version: 1,
      title: 'T',
      tempo: 90,
      timeSignature: '4/4',
      tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
      capo: 0,
      tracks: [TrackIr(name: 'T', measures: measures)],
    );

NoteIr digit(double beat,
        {double duration = 0.5, int string = 2, int fret = 3}) =>
    NoteIr(
        beat: beat, duration: duration, string: string, fret: fret, technique: null);

/// 一列一个音的密集小节：每 [step] 拍一个一位数，交替落在 2/3 弦。
MeasureIr dense(int index, int columns, double step) => MeasureIr(
      index: index,
      confidence: 0.9,
      failed: false,
      notes: [
        for (var k = 0; k < columns; k++)
          digit(k * step,
              duration: step, string: k.isEven ? 2 : 3, fret: k % 7 + 1),
      ],
    );

void main() {
  setUpAll(loadScoreFonts);

  test('密集小节：按音列间距折行（放得下但偏挤的行不取）', () {
    final dense8 = [for (var i = 0; i < 8; i++) dense(i, 8, 0.5)];
    final l = TabLayout(scoreOf(dense8));
    // 行宽 560：5 小节放得下（每小节最小宽约 87px），但每小节只剩约
    // 112px，相邻两列的字边空隙不足 4px——合法但不取，一行 4 小节。
    final five = l.solveRowForTest([0, 1, 2, 3, 4], 592, compact: false);
    expect(five.why, isNull);
    expect(five.comfort, isFalse);
    // 生产折行与 TabView 同源：按宽度取字号（<= 760 用 13px）+ 紧凑口径
    // （余量 2px）——5 小节达到舒适。
    for (final w in [592.0, 640.0]) {
      final prod = TabLayout(scoreOf(dense8), fontSize: TabLayout.fontSizeFor(w));
      expect(prod.rowsFor(w).map((r) => r.length), [5, 3], reason: 'w=$w');
    }
  });

  test('稀疏小节、疏密混排：行宽够分时仍按上限 5 小节一行', () {
    final sparse = TabLayout(
        scoreOf([for (var i = 0; i < 10; i++) dense(i, 2, 2.0)]),
        fontSize: TabLayout.fontSizeFor(592));
    expect(sparse.rowsFor(592).map((r) => r.length), [5, 5]);
    final mixed = TabLayout(scoreOf([
      for (var i = 0; i < 10; i++)
        dense(i, i.isEven ? 8 : 2, i.isEven ? 0.5 : 2.0),
    ]));
    expect(mixed.rowsFor(900).map((r) => r.length), [5, 5]);
  });

  test('两小节的行偏挤也保持同行（每行最少 2 小节优先）', () {
    final l =
        TabLayout(scoreOf([for (var i = 0; i < 3; i++) dense(i, 16, 0.25)]));
    final pair = l.solveRowForTest([0, 1], 372, compact: false);
    expect(pair.why, isNull);
    expect(pair.comfort, isFalse);
    final prod = TabLayout(scoreOf([for (var i = 0; i < 3; i++) dense(i, 16, 0.25)]),
        fontSize: TabLayout.fontSizeFor(372));
    expect(prod.rowsFor(372), [
      [0, 1],
      [2]
    ]);
  });

  test('没有数字的延音延续音不撑宽小节；两个可见的音之间仍须留间距', () {
    // b0.75 的泛音 `<7>` → b1.0 延音延续音（谱面上没有数字）→ b1.25 的
    // `3`。延续音的位置上没有可读的数字，列距要求只看两端可见的音。
    final harm =
        NoteIr(beat: 0.75, duration: 0.25, string: 3, fret: 7, technique: 'H');
    final tied = NoteIr(beat: 1, duration: 0.25, string: 3, fret: 7, tieEnd: true);
    final plain = NoteIr(beat: 1, duration: 0.25, string: 3, fret: 7);
    final next = digit(1.25, duration: 0.5, string: 2, fret: 3);
    expect(TabLayout.tabLabel(tied), isEmpty);
    TabLayout layoutOf(List<NoteIr> notes) => TabLayout(scoreOf([
          MeasureIr(index: 0, confidence: 0.9, failed: false, notes: notes),
        ]));

    final withTie = layoutOf([harm, tied, next]);
    final noMiddle = layoutOf([harm, next]);
    final visible = layoutOf([harm, plain, next]);
    // 需求 =（`<7>` 与 `3` 的墨半宽之和 + 余量 − 容差）÷ 拍差 × 小节
    // 内容拍数 + 两侧净空。
    final need =
        (TabLayout.comfortNeed(harm, next) - TabLayout.comfortTolerance) /
                0.5 *
                withTie.contentBeatsOf(0) +
            TabLayout.notePad * 2;
    expect(withTie.comfyWidthForTest(0), closeTo(need, 1e-9));
    expect(noMiddle.comfyWidthForTest(0), closeTo(need, 1e-9));
    // b1.0 是可见数字时，它自己也要与前后两列留出间距。
    expect(visible.comfyWidthForTest(0), greaterThan(need));
  });

  test('宽标签相邻时按标签的实际宽度留间距', () {
    final a =
        NoteIr(beat: 0, duration: 0.25, string: 2, fret: 12, technique: 'H');
    final b =
        NoteIr(beat: 0.25, duration: 0.25, string: 3, fret: 12, technique: 'H');
    final l = TabLayout(scoreOf([
      MeasureIr(index: 0, confidence: 0.9, failed: false,
          notes: [a, b, digit(3.5, duration: 0.5)]),
    ]));
    expect(l.contentBeatsOf(0), 4);
    final info = l.minInfoForTest(0);
    expect(
        info.min,
        closeTo(TabLayout.nearColNeed(a, b) / 0.25 * 4 + TabLayout.notePad * 2,
            1e-6));
    expect(
        l.comfyWidthForTest(0),
        closeTo(
            (TabLayout.comfortNeed(a, b) - TabLayout.comfortTolerance) /
                    0.25 *
                    4 +
                TabLayout.notePad * 2,
            1e-6));
    expect(l.comfyWidthForTest(0), greaterThan(info.min));
  });

  test('反复起始小节：首拍被记号右移后按所需宽度加宽，不算"加宽无效"', () {
    // 首拍是六弦和弦，其后 1/16 拍又有一个音。反复记号让首拍组离左竖线
    // 至少 22px（右移 12px），后一拍又被挤在它右侧 1px 净空处——这一对
    // 的中心距与行宽无关，只按"缺口 ÷ 拍差"加宽永远补不上（Bluebird
    // 第 21 小节实测：缺口 48px，实际要加 117px）。
    final repeatStart = MeasureIr(
      index: 0,
      confidence: 0.9,
      failed: false,
      repeatStart: true,
      notes: [
        for (var s = 1; s <= 6; s++)
          digit(0, duration: 0.25, string: s, fret: s == 2 ? 3 : 0),
        digit(0.25, duration: 0.5, string: 1, fret: 2),
        // 后面三拍各一个音：小节内容铺满 4 拍，拍列数也让它在只按最小宽
        // 分配时拿到不少富余宽度（与第 21 小节的情形一致）。
        digit(1, string: 1, fret: 5),
        digit(2, string: 1, fret: 4),
        digit(3, duration: 1, string: 1, fret: 0),
      ],
    );
    final l = TabLayout(
        scoreOf([repeatStart, dense(1, 8, 0.5), dense(2, 8, 0.5)]));
    const width = 900.0;
    // 只按最小宽分配时，首小节已有 280px 左右，这一对仍然偏挤。
    final plain = l.flowCheckForTest([0, 1],
        l.rowWidthsForTest([0, 1], width, compact: false),
        compact: false);
    expect(plain.why, isNull);
    expect(plain.tight, {0});
    // 首小节需要约 600px（和弦列 + 记号右移）；三个小节同行时它与别的小节
    // 宽度相差过大，所以换行，首小节只带一个小节。
    expect(l.rowsFor(width), [
      [0, 1],
      [2]
    ]);
    final sol = l.solveRowForTest([0, 1], width, compact: false);
    expect(sol.why, isNull);
    expect(sol.comfort, isTrue);
    expect(l.flowCheckForTest([0, 1], sol.widths, compact: false).tight,
        isEmpty);
    expect(sol.widths[0], greaterThan(500));
  });

  test('行首小节的首音不在第 0 拍时，折行的快速判断不把它多折一行', () {
    // 行首贴线保护只在小节首音贴近左竖线时发生。首音在第 1 拍时这段
    // 占宽并不需要，快速判断若照样加上，会在一小段行宽里把"完整计算
    // 认为可以同行"的候选行提前换行。
    MeasureIr late(int i) => MeasureIr(
          index: i,
          confidence: 0.9,
          failed: false,
          notes: [
            NoteIr(
                beat: 1, duration: 0.25, string: 2, fret: 12, technique: 'H'),
            digit(1.5, duration: 0.5, string: 3),
          ],
        );
    final l = TabLayout(scoreOf([late(0), late(1), late(2)]));
    expect(l.solveRowForTest([0, 1, 2], 430, compact: false).comfort, isTrue);
    expect(l.rowsFor(430), [
      [0, 1, 2]
    ]);
  });

  test('两小节行加宽偏挤的小节：不把原本舒适的小节挤成偏挤', () {
    // 第 1 小节是 8 个一位数，第 2 小节是连续的 16 分音符、每列 4 个音
    //（间距需求很大，这一行放不下）。给第 2 小节加宽会挤掉第 1 小节的
    // 富余宽度——那样第 1 小节会变偏挤，所以不采用，保留第 1 小节舒适、
    // 只有第 2 小节偏挤的分配。
    final l = TabLayout(scoreOf([
      dense(0, 8, 0.5),
      MeasureIr(
        index: 1,
        confidence: 0.9,
        failed: false,
        notes: [
          for (var k = 0; k < 16; k++)
            for (var s = 1; s <= 4; s++)
              digit(k * 0.25, duration: 0.25, string: s, fret: 0),
        ],
      ),
    ]));
    final sol = l.solveRowForTest([0, 1], 580, compact: false);
    expect(sol.why, isNull);
    expect(sol.comfort, isFalse);
    // 仍然偏挤的只有第 2 小节。
    expect(l.flowCheckForTest([0, 1], sol.widths, compact: false).tight, {1});
  });

  test('两小节行里两个小节都偏挤、行宽只够抬高其中一个：能抬的照常抬', () {
    // 第 1 小节是 16 个一位数，第 2 小节是 8 个 `<12>`（间距需求大得
    // 多，这一行放不下）。第 2 小节抬不到位不应连累第 1 小节。
    final l = TabLayout(scoreOf([
      dense(0, 16, 0.25),
      MeasureIr(
        index: 1,
        confidence: 0.9,
        failed: false,
        notes: [
          for (var k = 0; k < 8; k++)
            NoteIr(
                beat: k * 0.5,
                duration: 0.5,
                string: k.isEven ? 2 : 3,
                fret: 12,
                technique: 'H'),
        ],
      ),
    ]));
    final sol = l.solveRowForTest([0, 1], 462, compact: false);
    expect(sol.why, isNull);
    expect(sol.comfort, isFalse);
    expect(l.flowCheckForTest([0, 1], sol.widths, compact: false).tight, {1});
  });

  test('装饰短音与没有数字的延续音同拍：小节的最小宽不因此变大', () {
    // 第 1 拍上有一个装饰性短音和一个没有数字的延续音。按渲染终位校
    // 验，它与后一拍之间是豁免的；解析层的最小宽也应当一致。
    final short = NoteIr(
        beat: 1, duration: 0.125, string: 2, fret: 12, technique: 'H');
    final tied = NoteIr(beat: 1, duration: 0.5, string: 3, fret: 5, tieEnd: true);
    final next = NoteIr(
        beat: 1.5, duration: 0.5, string: 4, fret: 12, technique: 'H');
    final tail = digit(3.5, duration: 0.5, string: 5);
    final l = TabLayout(scoreOf([
      MeasureIr(index: 0, confidence: 0.9, failed: false,
          notes: [short, tied, next, tail]),
    ]));
    expect(TabLayout.tabLabel(tied), isEmpty);
    expect(l.minInfoForTest(0).min, 72);
    expect(l.flowCheckForTest([0], [72]).why, isNull);
  });

  test('行内富余宽度不按没有数字的延续音加权', () {
    // 两个小节谱面上都是 4 列数字，第 1 小节另外夹着 3 个没有数字的
    // 延续音。延续音不占位置，两个小节分到的宽度应当相同。
    NoteIr hidden(double beat) =>
        NoteIr(beat: beat, duration: 0.5, string: 3, fret: 5, tieEnd: true);
    final withTies = MeasureIr(
      index: 0,
      confidence: 0.9,
      failed: false,
      notes: [
        digit(0, duration: 1), hidden(0.5), digit(1, duration: 1),
        hidden(1.5), digit(2, duration: 1), hidden(2.5), digit(3, duration: 1),
      ],
    );
    final l = TabLayout(scoreOf([withTies, dense(1, 4, 1.0)]));
    final sol = l.solveRowForTest([0, 1], 600, compact: false);
    expect(sol.why, isNull);
    expect(sol.widths[0], closeTo(sol.widths[1], 1e-6));
  });

  test('相隔 16 分音符的和弦列：列里的音越多，列距越大', () {
    // 单音列（16 分音符间隔）保持原标准。
    final single = TabLayout(scoreOf([dense(0, 16, 0.25)]));
    // 4 个音的和弦列，16 分音符间隔；三份同样的小节。
    List<NoteIr> chordNotes() => [
          for (var k = 0; k < 16; k++)
            for (var s = 1; s <= 4; s++)
              digit(k * 0.25, duration: 0.25, string: s, fret: 0),
        ];
    final chord = TabLayout(scoreOf([
      for (var i = 0; i < 3; i++)
        MeasureIr(index: i, confidence: 0.9, failed: false, notes: chordNotes()),
    ]));
    // 单音：约 12px 的中心距；四音和弦列：每多一个音加 4px → 约 24px。
    final n = chord.measures[0].notes;
    final base = TabLayout.comfortNeed(n[0], n[4]) - TabLayout.comfortTolerance;
    expect(single.comfyWidthForTest(0), closeTo(base / 0.25 * 4 + 20, 1e-6));
    expect(chord.comfyWidthForTest(0),
        closeTo((base + 3 * TabLayout.chordGap) / 0.25 * 4 + 20, 1e-6));
    // 一行放不下三个这样的小节（需要约 1200px），两个可以。
    expect(chord.solveRowForTest([0, 1, 2], 900, compact: false).comfort,
        isFalse);
    expect(chord.solveRowForTest([0, 1], 900, compact: false).comfort, isTrue);
  });

  test('真实曲库 Bluebird：900 宽下每一行都达到音列间距标准（存在时）', () {
    // 曲谱被删除后自动跳过。此前该谱在 900 宽下 21 行、部分小节的相邻
    // 音列字边空隙不到 1px；第 17 小节因为没有数字的延续音被撑到过宽。
    const root =
        'D:/workplace/code/GuitarBar/build/windows/x64/runner/Release/data/scores';
    final dir = Directory(root);
    ScoreIr? bluebird;
    if (dir.existsSync()) {
      for (final d in dir.listSync().whereType<Directory>()) {
        for (final f in d.listSync().whereType<File>()) {
          if (!f.path.contains('source.')) continue;
          final ir = parseScore(f.readAsBytesSync(), f.uri.pathSegments.last);
          if (ir != null && ir.title.contains('Bluebird')) bluebird = ir;
        }
      }
    }
    if (bluebird == null) {
      markTestSkipped('应用曲库里没有 Bluebird');
      return;
    }
    final l = TabLayout(bluebird);
    const width = 900.0;
    final rows = l.rowsFor(width);
    // 三小节以上的行必然舒适（不舒适就换行了）；两小节的行换不了，只
    // 要求合法。
    for (final r in rows) {
      final sol = l.solveRowForTest(r, width);
      expect(sol.why, isNull, reason: '行 ${r.map((i) => i + 1).join(",")}');
      if (r.length >= 3) {
        expect(sol.comfort, isTrue, reason: '行 ${r.map((i) => i + 1).join(",")}');
      }
    }
    // 第 17 小节不再因为没有数字的延续音被撑宽（900 宽走紧凑口径）。
    expect(l.comfyWidthForTest(16, compact: true), lessThan(220));
  });
}
