import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:file_selector/file_selector.dart';
import 'package:guitarbar/data/database.dart';
import 'package:path/path.dart' as p;

// 识谱模型配置不进 JSON 备份：里面有明文 apiKey，而备份文件常被分享或
// 上传。识谱模块已于 2026-12-11 整体移除，这里排除的是老库 settings 表
// 里的残留行；本文件不依赖已删模块。
const _excludedSettingKeys = {'visionModels'};

/// 归档包内数据库条目名（与数据根里的实际文件同名）。
const _dbEntryName = 'guitarbar.sqlite';

/// 曲谱目录名（数据根下）。
const _scoresEntryName = 'scores';

/// 恢复暂存位：restoreArchive 只写 .incoming，下次启动由
/// applyPendingRestore 换入正式位置（运行中的库连接不被动过的文件）。
const _dbIncomingName = 'guitarbar.sqlite.incoming';
const _scoresIncomingName = 'scores.incoming';

/// 恢复暂存的完成标记：暂存文件全部写完后才写它。启动时只认带标记的
/// 暂存，写到一半中断的残缺暂存会被丢弃。
const _readyMarkerName = 'guitarbar.restore-ready';

Future<Map<String, dynamic>> exportToJson(AppDatabase db) async {
  final sessions = await db.select(db.practiceSessions).get();
  final presets = await db.select(db.tuningPresets).get();
  final settings = await db.select(db.settings).get();
  return {
    'version': 1,
    'sessions': [
      for (final s in sessions)
        {
          'startedAt': s.startedAt.millisecondsSinceEpoch,
          'endedAt': s.endedAt.millisecondsSinceEpoch,
          'durationSeconds': s.durationSeconds,
          'note': s.note,
        }
    ],
    'presets': [
      for (final p in presets)
        {'name': p.name, 'notes': p.notes, 'createdAt': p.createdAt.millisecondsSinceEpoch}
    ],
    'settings': {
      for (final s in settings)
        if (!_excludedSettingKeys.contains(s.key)) s.key: s.value,
    },
  };
}

Future<void> importFromJson(AppDatabase db, Map<String, dynamic> json) async {
  if (json['version'] != 1) {
    throw ArgumentError('不支持的备份版本: ${json['version']}');
  }
  await db.transaction(() async {
    await db.delete(db.practiceSessions).go();
    await db.delete(db.tuningPresets).go();
    await db.delete(db.settings).go();
    for (final s in (json['sessions'] as List).cast<Map>()) {
      await db.into(db.practiceSessions).insert(PracticeSessionsCompanion.insert(
          startedAt: DateTime.fromMillisecondsSinceEpoch(s['startedAt'] as int),
          endedAt: DateTime.fromMillisecondsSinceEpoch(s['endedAt'] as int),
          durationSeconds: s['durationSeconds'] as int,
          note: Value(s['note'] as String?)));
    }
    for (final p in (json['presets'] as List).cast<Map>()) {
      final Value<DateTime> createdAt = p.containsKey('createdAt')
          ? Value(DateTime.fromMillisecondsSinceEpoch(p['createdAt'] as int))
          : const Value.absent();
      await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
          name: p['name'] as String,
          notes: p['notes'] as String,
          createdAt: createdAt));
    }
    for (final e in (json['settings'] as Map).entries) {
      await db.into(db.settings)
          .insertOnConflictUpdate(SettingsCompanion.insert(key: e.key as String, value: e.value as String));
    }
  });
}

// ---- 整库归档（zip）----

/// 打包整库归档 zip（纯函数部分，可单测）：VACUUM INTO 出事务一致快照 →
/// 在临时库连接里清掉识谱模型配置行（老库残留含明文密钥，只在快照上删）
/// → 连同 scores/ 曲谱目录（原谱 + 页图 + 回收站 del/）打 zip。
/// [dataRoot] 仅测试注入；生产走 resolveDataRoot，曲谱根 = 数据根/scores，
/// 与 ScoreRepository.createDefault 同源。
Future<Uint8List> buildArchive(AppDatabase db, {Directory? dataRoot}) async {
  final root = dataRoot ?? await resolveDataRoot();
  final tmp = File(p.join(
      Directory.systemTemp.path, 'gb-snapshot-${DateTime.now().microsecondsSinceEpoch}.sqlite'));
  try {
    // VACUUM INTO（SQLite ≥ 3.27）：输出一份与导出时刻一致、不锁运行中
    // 连接的库快照。
    await db.customStatement('VACUUM INTO ?', [tmp.path]);
    // 快照在独立的临时 AppDatabase 里清配置行——绝不直接在用户库上删，
    // 也绝不把 settings 内容打印/读进日志。
    final snapshot = AppDatabase(NativeDatabase(tmp, setup: (raw) {
      raw.execute('PRAGMA busy_timeout = 5000');
    }));
    try {
      await (snapshot.delete(snapshot.settings)
            ..where((s) => s.key.isIn(_excludedSettingKeys.toList())))
          .go();
    } finally {
      await snapshot.close();
    }
    final archive = Archive()
      ..addFile(ArchiveFile(_dbEntryName, await tmp.length(), await tmp.readAsBytes()));
    final scoresDir = Directory(p.join(root.path, 'scores'));
    if (scoresDir.existsSync()) {
      for (final e in scoresDir.listSync(recursive: true).toList()) {
        if (e is! File) continue;
        // 包内路径统一正斜杠（Windows 下 p.relative 反斜杠，跨端解包一致）。
        final rel = p.relative(e.path, from: root.path).replaceAll('\\', '/');
        final bytes = await e.readAsBytes();
        archive.addFile(ArchiveFile(rel, bytes.length, bytes));
      }
    }
    return ZipEncoder().encodeBytes(archive);
  } finally {
    try {
      tmp.deleteSync();
    } catch (_) {}
  }
}

