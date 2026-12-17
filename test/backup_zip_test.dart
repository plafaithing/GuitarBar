import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/backup.dart';
import 'package:guitarbar/data/database.dart';
import 'package:path/path.dart' as p;

/// 整库归档（zip）导出/导入的纯函数测试：库快照 + 曲谱文件全量恢复，
/// 且识谱模型配置行（老库残留，含明文密钥）不入包。
void main() {
  late AppDatabase db;
  late Directory dataRoot;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    dataRoot = await Directory.systemTemp.createTemp('gb-zip-test-');
  });
  tearDown(() async {
    await db.close();
    dataRoot.deleteSync(recursive: true);
  });

  Future<int> seed() async {
    await db.into(db.practiceSessions).insert(
        PracticeSessionsCompanion.insert(
            startedAt: DateTime(2026, 12, 1, 20),
            endedAt: DateTime(2026, 12, 1, 20, 30),
            durationSeconds: 1800,
            note: const Value('爬格子')));
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '我的调弦', notes: 'D2,A2,D3,G3,B3,E4'));
    await db.into(db.settings)
        .insertOnConflictUpdate(SettingsCompanion.insert(key: 'a4', value: '435'));
    await db.into(db.settings).insertOnConflictUpdate(SettingsCompanion.insert(
        key: 'visionModels',
        value: jsonEncode([
          {'id': 'a', 'apiKey': 'secret-key'}
        ])));
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: 'Bluebird', sourceType: 'gtp', sourcePath: ''));
    await (db.update(db.scores)..where((s) => s.id.equals(id))).write(
        ScoresCompanion(
            sourcePath: Value('scores/$id/source.gpx'),
            capo: const Value(2),
            bpm: const Value(96)));
    final dir = Directory(p.join(dataRoot.path, 'scores', '$id'))
      ..createSync(recursive: true);
    File(p.join(dir.path, 'source.gpx')).writeAsBytesSync([9, 9, 9]);
    File(p.join(dir.path, 'page-001.png')).writeAsBytesSync([1, 2, 3, 4]);
    // 干录草稿（V1.4）：随曲谱目录一起备份/恢复。
    final recDir = Directory(p.join(dir.path, 'recordings'))..createSync();
    File(p.join(recDir.path, 'rec-1.wav')).writeAsBytesSync([5, 6, 7]);
    return id;
  }

  test('导出 → 暂存 → 应用：数据与文件完整恢复，识谱配置行剔除', () async {
    final id = await seed();
    final zip = await buildArchive(db, dataRoot: dataRoot);

    final entries = ZipDecoder()
        .decodeBytes(zip)
        .files
        .where((f) => f.isFile)
        .map((f) => f.name)
        .toList();
    expect(entries, contains('guitarbar.sqlite'));
    expect(entries, containsAll(<String>[
      'scores/$id/source.gpx',
      'scores/$id/page-001.png',
      'scores/$id/recordings/rec-1.wav',
    ]));

    final dest = await Directory.systemTemp.createTemp('gb-zip-restore-');
    addTearDown(() => dest.deleteSync(recursive: true));
    await restoreArchive(zip, dataRoot: dest);

    // restoreArchive 只暂存：正式位置保持原样，incoming 就位。
    expect(File(p.join(dest.path, 'guitarbar.sqlite')).existsSync(), isFalse);
    expect(Directory(p.join(dest.path, 'scores')).existsSync(), isFalse);
    final incomingDbPath = p.join(dest.path, 'guitarbar.sqlite.incoming');
    expect(File(incomingDbPath).existsSync(), isTrue);
    expect(
        File(p.join(dest.path, 'scores.incoming', '$id', 'source.gpx'))
            .readAsBytesSync(),
        [9, 9, 9]);
    expect(
        File(p.join(dest.path, 'scores.incoming', '$id', 'page-001.png'))
            .readAsBytesSync(),
        [1, 2, 3, 4]);

    final incomingDb = AppDatabase(NativeDatabase(File(incomingDbPath)));
    final session =
        (await incomingDb.select(incomingDb.practiceSessions).get()).single;
    expect(session.note, '爬格子');
    expect(session.durationSeconds, 1800);
    expect((await incomingDb.select(incomingDb.tuningPresets).get()).single.notes,
        'D2,A2,D3,G3,B3,E4');
    // 识谱模型行已从快照剔除，其余设置原样保留。
    final settings = await incomingDb.select(incomingDb.settings).get();
    expect([for (final s in settings) s.key], ['a4']);
    expect(
        (await incomingDb.select(incomingDb.scores).get()).single.title,
        'Bluebird');
    // 新列（V1.4）随库快照走。
    final incomingScore =
        (await incomingDb.select(incomingDb.scores).get()).single;
    expect(incomingScore.capo, 2);
    expect(incomingScore.bpm, 96);
    // Windows 上换名前必须先关掉连接。
    await incomingDb.close();

    await applyPendingRestore(dest);
    expect(File(p.join(dest.path, 'guitarbar.sqlite')).existsSync(), isTrue);
    expect(
        File(p.join(dest.path, 'scores', '$id', 'source.gpx'))
            .readAsBytesSync(),
        [9, 9, 9]);
    expect(
        File(p.join(dest.path, 'scores', '$id', 'page-001.png'))
            .readAsBytesSync(),
        [1, 2, 3, 4]);
    expect(
        File(p.join(dest.path, 'scores', '$id', 'recordings', 'rec-1.wav'))
            .readAsBytesSync(),
        [5, 6, 7]);
    // 暂存位已清空。
    expect(File(p.join(dest.path, 'guitarbar.sqlite.incoming')).existsSync(),
        isFalse);
    expect(Directory(p.join(dest.path, 'scores.incoming')).existsSync(),
        isFalse);
  });

  test('应用暂存时把现有数据留底，restoreArchive 不动正在使用的数据', () async {
    await seed();
    final zip = await buildArchive(db, dataRoot: dataRoot);
    final dest = await Directory.systemTemp.createTemp('gb-zip-restore-');
    addTearDown(() => dest.deleteSync(recursive: true));
    // 预置旧数据。
    File(p.join(dest.path, 'guitarbar.sqlite')).writeAsBytesSync([1]);
    final oldFile = File(p.join(dest.path, 'scores', 'old', 'keep.txt'))
      ..createSync(recursive: true);
    oldFile.writeAsBytesSync([8]);

    await restoreArchive(zip, dataRoot: dest);

    // 暂存阶段不删不覆盖：旧库与旧曲谱原样保留。
    expect(File(p.join(dest.path, 'guitarbar.sqlite')).readAsBytesSync(), [1]);
    expect(
        File(p.join(dest.path, 'scores', 'old', 'keep.txt')).readAsBytesSync(),
        [8]);

    await applyPendingRestore(dest);

    // 旧数据完整留底。
    final backups = dest
        .listSync()
        .whereType<Directory>()
        .where((d) => p.basename(d.path).startsWith('backup-preimport-'))
        .toList();
    expect(backups, hasLength(1));
    expect(File(p.join(backups.single.path, 'guitarbar.sqlite'))
        .readAsBytesSync(), [1]);
    expect(
        File(p.join(backups.single.path, 'scores', 'old', 'keep.txt'))
            .readAsBytesSync(),
        [8]);
    // 正式位置换成了包内容。
    expect(File(p.join(dest.path, 'scores', 'old', 'keep.txt')).existsSync(),
        isFalse);
    final restoredDb =
        AppDatabase(NativeDatabase(File(p.join(dest.path, 'guitarbar.sqlite'))));
    addTearDown(restoredDb.close);
    expect(
        (await restoredDb.select(restoredDb.practiceSessions).get()).single.note,
        '爬格子');
  });

  test('残留 incoming 时再次恢复，结果以新包为准', () async {
    await seed();
    final zip1 = await buildArchive(db, dataRoot: dataRoot);
    // 造第二份包：多一条打卡记录。
    await db.into(db.practiceSessions).insert(
        PracticeSessionsCompanion.insert(
            startedAt: DateTime(2026, 12, 10, 9),
            endedAt: DateTime(2026, 12, 10, 9, 1),
            durationSeconds: 60,
            note: const Value('第二条')));
    final zip2 = await buildArchive(db, dataRoot: dataRoot);

    final dest = await Directory.systemTemp.createTemp('gb-zip-restore-');
    addTearDown(() => dest.deleteSync(recursive: true));
    await restoreArchive(zip1, dataRoot: dest);
    await restoreArchive(zip2, dataRoot: dest); // 旧 incoming 被清掉重来
    await applyPendingRestore(dest);

    final restoredDb =
        AppDatabase(NativeDatabase(File(p.join(dest.path, 'guitarbar.sqlite'))));
    addTearDown(restoredDb.close);
    expect(await restoredDb.select(restoredDb.practiceSessions).get(),
        hasLength(2), reason: '应用的是新包 zip2 的内容');
  });

  test('写到一半中断的暂存（没有完成标记）启动时被丢弃，不动正在使用的数据', () async {
    final dest = await Directory.systemTemp.createTemp('gb-zip-partial-');
    addTearDown(() => dest.deleteSync(recursive: true));
    // 正在使用的数据。
    final currentDb = File(p.join(dest.path, 'guitarbar.sqlite'))
      ..writeAsBytesSync([1]);
    final keep = File(p.join(dest.path, 'scores', 'keep.txt'))
      ..createSync(recursive: true);
    keep.writeAsBytesSync([7]);
    // 模拟写到一半中断：数据库暂存已写完、曲谱只写了一部分、没有完成标记。
    File(p.join(dest.path, 'guitarbar.sqlite.incoming'))
        .writeAsBytesSync([2, 2]);
    File(p.join(dest.path, 'scores.incoming', 'a', 'part.png'))
        .createSync(recursive: true);

    await applyPendingRestore(dest);

    // 残缺的暂存被丢弃，正式数据原样不动，也不留备份目录。
    expect(currentDb.readAsBytesSync(), [1]);
    expect(keep.readAsBytesSync(), [7]);
    expect(File(p.join(dest.path, 'guitarbar.sqlite.incoming')).existsSync(),
        isFalse);
    expect(Directory(p.join(dest.path, 'scores.incoming')).existsSync(), isFalse);
    expect(
        dest.listSync().where((e) => p.basename(e.path).startsWith('backup-')),
        isEmpty);
  });

  test('没有 incoming 时 applyPendingRestore 不做任何事', () async {
    final dest = await Directory.systemTemp.createTemp('gb-zip-restore-');
    addTearDown(() => dest.deleteSync(recursive: true));
    File(p.join(dest.path, 'guitarbar.sqlite')).writeAsBytesSync([1]);
    Directory(p.join(dest.path, 'scores')).createSync(recursive: true);
    File(p.join(dest.path, 'scores', 'keep.png')).writeAsBytesSync([7]);

    await applyPendingRestore(dest);

    expect(File(p.join(dest.path, 'guitarbar.sqlite')).readAsBytesSync(), [1]);
    expect(File(p.join(dest.path, 'scores', 'keep.png')).existsSync(), isTrue);
    final backups = dest
        .listSync()
        .whereType<Directory>()
        .where((d) => p.basename(d.path).startsWith('backup-preimport-'))
        .toList();
    expect(backups, isEmpty, reason: '无事可做时连留底目录都不该建');
  });

  test('坏包（缺数据库文件）拒绝恢复', () async {
    final zip = ZipEncoder().encodeBytes(Archive()
      ..addFile(ArchiveFile('junk.txt', 2, [1, 2])));
    expect(() => restoreArchive(zip, dataRoot: dataRoot),
        throwsA(isA<ArgumentError>()));
  });

  test('路径越界条目（..）拒绝恢复（包可能来自他人，解压路径不可信）', () async {
    final zip = ZipEncoder().encodeBytes(Archive()
      ..addFile(ArchiveFile('guitarbar.sqlite', 2, [1, 2]))
      ..addFile(ArchiveFile('scores/../evil.txt', 1, [1])));
    expect(() => restoreArchive(zip, dataRoot: dataRoot),
        throwsA(isA<ArgumentError>()));
    expect(File(p.join(dataRoot.path, 'evil.txt')).existsSync(), isFalse);
  });

  test('带盘符的条目名（scores/C:/x）拒绝恢复：拼路径时会逃出目标目录', () async {
    final zip = ZipEncoder().encodeBytes(Archive()
      ..addFile(ArchiveFile('guitarbar.sqlite', 2, [1, 2]))
      ..addFile(ArchiveFile('scores/C:/gb-evil-probe.txt', 1, [1])));
    expect(() => restoreArchive(zip, dataRoot: dataRoot),
        throwsA(isA<ArgumentError>()));
    expect(
        Directory(p.join(dataRoot.path, 'scores.incoming')).existsSync(), isFalse);
  });
}
