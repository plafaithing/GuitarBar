// 播放反复展开（expandMeasures，2026-11-02 制谱基准 播放结构复刻）专项测试。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/gtp_parser.dart';
import 'package:guitarbar/core/score/score_ir.dart';

/// 真实反复结构样本（D:\Guitar 的月下之恋；无文件返回 null）。
File? expandFile() {
  final f = File(r'D:\Guitar\月下之恋.gpx');
  return f.existsSync() ? f : null;
}

MeasureIr m(int index,
        {bool start = false,
        bool end = false,
        int count = 0,
        List<int> endings = const [],
        List<String> dirs = const []}) =>
    MeasureIr(
        index: index,
        confidence: 1,
        failed: false,
        notes: const [],
        repeatStart: start,
        repeatEnd: end,
        repeatCount: count,
        endings: endings,
        directions: dirs);

void main() {
  test('无反复结构：恒等序列', () {
    final ms = [m(0), m(1), m(2)];
    expect(expandMeasures(ms), [0, 1, 2]);
  });

  test('简单反复：|A B :‖ 缺省 2 遍', () {
    final ms = [m(0, start: true), m(1), m(2, end: true), m(3)];
    expect(expandMeasures(ms), [0, 1, 2, 0, 1, 2, 3]);
  });

  test('count=3：三遍', () {
    final ms = [m(0, start: true), m(1, end: true, count: 3), m(2)];
    expect(expandMeasures(ms), [0, 1, 0, 1, 0, 1, 2]);
  });

  test('反复 + 结尾走向：第二遍跳过整个结尾 1 管辖区直达结尾 2', () {
    // |A [B(1) C :‖ [D(2) E —— 结尾 1 管辖区 = B 至反复线 C（含），
    // 第二遍跳过 B、C 直达 D（2026-11-02 用户实测 制谱基准 行为修正）。
    final ms = [
      m(0, start: true),
      m(1, endings: [1]),
      m(2, end: true),
      m(3, endings: [2]),
      m(4),
    ];
    expect(expandMeasures(ms), [0, 1, 2, 0, 3, 4]);
  });

  test('真实文件（存在时）：月下之恋 62 线性 → 68 播放段（结尾 1 管辖 27-43）', () {
    final f = expandFile();
    if (f == null) {
      markTestSkipped('真实 gpx 不存在');
      return;
    }
    final ir = parseGpxBytes(f.readAsBytesSync());
    final ms = ir.tracks.single.measures;
    expect(ms, hasLength(62));
    final order = expandMeasures(ms);
    // 语义（2026-11-02 用户实测 制谱基准 修正）：第二遍 21-26（6 段）后跳过
    // 结尾 1 管辖区 27-43（17 段，含反复结束线小节），直达结尾 2（m44）。
    // 总 = 第一遍 43（0-42）+ 第二遍 6（20-25）+ 19（43-61）= 68。
    expect(order, hasLength(68));
    expect(order.first, 0);
    // 第二遍从线性 MB#21（idx 20）开始：位置 43。
    expect(order[43], 20);
    // 第二遍结尾 1 处直接跳到结尾 2：order[49]（43+6）= 43（m44）。
    expect(order[49], 43);
    // 结尾 1（idx26）与 27-42 段均只播第一遍（1 次）。
    for (final idx in [26, 27, 30, 42]) {
      expect(order.where((i) => i == idx), hasLength(1), reason: 'idx $idx');
    }
    // 结尾 2（m44）只播第二遍（1 次）。
    expect(order.where((i) => i == 43), hasLength(1));
  });

  test('dsh P1 边界：起始小节自身带 endings，第二遍不重播', () {
    // |:[A(1)] B :‖ [C(2)] D —— A 是段首兼结尾 1：第二遍跳回后 pass=2
    // 不含 1 → 跳过 A 直达 C（dsh 交叉测试指出的重播缺陷回归网）。
    final ms = [
      m(0, start: true, endings: [1]),
      m(1),
      m(2, end: true),
      m(3, endings: [2]),
      m(4),
    ];
    expect(expandMeasures(ms), [0, 1, 2, 3, 4]);
  });

  test('dsh P3 边界：相邻两段"段首兼结尾"，第二段状态正确重置', () {
    // |:[A(1)] B :‖ [C(2)] |:[D(1)] E :‖ [F(2)] —— 段状态互相独立。
    final ms = [
      m(0, start: true, endings: [1]),
      m(1),
      m(2, end: true),
      m(3, endings: [2]),
      m(4, start: true, endings: [1]),
      m(5),
      m(6, end: true),
      m(7, endings: [2]),
    ];
    expect(expandMeasures(ms), [0, 1, 2, 3, 4, 5, 6, 7]);
  });

  // —— 跳转记号（2026-12-07 补齐；口径 = 制谱基准 实测）——
  // 记号：segno / coda / fine / daCoda（去尾声）；指令：daCapo* / daSegno*。
  group('跳转记号：基本规则', () {
    test('D.C.：回到曲首奏到曲末；再次经过指令小节不再跳', () {
      expect(expandMeasures([m(0), m(1), m(2, dirs: ['daCapo']), m(3)]),
          [0, 1, 2, 0, 1, 2, 3]);
    });

    test('D.C. al Fine：回头后奏到 Fine 结束；第一遍经过 Fine 不停', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['fine']),
            m(2, dirs: ['daCapoAlFine']),
            m(3),
          ]),
          [0, 1, 2, 0, 1]);
    });

    test('单独的 Fine 不停止播放', () {
      expect(expandMeasures([m(0), m(1, dirs: ['fine']), m(2)]), [0, 1, 2]);
    });

    test('D.C. al Coda：回头后奏到"去尾声"跳到其后第一个 Coda', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['daCoda']),
            m(2, dirs: ['daCapoAlCoda']),
            m(3, dirs: ['coda']),
            m(4),
          ]),
          [0, 1, 2, 0, 1, 3, 4]);
    });

    test('D.C. al Double Coda：去双尾声跳到其后第一个双尾声记号', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['daDoubleCoda']),
            m(2, dirs: ['daCapoAlDoubleCoda']),
            m(3, dirs: ['doubleCoda']),
            m(4),
          ]),
          [0, 1, 2, 0, 1, 3, 4]);
    });

    test('单独的"去尾声"记号不跳', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['daCoda']),
            m(2, dirs: ['coda']),
            m(3),
          ]),
          [0, 1, 2, 3]);
    });

    test('D.S.：回到指令之前最近的 Segno 奏到曲末', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['segno']),
            m(2),
            m(3, dirs: ['daSegno']),
            m(4),
          ]),
          [0, 1, 2, 3, 1, 2, 3, 4]);
    });

    test('D.S. al Coda：回到 Segno，奏到"去尾声"跳到 Coda', () {
      expect(
          expandMeasures([
            m(0, dirs: ['segno']),
            m(1, dirs: ['daCoda']),
            m(2),
            m(3, dirs: ['daSegnoAlCoda']),
            m(4),
            m(5, dirs: ['coda']),
            m(6),
          ]),
          [0, 1, 2, 3, 0, 1, 5, 6]);
    });

    test('D.S. al Fine：回到 Segno，奏到 Fine 结束', () {
      expect(
          expandMeasures([
            m(0, dirs: ['segno']),
            m(1, dirs: ['fine']),
            m(2),
            m(3, dirs: ['daSegnoAlFine']),
          ]),
          [0, 1, 2, 3, 0, 1]);
    });

    test('D.S.S.：回到 Segno Segno 记号（不是更近的 Segno）', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['segnoSegno']),
            m(2, dirs: ['segno']),
            m(3),
            m(4, dirs: ['daSegnoSegno']),
          ]),
          [0, 1, 2, 3, 4, 1, 2, 3, 4]);
    });

    test('找不到 Segno 记号：不跳，正常奏下去', () {
      expect(expandMeasures([m(0), m(1, dirs: ['daSegnoSegno']), m(2)]),
          [0, 1, 2]);
    });

    test('al Coda 找不到 Coda 记号：奏到曲末', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['daCoda']),
            m(2, dirs: ['daCapoAlCoda']),
            m(3),
          ]),
          [0, 1, 2, 0, 1, 2, 3]);
    });

    test('al Fine 找不到 Fine：奏到曲末', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['daCapoAlFine']),
            m(2),
          ]),
          [0, 1, 0, 1, 2]);
    });

    test('Coda 记号在"去尾声"之前：向前找不到就回头找', () {
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['coda']),
            m(2),
            m(3, dirs: ['daCoda']),
            m(4, dirs: ['daCapoAlCoda']),
            m(5),
          ]),
          [0, 1, 2, 3, 4, 0, 1, 2, 3, 1, 2, 3, 4, 5]);
    });

    test('Coda 记号在指令小节之前：跳到尾声后会再次经过指令小节', () {
      // 再次经过时不重跳，也不把尾声里的"去尾声"当指令。
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['daCoda']),
            m(2, dirs: ['coda']),
            m(3, dirs: ['daCapoAlCoda']),
            m(4),
          ]),
          [0, 1, 2, 3, 0, 1, 2, 3, 4]);
    });

    test('链式：D.S. al Coda 的尾声里接 D.C. al Fine', () {
      expect(
          expandMeasures([
            m(0, dirs: ['fine']),
            m(1, dirs: ['segno']),
            m(2, dirs: ['daCoda']),
            m(3, dirs: ['daSegnoAlCoda']),
            m(4, dirs: ['coda']),
            m(5, dirs: ['daCapoAlFine']),
          ]),
          [0, 1, 2, 3, 1, 2, 4, 5, 0]);
    });

    test('两段各带一条指令：先后各执行一次', () {
      expect(
          expandMeasures([
            m(0, dirs: ['segno']),
            m(1, dirs: ['daCoda']),
            m(2, dirs: ['daSegnoAlCoda']),
            m(3, dirs: ['coda']),
            m(4, dirs: ['segno']),
            m(5, dirs: ['daCoda']),
            m(6, dirs: ['daSegnoAlCoda']),
            m(7, dirs: ['coda']),
            m(8),
          ]),
          [0, 1, 2, 0, 1, 3, 4, 5, 6, 4, 5, 7, 8]);
    });
  });

  group('跳转记号：指令落在反复段内（先把反复弹完，最后一遍才跳）', () {
    test('指令在反复结束小节上：D.C. al Coda', () {
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, dirs: ['daCoda']),
            m(2, end: true, count: 2, dirs: ['daCapoAlCoda']),
            m(3, dirs: ['coda']),
          ]),
          [0, 1, 2, 0, 1, 2, 0, 1, 3]);
    });

    test('指令在三遍反复的结束小节上：D.C.', () {
      // 回头之后这段反复重新再弹三遍。
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, end: true, count: 3, dirs: ['daCapo']),
            m(2),
          ]),
          [0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 2]);
    });

    test('指令在反复结束小节上：D.S.', () {
      // 回头目标（Segno）在反复段里：从它起把这段反复重新再弹。
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, dirs: ['segno']),
            m(2, end: true, count: 2, dirs: ['daSegno']),
            m(3),
          ]),
          [0, 1, 2, 0, 1, 2, 1, 2, 1, 2, 3]);
    });

    test('指令在反复结束小节上：D.C. al Fine', () {
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, dirs: ['fine']),
            m(2, end: true, count: 2, dirs: ['daCapoAlFine']),
            m(3),
          ]),
          [0, 1, 2, 0, 1, 2, 0, 1]);
    });

    test('指令在反复结束小节上：D.S. al Coda', () {
      expect(
          expandMeasures([
            m(0),
            m(1, start: true, dirs: ['segno']),
            m(2, dirs: ['daCoda']),
            m(3, end: true, count: 2, dirs: ['daSegnoAlCoda']),
            m(4, dirs: ['coda']),
          ]),
          [0, 1, 2, 3, 1, 2, 3, 1, 2, 4]);
    });

    test('指令在反复段中间（不在结束小节上）', () {
      // 最后一遍弹到指令所在小节就跳，不必等到反复结束小节。
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, dirs: ['daCapo']),
            m(2, end: true, count: 2),
            m(3),
          ]),
          [0, 1, 2, 0, 1, 0, 1, 2, 0, 1, 2, 3]);
    });

    test('指令在反复段之前：那段反复不会把它带回来，指令照常执行', () {
      // 独立测试发现：后面反复段的起始线在指令之后，跳回时落不到
      // 指令小节——不能因为"后面还有结束线"就认为指令还会被重弹。
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['daCapo']),
            m(2, start: true),
            m(3, end: true, count: 2),
            m(4),
          ]),
          [0, 1, 0, 1, 2, 3, 2, 3, 4]);
      expect(
          expandMeasures([
            m(0),
            m(1, dirs: ['daCoda']),
            m(2, dirs: ['daCapoAlCoda']),
            m(3, dirs: ['coda']),
            m(4, start: true),
            m(5, end: true, count: 2),
            m(6),
          ]),
          [0, 1, 2, 0, 1, 3, 4, 5, 4, 5, 6]);
    });

    test('指令在第一个结尾里：这个结尾最后一遍不再弹，指令不执行', () {
      expect(
          expandMeasures([
            m(0),
            m(1, start: true),
            m(2, endings: [1], end: true, count: 2, dirs: ['daCapo']),
            m(3, endings: [2]),
            m(4),
          ]),
          [0, 1, 2, 1, 3, 4]);
    });

    test('回头后奏到 Fine：Fine 在反复结束小节上也停止', () {
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, end: true, count: 2, dirs: ['fine']),
            m(2, dirs: ['daCapoAlFine']),
            m(3),
          ]),
          [0, 1, 0, 1, 2, 0, 1]);
    });

    test('回头后奏到"去尾声"：记号在反复结束小节上也跳', () {
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, end: true, count: 2, dirs: ['daCoda']),
            m(2, dirs: ['daCapoAlCoda']),
            m(3, dirs: ['coda']),
          ]),
          [0, 1, 0, 1, 2, 0, 1, 3]);
    });
  });

  group('跳转记号：回头之后（中间的反复段重新再弹）', () {
    test('D.C. 回头后，中间的反复段重新再弹', () {
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, end: true, count: 2),
            m(2, dirs: ['daCapo']),
            m(3),
          ]),
          [0, 1, 0, 1, 2, 0, 1, 0, 1, 2, 3]);
    });

    test('指令在第二个结尾里：先弹完反复再跳，回头后按遍数重走结尾', () {
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, endings: [1], end: true, count: 2),
            m(2, endings: [2], dirs: ['daCapo']),
            m(3),
          ]),
          [0, 1, 0, 2, 0, 1, 0, 2, 3]);
    });

    test('D.S. 回头后，Segno 落在反复段中间：从 Segno 起把反复段重走一遍', () {
      // 第二遍照常走第 2 结尾（跳过第 1 结尾）。
      expect(
          expandMeasures([
            m(0, start: true),
            m(1, dirs: ['segno']),
            m(2, endings: [1], end: true, count: 2),
            m(3, endings: [2]),
            m(4, dirs: ['daSegno']),
            m(5),
          ]),
          [0, 1, 2, 0, 1, 3, 4, 1, 2, 1, 3, 4, 5]);
    });

    test('常见布局：Segno → 带两个结尾的反复段 → D.S. al Coda → 尾声', () {
      expect(
          expandMeasures([
            m(0, dirs: ['segno']),
            m(1, start: true),
            m(2, endings: [1], end: true, count: 2),
            m(3, endings: [2]),
            m(4, dirs: ['daSegnoAlCoda']),
            m(5, dirs: ['daCoda']),
            m(6, dirs: ['coda']),
            m(7),
          ]),
          [0, 1, 2, 1, 3, 4, 0, 1, 2, 1, 3, 4, 5, 6, 7]);
    });
  });

  test('残缺结构：首小节就是孤立的第 2 结尾，展开结果为空时退回线性顺序', () {
    // 独立测试随机模糊发现的既有边界：没有第 1 遍能匹配的结尾时，结尾
    // 跳过分支会把仅有的小节全部跳过 → 播放顺序为空、整首曲子不出声。
    expect(expandMeasures([m(0, endings: [2], end: true, count: 2)]), [0]);
  });

  test('跳转记号的 JSON 往返；无记号的小节不写该字段', () {
    const withMarks = MeasureIr(
        index: 3,
        confidence: 1,
        failed: false,
        notes: [],
        directions: ['segno', 'daSegnoAlCoda']);
    final json = withMarks.toJson();
    expect(json['directions'], ['segno', 'daSegnoAlCoda']);
    expect(MeasureIr.fromJson(json), withMarks);
    expect(m(0).toJson().containsKey('directions'), isFalse);
    // 旧数据（无 directions 字段）读出为空。
    expect(
        MeasureIr.fromJson(
            {'index': 0, 'confidence': 1, 'failed': false, 'notes': []})
            .directions,
        isEmpty);
  });
}
