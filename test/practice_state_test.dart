import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/dark_score_tone.dart';
import 'package:guitarbar/core/score/practice_state.dart';

// 单曲练琴状态（practice_state.dart）：JSON 往返、宽容解析、
// 数量上限与越界夹取。
void main() {
  test('JSON 往返：全字段无损', () {
    final created = DateTime.fromMillisecondsSinceEpoch(1734182400000);
    final state = PracticeState(lastRate: 0.75, lastLoopA: 12.5, lastLoopB: 48)
      ..lastPosSeconds = 30.25
      ..upsertBookmark(const PracticeBookmark(
          name: '前奏 m1–4', loopA: 0, loopB: 24, rate: 0.5))
      ..upsertBookmark(const PracticeBookmark(
          name: '副歌', loopA: 60, loopB: 90, rate: 0.75))
      ..addRecording(PracticeRecording(
          file: 'recordings/rec-1.wav',
          durationMs: 42000,
          loopA: 12.5,
          loopB: 48,
          createdAt: created));

    final back =
        PracticeState.fromJson(state.toJson()); // Map 形态直接解析
    expect(back.lastRate, 0.75);
    expect(back.lastLoopA, 12.5);
    expect(back.lastLoopB, 48);
    expect(back.lastPosSeconds, 30.25);
    expect(back.bookmarks, hasLength(2));
    expect(back.bookmarks[0].name, '前奏 m1–4');
    expect(back.bookmarks[0].loopA, 0);
    expect(back.bookmarks[0].loopB, 24);
    expect(back.bookmarks[0].rate, 0.5);
    expect(back.bookmarks[1].name, '副歌');
    expect(back.recordings, hasLength(1));
    expect(back.recordings[0].file, 'recordings/rec-1.wav');
    expect(back.recordings[0].durationMs, 42000);
    expect(back.recordings[0].loopA, 12.5);
    expect(back.recordings[0].loopB, 48);
    expect(back.recordings[0].createdAt, created);

    // JSON 字符串形态同样可解析。
    final fromStr = PracticeState.fromJson('{"lastRate": 1.5}');
    expect(fromStr.lastRate, 1.5);
  });

  test('损坏 JSON / 类型不对：返回默认值不抛错', () {
    for (final bad in ['{{{not json', '', 'null', '42', '[1,2]', null]) {
      final state = PracticeState.fromJson(bad);
      expect(state.lastRate, 1.0);
      expect(state.lastLoopA, isNull);
      expect(state.lastLoopB, isNull);
      expect(state.lastPosSeconds, isNull);
      expect(state.bookmarks, isEmpty);
      expect(state.recordings, isEmpty);
    }
  });

  test('缺字段回落默认值、类型不对的字段忽略、未知字段跳过、坏条目丢弃', () {
    final state = PracticeState.fromJson({
      'unknownField': 1,
      'lastRate': 'fast', // 类型不对 → 默认 1.0
      'lastLoopA': -3, // 负数夹 0
      'bookmarks': 'nope', // 不是列表 → 空列表
      'recordings': [
        'bad', // 非 Map 条目丢弃
        {'file': 7, 'durationMs': 'x'}, // 字段类型不对回落默认
        {
          'file': 'recordings/rec-2.wav',
          'durationMs': 1000,
          'junk': true, // 未知字段忽略
        },
      ],
    });
    expect(state.lastRate, 1.0);
    expect(state.lastLoopA, 0);
    expect(state.bookmarks, isEmpty);
    expect(state.recordings, hasLength(2));
    expect(state.recordings[0].file, '');
    expect(state.recordings[0].durationMs, 0);
    expect(state.recordings[1].file, 'recordings/rec-2.wav');
    expect(state.recordings[1].durationMs, 1000);
    expect(state.recordings[1].createdAt, isNull);
  });

  test('数量上限：书签最多 4、录音最多 3，超出丢弃', () {
    final manyBookmarks = PracticeState.fromJson({
      'bookmarks': [
        for (var i = 0; i < 6; i++)
          {'name': 'b$i', 'loopA': i, 'loopB': i + 10, 'rate': 1.0},
      ]
    });
    expect(manyBookmarks.bookmarks, hasLength(PracticeState.maxBookmarks));
    expect(manyBookmarks.bookmarks.map((b) => b.name).toList(),
        ['b0', 'b1', 'b2', 'b3'], reason: '保留先出现的 4 个');

    final manyRecordings = PracticeState.fromJson({
      'recordings': [
        for (var i = 0; i < 5; i++) {'file': 'rec-$i.wav', 'durationMs': i},
      ]
    });
    expect(manyRecordings.recordings, hasLength(PracticeState.maxRecordings));
    expect(manyRecordings.recordings.map((r) => r.file).toList(),
        ['rec-0.wav', 'rec-1.wav', 'rec-2.wav']);
  });

  test('数值越界夹取：倍速 0.25–3.0，秒数与时长不为负', () {
    final state = PracticeState.fromJson({
      'lastRate': 99,
      'lastLoopA': -1,
      'lastLoopB': 0.5,
      'bookmarks': [
        {'name': 'x', 'loopA': -5, 'loopB': 10, 'rate': 100},
      ],
      'recordings': [
        {'file': 'r.wav', 'durationMs': -99},
      ],
    });
    expect(state.lastRate, 3.0);
    expect(state.lastLoopA, 0);
    expect(state.lastLoopB, 0.5);
    expect(state.bookmarks.single.loopA, 0);
    expect(state.bookmarks.single.rate, 3.0);
    expect(state.recordings.single.durationMs, 0);

    final slow = PracticeState.fromJson({'lastRate': 0});
    expect(slow.lastRate, 0.25);
  });

  test('超范围数值（Infinity/NaN）不抛错：按缺字段回落默认值（缺陷 4）', () {
    // Map 直传：durationMs 为 Infinity 时旧实现 _clampMs 的 toInt() 抛
    // UnsupportedError，整组练琴状态读不出来。
    final state = PracticeState.fromJson({
      'lastRate': double.infinity,
      'lastLoopA': double.nan,
      'recordings': [
        {'file': 'r.wav', 'durationMs': double.nan, 'createdAt': 1e400},
      ],
    });
    expect(state.lastRate, 1.0);
    expect(state.lastLoopA, isNull);
    expect(state.recordings, hasLength(1));
    expect(state.recordings.single.durationMs, 0);
    expect(state.recordings.single.createdAt, isNull);

    // JSON 字符串路径（页面真实入口）同样不抛错：1e400 解码成 Infinity。
    final fromStr = PracticeState.fromJson(
        '{"lastRate":1.5,"recordings":[{"file":"r.wav","durationMs":1e400}]}');
    expect(fromStr.lastRate, 1.5);
    expect(fromStr.recordings.single.durationMs, 0);
    expect(fromStr.recordings.single.createdAt, isNull);
  });

  test('书签增删改：同名替换、超限丢最旧、按名删除', () {
    final state = PracticeState();
    for (var i = 0; i < 4; i++) {
      state.upsertBookmark(PracticeBookmark(name: 'b$i', loopA: i.toDouble()));
    }
    // 同名替换不增数量。
    state.upsertBookmark(const PracticeBookmark(name: 'b2', loopA: 99));
    expect(state.bookmarks, hasLength(4));
    expect(state.bookmarks[2].loopA, 99);
    // 第 5 个丢最旧。
    state.upsertBookmark(const PracticeBookmark(name: 'b4'));
    expect(state.bookmarks.map((b) => b.name).toList(),
        ['b1', 'b2', 'b3', 'b4']);
    expect(state.removeBookmark('b1'), isTrue);
    expect(state.removeBookmark('不存在'), isFalse);
    expect(state.bookmarks.map((b) => b.name).toList(), ['b2', 'b3', 'b4']);
  });

  test('录音增删：超 3 丢最旧、按文件路径删除', () {
    final state = PracticeState();
    for (var i = 0; i < 4; i++) {
      state.addRecording(PracticeRecording(file: 'recordings/r$i.wav'));
    }
    expect(state.recordings.map((r) => r.file).toList(),
        ['recordings/r1.wav', 'recordings/r2.wav', 'recordings/r3.wav'],
        reason: '保留最近 3 条');
    expect(state.removeRecording('recordings/r2.wav'), isTrue);
    expect(state.removeRecording('recordings/没有.wav'), isFalse);
    expect(state.recordings.map((r) => r.file).toList(),
        ['recordings/r1.wav', 'recordings/r3.wav']);
  });

  test('深色滤色单曲覆盖：缺省 null，非法/越界回落 null，正常值 JSON 往返', () {
    final empty = PracticeState();
    expect(empty.darkTone, isNull);
    expect(empty.darkSoftBrightness, isNull);
    expect(PracticeState.fromJson(empty.toJson()).darkTone, isNull);

    for (final bad in [
      {'darkTone': 'sepia', 'darkSoftBrightness': 0.47},
      {'darkTone': 2, 'darkSoftBrightness': 0.87},
      {'darkTone': '', 'darkSoftBrightness': '0.68'},
      {'darkTone': null, 'darkSoftBrightness': double.infinity},
      {'darkTone': 'bad', 'darkSoftBrightness': double.nan},
    ]) {
      final s = PracticeState.fromJson(bad);
      expect(s.darkTone, isNull, reason: '非法 darkTone 回落 null：$bad');
      expect(s.darkSoftBrightness, isNull,
          reason: '越界/非法 darkSoftBrightness 回落 null：$bad');
    }

    final state = PracticeState(darkTone: 'soft', darkSoftBrightness: 0.75);
    final back = PracticeState.fromJson(state.toJson());
    expect(back.darkTone, 'soft');
    expect(back.darkSoftBrightness, 0.75);
    // 边界值 0.48 / 0.86 合法。
    expect(
        PracticeState.fromJson({'darkSoftBrightness': 0.48})
            .darkSoftBrightness,
        0.48);
    expect(
        PracticeState.fromJson({'darkSoftBrightness': 0.86})
            .darkSoftBrightness,
        0.86);
  });

  test('护眼色彩矩阵：暖黑反色端点与柔光亮度夹持', () {
    List<int> apply(List<double> m, int r, int g, int b) => [
          (m[0] * r + m[1] * g + m[2] * b + m[4]).round(),
          (m[5] * r + m[6] * g + m[7] * b + m[9]).round(),
          (m[10] * r + m[11] * g + m[12] * b + m[14]).round(),
        ];
    expect(apply(darkInvertColorMatrix, 255, 255, 255), [28, 27, 24]);
    expect(apply(darkInvertColorMatrix, 0, 0, 0), [223, 218, 208]);

    final soft = darkSoftPaperColorMatrix(0.68);
    expect(soft[0], closeTo(0.68, 1e-9));
    expect(soft[6], closeTo(0.68 * 0.96, 1e-9));
    expect(soft[12], closeTo(0.68 * 0.89, 1e-9));
    expect(soft[18], 1);
    // 越界夹持 0.48..0.86。
    expect(darkSoftPaperColorMatrix(0.1)[0], closeTo(0.48, 1e-9));
    expect(darkSoftPaperColorMatrix(0.1)[6], closeTo(0.48 * 0.96, 1e-9));
    expect(darkSoftPaperColorMatrix(0.99)[0], closeTo(0.86, 1e-9));
    expect(darkSoftPaperColorMatrix(0.99)[12], closeTo(0.86 * 0.89, 1e-9));
    // 原色不套滤镜。
    expect(darkScoreMatrix(DarkScoreTone.raw, 0.68), isNull);
  });
}
