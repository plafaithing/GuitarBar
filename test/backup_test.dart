import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/backup.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:path/path.dart' as p;

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Map<String, dynamic> v2Backup({
    List<Map<String, dynamic>>? presets,
    Map<String, dynamic>? settings,
  }) =>
      {
        'version': 2,
        'sessions': [
          {
            'startedAt': 0,
            'endedAt': 60000,
            'durationSeconds': 60,
            'note': null,
          }
        ],
        'presets': presets ??
            [
              {
                'id': 1,
                'name': 'one',
                'notes': 'D2,A2,D3,G3,B3,E4',
                'createdAt': 0,
              }
            ],
        'settings': settings ?? {'a4': '440'},
      };

  Future<void> seedOriginal() async {
    await db.into(db.practiceSessions).insert(PracticeSessionsCompanion.insert(
        startedAt: DateTime(2026, 1, 1, 9),
        endedAt: DateTime(2026, 1, 1, 9, 30),
        durationSeconds: 1800,
        note: const Value('原始记录')));
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '原名', notes: 'D2,A2,D3,G3,B3,E4'));
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'a4', value: '440'));
  }

  Future<void> expectOriginalIntact() async {
    expect((await db.select(db.practiceSessions).get()).single.note, '原始记录');
    expect((await db.select(db.tuningPresets).get()).single.name, '原名');
    expect((await db.select(db.settings).get()).single.value, '440');
  }

  test('导出 → 清空 → 导入，数据一致', () async {
    await db.into(db.practiceSessions).insert(PracticeSessionsCompanion.insert(
        startedAt: DateTime(2026, 10, 25, 9),
        endedAt: DateTime(2026, 10, 25, 9, 30),
        durationSeconds: 1800,
        note: const Value('爬格子')));
    await db.into(db.tuningPresets).insert(
        TuningPresetsCompanion.insert(name: '我的调弦', notes: 'D2,A2,D3,G3,B3,E4'));
    await db.into(db.settings)
        .insertOnConflictUpdate(SettingsCompanion.insert(key: 'a4', value: '435'));

    final json = await exportToJson(db);
    await db.delete(db.practiceSessions).go();
    await db.delete(db.tuningPresets).go();
    await db.delete(db.settings).go();
    await importFromJson(db, json);

    final row = (await db.select(db.practiceSessions).get()).single;
    expect(row.note, '爬格子');
    expect(row.durationSeconds, 1800);
    expect(row.startedAt, DateTime(2026, 10, 25, 9));
    expect(row.endedAt, DateTime(2026, 10, 25, 9, 30));
    expect((await db.select(db.tuningPresets).get()).single.notes, 'D2,A2,D3,G3,B3,E4');
    expect((await db.select(db.settings).get()).single.value, '435');
  });

  test('导出排除识谱模型 key（apiKey 不入备份）', () async {
    // 识谱模块已移除；老库 settings 仍可能残留这一行（含明文密钥）。
    await db.into(db.settings).insertOnConflictUpdate(SettingsCompanion.insert(
        key: 'visionModels',
        value: jsonEncode([
          {'id': 'a', 'apiKey': 'secret-key'}
        ])));
    await db.into(db.settings)
        .insertOnConflictUpdate(SettingsCompanion.insert(key: 'a4', value: '435'));

    final json = await exportToJson(db);
    final settings = json['settings'] as Map;
    expect(settings.containsKey('visionModels'), isFalse);
    expect(settings.containsKey('a4'), isTrue);
  });

  // ---- R02：v2 稳定 id / 当前调弦 / 校验 / 快照 ----

  test('R02 v2 往返：预设 id 稳定，当前自定义调弦命中并可继续编辑', () async {
    final s = TuningState(db);
    await s.load();
    final t = await s.addCustom('one', ['C2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await s.select(t);

    final json = await exportToJson(db);
    expect(json['version'], 2);
    final preset = (json['presets'] as List).single as Map;
    expect(preset['id'], 1);
    expect(preset['name'], 'one');
    expect(preset['notes'], 'C2,A2,D3,G3,B3,E4');
    expect(preset['createdAt'], isA<int>());

    final report = await importFromJson(db, json);
    expect(report.currentFallback, isFalse);

    final fresh = TuningState(db);
    await fresh.load();
    expect(fresh.custom.single.id, 'custom-1');
    expect(fresh.current.id, 'custom-1');
    expect(fresh.current.name, 'one');
    // 恢复后立即改名：内存与库一致（不再出现改内存、库没变）。
    await fresh.updateCustom(fresh.custom.single, name: 'changed');
    expect(fresh.custom.single.name, 'changed');
    expect((await db.select(db.tuningPresets).get()).single.name, 'changed');
  });

  test('R02 v2 异库同编号 + 不连续 id：显式 id 重建，当前调弦仍命中', () async {
    final src = AppDatabase(NativeDatabase.memory());
    addTearDown(src.close);
    await src.into(src.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: 'a', notes: 'D2,A2,D3,G3,B3,E4'));
    await src.into(src.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: 'gone', notes: 'C2,A2,D3,G3,B3,E4'));
    await src.into(src.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: 'c', notes: 'E2,A2,D3,G3,B3,F#4'));
    // 删除中间一条造成 id 不连续（1, 3）。
    await (src.delete(src.tuningPresets)..where((t) => t.id.equals(2))).go();
    await src.into(src.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'currentTuning', value: 'custom-3'));
    final json = await exportToJson(src);

    // 目标库已有同编号（1、2）的旧记录。
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '陈旧1', notes: 'C2,A2,D3,G3,B3,E4'));
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '陈旧2', notes: 'D2,A2,D3,G3,B3,E4'));

    final report = await importFromJson(db, json);
    expect(report.currentFallback, isFalse);
    final rows = await db.select(db.tuningPresets).get();
    expect(rows.map((r) => r.id), [1, 3]);
    expect(rows.map((r) => r.name), ['a', 'c']);
    final fresh = TuningState(db);
    await fresh.load();
    expect(fresh.current.id, 'custom-3');
    expect(fresh.current.name, 'c');
  });

  test('R02 v1 旧备份：currentTuning 指向 custom-N 无法判断 → 回退标准并标记', () async {
    await seedOriginal();
    final json = <String, dynamic>{
      'version': 1,
      'sessions': [
        {
          'startedAt': 0,
          'endedAt': 60000,
          'durationSeconds': 60,
          'note': '旧记录',
        }
      ],
      'presets': [
        {'name': 'one', 'notes': 'C2,A2,D3,G3,B3,E4', 'createdAt': 123}
      ],
      'settings': {'currentTuning': 'custom-1', 'a4': '432'},
    };
    final report = await importFromJson(db, json);
    expect(report.currentFallback, isTrue);
    final settings = {
      for (final s in await db.select(db.settings).get()) s.key: s.value
    };
    expect(settings['currentTuning'], isNull, reason: '不能碰巧对上新建的 custom-1');
    expect(settings['a4'], '432');
    final s = TuningState(db);
    await s.load();
    expect(s.current.name, 'Standard');
    expect(s.custom.single.name, 'one');
    expect(s.custom.single.id, startsWith('custom-'));
  });

  test('R02 v1 旧备份：currentTuning 指向内置 id 可保留', () async {
    final json = <String, dynamic>{
      'version': 1,
      'sessions': [],
      'presets': [
        {'name': 'one', 'notes': 'C2,A2,D3,G3,B3,E4'}
      ],
      'settings': {'currentTuning': 'builtin-Drop D'},
    };
    final report = await importFromJson(db, json);
    expect(report.currentFallback, isFalse);
    final s = TuningState(db);
    await s.load();
    expect(s.current.name, 'Drop D');
  });

  test('R02 v2 备份 currentTuning 指向不在备份里的自定义预设 → 回退并标记', () async {
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: 'one', notes: 'C2,A2,D3,G3,B3,E4'));
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'currentTuning', value: 'custom-9'));
    final json = await exportToJson(db);
    final report = await importFromJson(db, json);
    expect(report.currentFallback, isTrue);
    expect(
        await (db.select(db.settings)
              ..where((t) => t.key.equals('currentTuning')))
            .getSingleOrNull(),
        isNull);
    final s = TuningState(db);
    await s.load();
    expect(s.current.name, 'Standard');
  });

  test('R02 备份缺少 currentTuning 键：标记为回退（恢复后会回到标准调弦）', () async {
    final report = await importFromJson(
        db,
        v2Backup(presets: [
          {'id': 1, 'name': 'one', 'notes': 'C2,A2,D3,G3,B3,E4'}
        ]));
    expect(report.currentFallback, isTrue);
  });

  test('R02 坏音名拒绝（中文原因），原数据不变', () async {
    await seedOriginal();
    final bad = v2Backup(presets: [
      {'id': 1, 'name': '坏', 'notes': 'D2,A2,D3,G3,B3,X4'}
    ]);
    await expectLater(
        importFromJson(db, bad),
        throwsA(isA<FormatException>().having(
            (e) => e.message, 'message', contains('无法解析'))));
    await expectOriginalIntact();
  });

  test('R02 非六音拒绝（中文原因），原数据不变', () async {
    await seedOriginal();
    final bad = v2Backup(presets: [
      {'id': 1, 'name': '五音', 'notes': 'D2,A2,D3,G3,B3'}
    ]);
    await expectLater(
        importFromJson(db, bad),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('6 个'))));
    await expectOriginalIntact();
  });

  test('R02 音域越界（MIDI 28–88 外）拒绝，原数据不变', () async {
    await seedOriginal();
    for (final notes in [
      'E2,A2,D3,G3,B3,F6', // F6 = MIDI 89
      'B0,A2,D3,G3,B3,E4', // B0 = MIDI 23
    ]) {
      final bad = v2Backup(presets: [
        {'id': 1, 'name': '越界', 'notes': notes}
      ]);
      await expectLater(
          importFromJson(db, bad),
          throwsA(isA<FormatException>().having(
              (e) => e.message, 'message', contains('合法范围'))));
      await expectOriginalIntact();
    }
  });

  test('R02 字段类型错误 / 版本不支持拒绝，原数据不变', () async {
    await seedOriginal();
    // sessions 字段类型错
    final badSession = <String, dynamic>{
      'version': 2,
      'sessions': [
        {'startedAt': 'not-int', 'endedAt': 1, 'durationSeconds': 1}
      ],
      'presets': [],
      'settings': {},
    };
    await expectLater(
        importFromJson(db, badSession),
        throwsA(isA<FormatException>().having(
            (e) => e.message, 'message', contains('打卡记录'))));
    // settings 值类型错
    await expectLater(
        importFromJson(db, v2Backup(settings: {'a4': 440})),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('设置项'))));
    // v2 缺 id
    await expectLater(
        importFromJson(
            db,
            v2Backup(presets: [
              {'name': '无id', 'notes': 'D2,A2,D3,G3,B3,E4'}
            ])),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('id'))));
    // 不支持的版本
    await expectLater(
        importFromJson(db, {...v2Backup(), 'version': 3}),
        throwsA(isA<ArgumentError>()
            .having((e) => e.message, 'message', contains('备份版本'))));
    await expectOriginalIntact();
  });

  test('R02 导入事务中断（SQLite 触发器）整体回滚，原数据不变', () async {
    await seedOriginal();
    await db.customStatement(
        "CREATE TRIGGER block_preset_ins BEFORE INSERT ON tuning_presets "
        "BEGIN SELECT RAISE(ABORT, 'simulated'); END;");
    await expectLater(importFromJson(db, v2Backup()), throwsA(anything));
    await expectOriginalIntact();
  });

  test('R02 导入前写恢复前快照（v2），返回快照文件名', () async {
    await seedOriginal();
    final root = await Directory.systemTemp.createTemp('gb-snapshot-test-');
    addTearDown(() => root.deleteSync(recursive: true));
    final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final parsed = parseBackupJson(v2Backup(settings: {'a4': '432'}));

    final report =
        await importJsonWithSnapshot(db, parsed, dataRoot: root, now: now);
    const name = 'backup-prerestore-1700000000000.json';
    expect(report.snapshotName, name);
    final file = File(p.join(root.path, name));
    expect(file.existsSync(), isTrue);
    final snap = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    expect(snap['version'], 2);
    expect((snap['presets'] as List).single['name'], '原名');
    expect((snap['sessions'] as List).single['note'], '原始记录');
    // 快照之后数据已替换。
    expect((await db.select(db.settings).get()).single.value, '432');
  });

  test('R02 快照写失败中止导入，原数据不动', () async {
    await seedOriginal();
    final root = await Directory.systemTemp.createTemp('gb-snapshot-fail-');
    addTearDown(() => root.deleteSync(recursive: true));
    final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    // 目标文件位置被同名目录占住 → 写文件必失败。
    Directory(p.join(root.path, 'backup-prerestore-1700000000000.json'))
        .createSync();
    final parsed = parseBackupJson(v2Backup(settings: {'a4': '432'}));
    await expectLater(
        importJsonWithSnapshot(db, parsed, dataRoot: root, now: now),
        throwsA(isA<FileSystemException>()));
    await expectOriginalIntact();
  });

  test('R02 updateCustom / deleteCustom 零行时重载并抛错，内存不跟库分叉', () async {
    final s = TuningState(db);
    await s.load();
    final t = await s.addCustom('one', ['D2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await s.select(t);
    // 模拟别处把记录删掉（例如恢复替换）。
    await db.delete(db.tuningPresets).go();
    await expectLater(
        s.updateCustom(t, name: 'changed'),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('已不存在'))));
    expect(s.custom, isEmpty);
    expect(s.current.name, 'Standard');
    expect(await db.select(db.tuningPresets).get(), isEmpty);

    final t2 = await s.addCustom('two', ['C2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await db.delete(db.tuningPresets).go();
    await expectLater(
        s.deleteCustom(t2),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('已不存在'))));
    expect(s.custom, isEmpty);
    expect(s.current.name, 'Standard');
  });
}
