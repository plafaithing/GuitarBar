import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

// 模拟 drift text 模式写入 local DateTime 的格式：ISO8601 + 时区偏移后缀
// （drift 读取时对带偏移的值按 parse(...).toLocal() 还原，见 drift mapping.dart）
String _isoLocal(DateTime d) {
  final off = d.timeZoneOffset;
  final sign = off.isNegative ? '-' : '+';
  final h = off.inHours.abs().toString().padLeft(2, '0');
  final m = (off.inMinutes.abs() % 60).toString().padLeft(2, '0');
  return '${d.toIso8601String()}$sign$h:$m';
}

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('打卡增删改查', () async {
    final id = await db.into(db.practiceSessions).insert(PracticeSessionsCompanion.insert(
        startedAt: DateTime(2026, 10, 25, 9),
        endedAt: DateTime(2026, 10, 25, 9, 30),
        durationSeconds: 1800));
    final rows = await db.select(db.practiceSessions).get();
    expect(rows.single.id, id);
    expect(rows.single.durationSeconds, 1800);
    await (db.update(db.practiceSessions)..where((t) => t.id.equals(id)))
        .write(const PracticeSessionsCompanion(durationSeconds: Value(2400)));
    expect((await db.select(db.practiceSessions).get()).single.durationSeconds, 2400);
    await (db.delete(db.practiceSessions)..where((t) => t.id.equals(id))).go();
    expect(await db.select(db.practiceSessions).get(), isEmpty);
  });

  test('自定义调弦预设', () async {
    await db.into(db.tuningPresets).insert(
        TuningPresetsCompanion.insert(name: '我的调弦', notes: 'D2,A2,D3,G3,B3,E4'));
    final rows = await db.select(db.tuningPresets).get();
    expect(rows.single.name, '我的调弦');
    await (db.update(db.tuningPresets)..where((t) => t.id.equals(rows.single.id)))
        .write(TuningPresetsCompanion(name: const Value('改名')));
    expect((await db.select(db.tuningPresets).get()).single.name, '改名');
    await (db.delete(db.tuningPresets)..where((t) => t.id.equals(rows.single.id))).go();
    expect(await db.select(db.tuningPresets).get(), isEmpty);
  });

  test('设置 upsert', () async {
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'a4', value: '440'));
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'a4', value: '435'));
    final row = await (db.select(db.settings)..where((t) => t.key.equals('a4'))).getSingle();
    expect(row.value, '435');
  });

  // —— Scores 表（二期 M1）——
  test('scores 表：插入与默认值', () async {
    final db = AppDatabase(NativeDatabase.memory());
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '测试曲', sourceType: 'image', sourcePath: 'scores/1/source.jpg'));
    final row = await (db.select(db.scores)..where((s) => s.id.equals(id)))
        .getSingle();
    expect(row.title, '测试曲');
    expect(row.sourceType, 'image');
    expect(row.sourcePath, 'scores/1/source.jpg');
    expect(row.irJson, isNull); // 未识谱
    expect(row.tuning, isNull);
    expect(row.createdAt, isNotNull);
    expect(row.updatedAt, isNotNull);
    await db.close();
  });

  // —— v1→v2 迁移（二期 M1 审查修复）——
  test('v1→v2 迁移：旧数据保留与新表创建', () async {
    // 手写 v1 fixture 库：datetime 列按项目 store_date_time_values_as_text: true
    // 以 TEXT（ISO8601 字符串）形态建列与写值
    final tempDir = await Directory.systemTemp.createTemp('guitarbar_mig_test');
    // tearDown 逆序执行：先关闭 drift 库（后注册），再删除临时目录（先注册）
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final fixturePath = p.join(tempDir.path, 'guitarbar.sqlite');
    final startedAt = DateTime(2026, 10, 25, 9);
    final endedAt = DateTime(2026, 10, 25, 9, 30);
    final presetCreatedAt = DateTime(2026, 1, 1);

    final raw = sqlite3.open(fixturePath);
    raw.execute('CREATE TABLE IF NOT EXISTS "practice_sessions" '
        '("id" INTEGER PRIMARY KEY AUTOINCREMENT, "started_at" TEXT NOT NULL, '
        '"ended_at" TEXT NOT NULL, "duration_seconds" INTEGER NOT NULL, "note" TEXT NULL)');
    raw.execute('CREATE TABLE IF NOT EXISTS "tuning_presets" '
        '("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL, '
        '"notes" TEXT NOT NULL, "created_at" TEXT NOT NULL)');
    raw.execute('CREATE TABLE IF NOT EXISTS "settings" '
        '("key" TEXT NOT NULL PRIMARY KEY, "value" TEXT NOT NULL)');
    raw.execute(
        'INSERT INTO practice_sessions (started_at, ended_at, duration_seconds, note) '
        'VALUES (?, ?, ?, ?)',
        [_isoLocal(startedAt), _isoLocal(endedAt), 1800, '第一次练习']);
    raw.execute('INSERT INTO tuning_presets (name, notes, created_at) VALUES (?, ?, ?)',
        ['标准调弦', 'E2,A2,D3,G3,B3,E4', _isoLocal(presetCreatedAt)]);
    raw.execute('INSERT INTO settings (key, value) VALUES (?, ?)', ['a4', '440']);
    raw.execute('PRAGMA user_version = 1');
    raw.close();

    final db = AppDatabase(NativeDatabase(File(fixturePath)));
    addTearDown(db.close);

    // ① 三张旧表数据完整可读
    final session = await db.select(db.practiceSessions).getSingle();
    expect(session.startedAt, startedAt);
    expect(session.endedAt, endedAt);
    expect(session.durationSeconds, 1800);
    expect(session.note, '第一次练习');
    final preset = await db.select(db.tuningPresets).getSingle();
    expect(preset.name, '标准调弦');
    expect(preset.notes, 'E2,A2,D3,G3,B3,E4');
    expect(preset.createdAt, presetCreatedAt);
    final setting = await db.select(db.settings).getSingle();
    expect(setting.key, 'a4');
    expect(setting.value, '440');

    // ② scores 表已由迁移创建
    expect(await db.select(db.scores).get(), isEmpty);

    // ③ 迁移后可写入 Score
    final scoreId = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '迁移后新曲', sourceType: 'image', sourcePath: 'scores/1/source.jpg'));
    final score =
        await (db.select(db.scores)..where((s) => s.id.equals(scoreId))).getSingle();
    expect(score.title, '迁移后新曲');
  });

  // —— v2→v3 迁移（2026-11-03 noteUrl 列；dsh 复测 P2-5：真实用户路径）——
  test('v2→v3 迁移：scores 行保留且 noteUrl 列可用', () async {
    final tempDir = await Directory.systemTemp.createTemp('guitarbar_mig_v3');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final fixturePath = p.join(tempDir.path, 'guitarbar.sqlite');
    // v2 形态 fixture：scores 表无 note_url 列（v2 用户库的真实结构）。
    final raw = sqlite3.open(fixturePath);
    raw.execute('CREATE TABLE "scores" '
        '("id" INTEGER PRIMARY KEY AUTOINCREMENT, "title" TEXT NOT NULL, '
        '"source_type" TEXT NOT NULL, "source_path" TEXT NOT NULL, '
        '"ir_json" TEXT NULL, "tuning" TEXT NULL, '
        '"created_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL)');
    raw.execute(
        'INSERT INTO scores (title, source_type, source_path, created_at, updated_at) '
        'VALUES (?, ?, ?, ?, ?)',
        ['旧曲', 'gtp', 'scores/1/source.gpx', _isoLocal(DateTime(2026, 11, 1)),
         _isoLocal(DateTime(2026, 11, 1))]);
    raw.execute('PRAGMA user_version = 2');
    raw.close();

    final db = AppDatabase(NativeDatabase(File(fixturePath)));
    addTearDown(db.close);

    // ① 旧行保留
    final row = await db.select(db.scores).getSingle();
    expect(row.title, '旧曲');
    expect(row.noteUrl, isNull); // 补列后默认 null
    // ② 新列可写（迁移目的）
    await (db.update(db.scores)..where((s) => s.id.equals(row.id)))
        .write(const ScoresCompanion(noteUrl: Value('https://example.com')));
    final after = await db.select(db.scores).getSingle();
    expect(after.noteUrl, 'https://example.com');
  });

  // —— v4→v5 迁移（2026-12-11：置顶常练 + 最近打开时间两列）——
  test('v4→v5 迁移：旧行默认不置顶、未打开，原有数据无损', () async {
    final tempDir = await Directory.systemTemp.createTemp('guitarbar_mig_v5');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final fixturePath = p.join(tempDir.path, 'guitarbar.sqlite');
    // v4 形态 fixture：scores 表已有 note_url、deleted_at，还没有
    // pinned、last_opened_at。时间列带默认值，与 drift 建表时一致。
    final raw = sqlite3.open(fixturePath);
    raw.execute('CREATE TABLE "scores" ('
        '"id" INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, '
        '"title" TEXT NOT NULL, "source_type" TEXT NOT NULL, '
        '"source_path" TEXT NOT NULL, "ir_json" TEXT NULL, '
        '"tuning" TEXT NULL, "note_url" TEXT NULL, "deleted_at" TEXT NULL, '
        '"created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"updated_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)');
    raw.execute('INSERT INTO scores (title, source_type, source_path, ir_json, '
        'tuning, deleted_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        ['正常曲', 'gtp', 'scores/1/source.gpx', '{"measures":[]}',
         'E2,A2,D3,G3,B3,E4', null, _isoLocal(DateTime(2026, 11, 1)),
         _isoLocal(DateTime(2026, 11, 1))]);
    raw.execute('INSERT INTO scores (title, source_type, source_path, '
        'deleted_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)',
        ['回收站里的曲', 'pdf', 'scores/2/source.pdf',
         _isoLocal(DateTime(2026, 12, 1)), _isoLocal(DateTime(2026, 11, 2)),
         _isoLocal(DateTime(2026, 11, 2))]);
    raw.execute('PRAGMA user_version = 4');
    raw.close();

    final db = AppDatabase(NativeDatabase(File(fixturePath)));
    addTearDown(db.close);

    final rows = await db.select(db.scores).get();
    expect(rows.length, 2);
    final kept = rows.firstWhere((r) => r.title == '正常曲');
    // ① 新列的默认值：不置顶、从未打开。
    expect(kept.pinned, isFalse);
    expect(kept.lastOpenedAt, isNull);
    // ② 既有数据原样保留（含识谱结果、调弦、回收站状态）。
    expect(kept.irJson, '{"measures":[]}');
    expect(kept.tuning, 'E2,A2,D3,G3,B3,E4');
    expect(kept.deletedAt, isNull);
    final recycled = rows.firstWhere((r) => r.title == '回收站里的曲');
    expect(recycled.deletedAt, DateTime(2026, 12, 1));
    expect(recycled.pinned, isFalse);

    // ③ 新列可写（迁移目的）。
    final opened = DateTime(2026, 12, 11, 16);
    await (db.update(db.scores)..where((s) => s.id.equals(kept.id))).write(
        ScoresCompanion(pinned: const Value(true), lastOpenedAt: Value(opened)));
    final after = await (db.select(db.scores)..where((s) => s.id.equals(kept.id)))
        .getSingle();
    expect(after.pinned, isTrue);
    expect(after.lastOpenedAt, opened);

    // ④ 迁移后新插入的曲谱同样带默认值。
    final newId = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '新曲', sourceType: 'image', sourcePath: 'scores/3/source.jpg'));
    final fresh = await (db.select(db.scores)..where((s) => s.id.equals(newId)))
        .getSingle();
    expect(fresh.pinned, isFalse);
    expect(fresh.lastOpenedAt, isNull);
  });

  test('v4→v5 升级做到一半中断（只加了 pinned 列）：下次启动能接着完成', () async {
    final tempDir = await Directory.systemTemp.createTemp('guitarbar_mig_v5b');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final fixturePath = p.join(tempDir.path, 'guitarbar.sqlite');
    final raw = sqlite3.open(fixturePath);
    raw.execute('CREATE TABLE "scores" ('
        '"id" INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, '
        '"title" TEXT NOT NULL, "source_type" TEXT NOT NULL, '
        '"source_path" TEXT NOT NULL, "ir_json" TEXT NULL, '
        '"tuning" TEXT NULL, "note_url" TEXT NULL, "deleted_at" TEXT NULL, '
        '"created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"updated_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        // 上次升级已经加上、但没来得及记下新版本号的那一列。
        '"pinned" INTEGER NOT NULL DEFAULT 0)');
    raw.execute('INSERT INTO scores (title, source_type, source_path) '
        'VALUES (?, ?, ?)', ['中断前的曲', 'gtp', 'scores/1/source.gpx']);
    raw.execute('PRAGMA user_version = 4');
    raw.close();

    final db = AppDatabase(NativeDatabase(File(fixturePath)));
    addTearDown(db.close);
    final row = (await db.select(db.scores).get()).single;
    expect(row.title, '中断前的曲');
    expect(row.pinned, isFalse);
    expect(row.lastOpenedAt, isNull, reason: '缺的那一列在这次补上');
  });

  // —— v5→v6 迁移（2026-12-14 V1.4：capo/bpm/practiceStateJson 三列）——
  test('v5→v6 迁移：旧行数据不变，新列为空且可写', () async {
    final tempDir = await Directory.systemTemp.createTemp('guitarbar_mig_v6');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final fixturePath = p.join(tempDir.path, 'guitarbar.sqlite');
    // v5 形态 fixture：scores 表已有 pinned、last_opened_at，还没有
    // capo、bpm、practice_state_json。
    final raw = sqlite3.open(fixturePath);
    raw.execute('CREATE TABLE "scores" ('
        '"id" INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, '
        '"title" TEXT NOT NULL, "source_type" TEXT NOT NULL, '
        '"source_path" TEXT NOT NULL, "ir_json" TEXT NULL, '
        '"tuning" TEXT NULL, "note_url" TEXT NULL, "deleted_at" TEXT NULL, '
        '"created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"updated_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"pinned" INTEGER NOT NULL DEFAULT 0, '
        '"last_opened_at" TEXT NULL)');
    raw.execute('INSERT INTO scores (title, source_type, source_path, ir_json, '
        'tuning, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
        ['旧曲', 'gtp', 'scores/1/source.gpx', '{"measures":[]}',
         'E2,A2,D3,G3,B3,E4', _isoLocal(DateTime(2026, 12, 1)),
         _isoLocal(DateTime(2026, 12, 1))]);
    raw.execute('PRAGMA user_version = 5');
    raw.close();

    final db = AppDatabase(NativeDatabase(File(fixturePath)));
    addTearDown(db.close);

    final row = await db.select(db.scores).getSingle();
    // ① 旧行数据原样保留。
    expect(row.title, '旧曲');
    expect(row.irJson, '{"measures":[]}');
    expect(row.tuning, 'E2,A2,D3,G3,B3,E4');
    // ② 新列默认空。
    expect(row.capo, isNull);
    expect(row.bpm, isNull);
    expect(row.practiceStateJson, isNull);

    // ③ 新列可写（迁移目的）。
    await (db.update(db.scores)..where((s) => s.id.equals(row.id))).write(
        const ScoresCompanion(
            capo: Value(2), bpm: Value(96), practiceStateJson: Value('{}')));
    final after = await db.select(db.scores).getSingle();
    expect(after.capo, 2);
    expect(after.bpm, 96);
    expect(after.practiceStateJson, '{}');
  });

  test('v5→v6 升级做到一半中断（只加了 capo 列）：下次启动能接着完成', () async {
    final tempDir = await Directory.systemTemp.createTemp('guitarbar_mig_v6b');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final fixturePath = p.join(tempDir.path, 'guitarbar.sqlite');
    final raw = sqlite3.open(fixturePath);
    raw.execute('CREATE TABLE "scores" ('
        '"id" INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, '
        '"title" TEXT NOT NULL, "source_type" TEXT NOT NULL, '
        '"source_path" TEXT NOT NULL, "ir_json" TEXT NULL, '
        '"tuning" TEXT NULL, "note_url" TEXT NULL, "deleted_at" TEXT NULL, '
        '"created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"updated_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"pinned" INTEGER NOT NULL DEFAULT 0, '
        '"last_opened_at" TEXT NULL, '
        // 上次升级已经加上、但没来得及记下新版本号的那一列。
        '"capo" INTEGER NULL)');
    raw.execute('INSERT INTO scores (title, source_type, source_path) '
        'VALUES (?, ?, ?)', ['中断前的曲', 'gtp', 'scores/1/source.gpx']);
    raw.execute('PRAGMA user_version = 5');
    raw.close();

    final db = AppDatabase(NativeDatabase(File(fixturePath)));
    addTearDown(db.close);
    final row = (await db.select(db.scores).get()).single;
    expect(row.title, '中断前的曲');
    expect(row.capo, isNull);
    expect(row.bpm, isNull, reason: '缺的那两列在这次补上');
    expect(row.practiceStateJson, isNull);
  });

  test('v6→v7 迁移：合集两表建立、旧曲谱无损（2026-12-16 合集规格）', () async {
    final tempDir = await Directory.systemTemp.createTemp('guitarbar_mig_v7');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final fixturePath = p.join(tempDir.path, 'guitarbar.sqlite');
    // v6 形态 fixture：scores已含全部 V1.4 列，尚无合集表。
    final raw = sqlite3.open(fixturePath);
    raw.execute('CREATE TABLE "scores" ('
        '"id" INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, '
        '"title" TEXT NOT NULL, "source_type" TEXT NOT NULL, '
        '"source_path" TEXT NOT NULL, "ir_json" TEXT NULL, '
        '"tuning" TEXT NULL, "note_url" TEXT NULL, "deleted_at" TEXT NULL, '
        '"created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"updated_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, '
        '"pinned" INTEGER NOT NULL DEFAULT 0, "last_opened_at" TEXT NULL, '
        '"capo" INTEGER NULL, "bpm" INTEGER NULL, '
        '"practice_state_json" TEXT NULL)');
    raw.execute('INSERT INTO scores (title, source_type, source_path) '
        'VALUES (?, ?, ?)', ['旧曲', 'gtp', 'scores/1/source.gpx']);
    raw.execute('PRAGMA user_version = 6');
    raw.close();

    final db = AppDatabase(NativeDatabase(File(fixturePath)));
    addTearDown(db.close);
    // 旧行保留。
    expect((await db.select(db.scores).getSingle()).title, '旧曲');
    // 合集表可写可读。
    final cid = await db.into(db.scoreCollections).insert(
        ScoreCollectionsCompanion.insert(name: '热手基本功'));
    await db.into(db.scoreCollectionItems).insert(
        ScoreCollectionItemsCompanion.insert(collectionId: cid, scoreId: 1));
    expect((await db.select(db.scoreCollections).getSingle()).name, '热手基本功');
    expect((await db.select(db.scoreCollectionItems).getSingle()).scoreId, 1);
  });
}