/// 校验并暂存整库归档（纯函数部分，可单测）：解包 → 校验（含数据库
/// 文件、曲谱条目路径安全、库能按当前 schema 打开）→ 把库写入
/// `<数据根>/guitarbar.sqlite.incoming`、曲谱解到 `<数据根>/scores.incoming/`。
/// **不改动正在使用的数据**：当前的 guitarbar.sqlite 与 scores 目录原样
/// 保留，也不在此步备份——换入与留底由 [applyPendingRestore] 在下次
/// 启动、打开数据库之前完成，因此恢复后必须重启应用才生效（提示由
/// 调用方负责）。写入前先清掉上一次可能残留的 incoming。包可能来自
/// 他人，条目路径不可信：只接受 scores/ 前缀且无 `..` 段。
Future<void> restoreArchive(Uint8List zipBytes, {Directory? dataRoot}) async {
  final root = dataRoot ?? await resolveDataRoot();
  final archive = ZipDecoder().decodeBytes(zipBytes);
  final files = archive.files.where((f) => f.isFile).toList();
  final dbEntry = files.where((f) => f.name == _dbEntryName).toList();
  if (dbEntry.isEmpty) {
    throw ArgumentError('归档包缺少数据库文件 $_dbEntryName');
  }
  for (final f in files) {
    final name = f.name.replaceAll('\\', '/');
    if (name == _dbEntryName) continue;
    // 只接受 scores/ 下的普通相对路径：不能有 ".."、空段或盘符。带盘符的
    // 名字（如 scores/C:/x）拼路径时会逃出目标目录。
    final segments = name.split('/');
    final unsafe = segments.first != 'scores' ||
        segments.length < 2 ||
        segments.skip(1).any(
            (s) => s.isEmpty || s == '.' || s == '..' || s.contains(':'));
    if (unsafe) {
      throw ArgumentError('归档包含非法路径: ${f.name}');
    }
  }
  final staged = Directory.systemTemp.createTempSync('gb-restore-');
  try {
    // 校验库文件：用当前 schema 真打开并各查一张表（坏包在这里报错，
    // 旧版本快照顺手完成升级）。先全量校验再动 incoming，避免半暂存。
    final dbFile = File(p.join(staged.path, _dbEntryName));
    await dbFile.writeAsBytes(dbEntry.first.content);
    final check = AppDatabase(NativeDatabase(dbFile, setup: (raw) {
      raw.execute('PRAGMA busy_timeout = 5000');
    }));
    try {
      await check.select(check.practiceSessions).get();
      await check.select(check.tuningPresets).get();
      await check.select(check.settings).get();
      await check.select(check.scores).get();
    } finally {
      await check.close();
    }
    // 暂存：先清上一次的残留（连同完成标记），再写入暂存文件，最后写
    // 完成标记。启动时只认带完成标记的暂存——写到一半中断（磁盘满、
    // 进程被结束）留下的残缺暂存不会被换入。此步之前任何失败都不影响
    // 正在使用的数据。
    final incomingDb = File(p.join(root.path, _dbIncomingName));
    final incomingScores = Directory(p.join(root.path, _scoresIncomingName));
    final marker = File(p.join(root.path, _readyMarkerName));
    await _discardStaging(incomingDb, incomingScores, marker);
    await dbFile.copy(incomingDb.path);
    for (final f in files) {
      if (f.name == _dbEntryName) continue;
      final segments = f.name.replaceAll('\\', '/').split('/');
      final dest = File(
          p.joinAll([incomingScores.path, ...segments.skip(1)]));
      await dest.create(recursive: true);
      await dest.writeAsBytes(f.content);
    }
    await marker.writeAsString('ready', flush: true);
  } finally {
    try {
      staged.deleteSync(recursive: true);
    } catch (_) {}
  }
}

/// 删除暂存文件和完成标记（新一轮暂存开始前，或丢弃中断的暂存时）。
Future<void> _discardStaging(
    File incomingDb, Directory incomingScores, File marker) async {
  if (marker.existsSync()) await marker.delete();
  if (incomingDb.existsSync()) await incomingDb.delete();
  if (incomingScores.existsSync()) {
    await incomingScores.delete(recursive: true);
  }
}

