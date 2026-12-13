import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/practice_timer.dart';

void main() {
  late AppDatabase db;
  late PracticeTimer t;
  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    PracticeTimer.init(db);
    t = PracticeTimer.I;
  });
  tearDown(() => db.close());

  test('不足 30 秒停止：不写打卡，lastStopMessage 提示（防误触）', () async {
    await t.start();
    // 计时阈值测试注入不了假时钟，startedAt 是公开字段，直接回拨即可。
    t.startedAt = DateTime.now().subtract(const Duration(seconds: 5));
    await t.stop();
    expect(await db.select(db.practiceSessions).get(), isEmpty);
    expect(t.lastStopMessage, '练习不足 30 秒，未计入打卡');
  });

  test('满 30 秒停止：正常落库，lastStopMessage 为 null', () async {
    await t.start();
    t.startedAt = DateTime.now().subtract(const Duration(seconds: 31));
    await t.stop();
    final rows = await db.select(db.practiceSessions).get();
    expect(rows, hasLength(1));
    expect(rows.single.durationSeconds, greaterThanOrEqualTo(30));
    expect(t.lastStopMessage, isNull);
  });

  test('关窗自动保存：不足 30 秒也落库（root.dart 停机序列的 note 例外）',
      () async {
    // 字面量与 root.dart 的调用点钉住：漂移会让关窗保存被防误触误拦。
    expect(PracticeTimer.autoSaveNote, '应用关闭时自动保存');
    await t.start();
    t.startedAt = DateTime.now().subtract(const Duration(seconds: 5));
    await t.stop(note: PracticeTimer.autoSaveNote);
    expect(await db.select(db.practiceSessions).get(), hasLength(1));
    expect(t.lastStopMessage, isNull);
  });

  test('再次开始练习后上一轮的提示被清空', () async {
    await t.start();
    t.startedAt = DateTime.now().subtract(const Duration(seconds: 5));
    await t.stop();
    expect(t.lastStopMessage, isNotNull);
    await t.start();
    expect(t.lastStopMessage, isNull);
    await t.stop(note: PracticeTimer.autoSaveNote);
  });

  test('落库失败：计时照样结束并通知，提示没有保存成功', () async {
    await t.start();
    t.startedAt = DateTime.now().subtract(const Duration(minutes: 5));
    // 用触发器让打卡表的写入一律失败，模拟磁盘写不进去。
    await db.customStatement(
        'CREATE TRIGGER reject_insert BEFORE INSERT ON practice_sessions '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END");
    var notified = 0;
    t.addListener(() => notified++);
    await t.stop();
    expect(t.running, isFalse);
    expect(notified, 1);
    expect(t.lastStopMessage, '练习记录没有保存成功，请检查存储空间');
    expect(await db.select(db.practiceSessions).get(), isEmpty);
  });
}
