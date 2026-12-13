import 'dart:math' as math;

import '../data/database.dart';

/// 练习统计纯函数：打卡页与顶栏共用，无 UI 依赖（TDD，test/stats_test.dart）。

DateTime _day(DateTime t) => DateTime(t.year, t.month, t.day);

/// 有练习记录的自然日集合（按 startedAt 归到当天）。
Set<DateTime> practiceDays(List<PracticeSession> rows) =>
    {for (final r in rows) _day(r.startedAt)};

/// 连续练习天数：今天练了从今天倒数，今天没练从昨天倒数，断档即止。
int streakDays(Set<DateTime> days, DateTime today) {
  var d = _day(today);
  if (!days.contains(d)) d = d.subtract(const Duration(days: 1));
  var n = 0;
  while (days.contains(d)) {
    n++;
    d = d.subtract(const Duration(days: 1));
  }
  return n;
}

/// [from, to) 区间内总练习秒数。
int totalSeconds(List<PracticeSession> rows, DateTime from, DateTime to) =>
    rows
        .where((r) => !r.startedAt.isBefore(from) && r.startedAt.isBefore(to))
        .fold(0, (sum, r) => sum + r.durationSeconds);

/// 分钟按自然日聚合。先把一天的秒数加总、再折成分钟——逐条截断会把同
/// 一天两条不足一分钟的记录都算成 0（2026-12-12 用户实测：32 秒 + 49 秒
/// 的两次练习，统计卡片显示今日 1 分钟，热力图却是空的）。当天有记录
/// 但合计不足一分钟的按 1 分钟计：练习满 30 秒就会落库，热力图上不能
/// 显示成没练过。
Map<DateTime, int> minutesPerDay(List<PracticeSession> rows) {
  final seconds = <DateTime, int>{};
  for (final r in rows) {
    final d = _day(r.startedAt);
    seconds[d] = (seconds[d] ?? 0) + r.durationSeconds;
  }
  return {
    for (final e in seconds.entries) e.key: math.max(1, e.value ~/ 60)
  };
}