/// 启动时应用暂存的整库恢复：只在应用启动、打开数据库**之前**调用。
/// 没有完成标记时什么都不换入：如果留着暂存文件，那是上次恢复写到一半
/// 中断的残缺数据，直接丢弃。有完成标记时逐项把当前数据改名挪进
/// `backup-preimport-<时间戳>/` 留底（同一个数据根内改名，瞬间完成），再把
/// 暂存的新数据挪到正式位置。换入失败时（例如新文件被别的程序占着）
/// 把已经换好的逐项撤销、旧数据回到原位后把异常抛给调用方；暂存的新
/// 数据和完成标记留在原处，下次启动再试。只暂存了其中一项时，只替换
/// 那一项。
Future<void> applyPendingRestore(Directory root) async {
  final incomingDb = File(p.join(root.path, _dbIncomingName));
  final incomingScores = Directory(p.join(root.path, _scoresIncomingName));
  final marker = File(p.join(root.path, _readyMarkerName));
  if (!marker.existsSync()) {
    await _discardStaging(incomingDb, incomingScores, marker);
    return;
  }
  // 每一项是（正式位置，暂存位）。只处理有暂存文件的那一项。
  final pairs = <(FileSystemEntity, FileSystemEntity)>[
    (
      File(p.join(root.path, _dbEntryName)),
      incomingDb,
    ),
    (
      Directory(p.join(root.path, _scoresEntryName)),
      incomingScores,
    ),
  ].where((e) => e.$2.existsSync()).toList();
  if (pairs.isEmpty) {
    await marker.delete();
    return;
  }
  final backupDir = Directory(p.join(
      root.path, 'backup-preimport-${DateTime.now().millisecondsSinceEpoch}'));
  await backupDir.create(recursive: true);
  // 已经换好的项（正式位置、暂存位、留底里的旧数据），失败时按相反顺序撤销。
  final swapped =
      <(FileSystemEntity current, FileSystemEntity incoming, FileSystemEntity? old)>[];
  try {
    for (final (current, incoming) in pairs) {
      FileSystemEntity? old;
      if (current.existsSync()) {
        old =
            await current.rename(p.join(backupDir.path, p.basename(current.path)));
      }
      try {
        await incoming.rename(current.path);
      } catch (_) {
        if (old != null) await old.rename(current.path);
        rethrow;
      }
      swapped.add((current, incoming, old));
    }
  } catch (_) {
    for (final (current, incoming, old) in swapped.reversed) {
      await current.rename(incoming.path);
      if (old != null) await old.rename(current.path);
    }
    rethrow;
  }
  await marker.delete();
}

/// UI 用：导出到用户选择的文件；返回是否实际保存（取消选择返回 false）。
Future<bool> exportToFile(AppDatabase db) async {
  final json = await exportToJson(db);
  final location = await getSaveLocation(
      suggestedName: 'guitarbar-backup-${DateTime.now().millisecondsSinceEpoch}.json');
  if (location == null) return false;
  final f = XFile.fromData(utf8.encode(jsonEncode(json)),
      mimeType: 'application/json');
  await f.saveTo(location.path);
  return true;
}

/// UI 用：从用户选择的文件导入；返回是否实际导入（取消选择返回 false）。
///
/// 会抛异常（JSON 解析/字段类型不匹配/备份版本不支持等）；
/// 失败时导入事务整体回滚，数据库保持原状。
/// 调用方需 try/catch 并向用户提示失败原因。
Future<bool> importFromFile(AppDatabase db) async {
  final f = await openFile(acceptedTypeGroups: const [
    XTypeGroup(label: 'JSON', extensions: ['json'])
  ]);
  if (f == null) return false;
  await importFromJson(db, jsonDecode(await f.readAsString()) as Map<String, dynamic>);
  return true;
}

/// UI 用：导出整库归档到用户选择的文件；取消选择返回 false。
Future<bool> exportArchiveToFile(AppDatabase db) async {
  final bytes = await buildArchive(db);
  final location = await getSaveLocation(
      suggestedName: 'guitarbar-archive-${DateTime.now().millisecondsSinceEpoch}.zip');
  if (location == null) return false;
  await File(location.path).writeAsBytes(bytes, flush: true);
  return true;
}

/// UI 用：选择归档包并恢复；取消选择返回 false。恢复成功后必须重启
/// 应用才生效——重启提示由调用方负责。会抛异常（zip 损坏/缺库文件/
/// 路径非法/库打不开），调用方需 catch 并提示失败原因。
Future<bool> importArchiveFromFile() async {
  final f = await openFile(acceptedTypeGroups: const [
    XTypeGroup(label: 'Zip', extensions: ['zip'])
  ]);
  if (f == null) return false;
  await restoreArchive(await f.readAsBytes());
  return true;
}
