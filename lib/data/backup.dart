import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:file_selector/file_selector.dart';
import 'package:guitarbar/core/music/builtin_tunings.dart';
import 'package:guitarbar/core/music/tuning.dart';
import 'package:guitarbar/data/database.dart';
import 'package:path/path.dart' as p;

import 'file_export_channel.dart';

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

/// JSON 备份当前格式版本。v2 给每条预设加了库内稳定 id，恢复后当前
/// 调弦（`settings.currentTuning` = `custom-<id>`）能原样命中；v1 无 id。
const int backupFormatVersion = 2;

Future<Map<String, dynamic>> exportToJson(AppDatabase db) async {
  final sessions = await db.select(db.practiceSessions).get();
  final presets = await db.select(db.tuningPresets).get();
  final settings = await db.select(db.settings).get();
  return {
    'version': backupFormatVersion,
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
        {
          'id': p.id,
          'name': p.name,
          'notes': p.notes,
          'createdAt': p.createdAt.millisecondsSinceEpoch,
        }
    ],
    'settings': {
      for (final s in settings)
        if (!_excludedSettingKeys.contains(s.key)) s.key: s.value,
    },
  };
}

/// 校验通过的备份内容（确认对话框的计数也取自这里）。
class ParsedBackup {
  ParsedBackup._({
    required this.version,
    required this.sessions,
    required this.presets,
    required this.settings,
    required this.currentFallback,
  });

  final int version;
  final List<Map<String, dynamic>> sessions;
  final List<Map<String, dynamic>> presets;
  final Map<String, String> settings;

  /// 备份里的当前调弦无法对应到恢复后的预设（v1 自定义编号 / v2 缺该
  /// id），导入时已去掉 currentTuning 设置，恢复后回退标准调弦。
  final bool currentFallback;

  int get sessionCount => sessions.length;
  int get presetCount => presets.length;
  int get settingCount => settings.length;
}

/// 导入完成后的统计。
class ImportReport {
  const ImportReport({
    required this.sessions,
    required this.presets,
    required this.settings,
    required this.currentFallback,
    this.snapshotName,
  });

  final int sessions;
  final int presets;
  final int settings;
  final bool currentFallback;

  /// 恢复前快照文件名（仅 importJsonWithSnapshot 有值）。
  final String? snapshotName;
}

List<dynamic> _requireList(Object? v, String label) {
  if (v is! List) throw FormatException('备份中的 $label 必须是列表');
  return v;
}

Map<dynamic, dynamic> _requireMap(Object? v, String label) {
  if (v is! Map) throw FormatException('备份中的 $label 必须是对象');
  return v;
}

/// 校验备份内容并整理成导入用的结构；坏数据抛出带中文原因的异常，
/// 不改动任何数据。同时接受版本 1（旧备份，无预设 id）与版本 2。
ParsedBackup parseBackupJson(Map<String, dynamic> json) {
  final version = json['version'];
  if (version != 1 && version != 2) {
    throw ArgumentError('不支持的备份版本: $version');
  }
  final sessionsRaw = _requireList(json['sessions'], 'sessions');
  final presetsRaw = _requireList(json['presets'], 'presets');
  final settingsRaw = _requireMap(json['settings'], 'settings');

  final sessions = <Map<String, dynamic>>[];
  for (var i = 0; i < sessionsRaw.length; i++) {
    final s = sessionsRaw[i];
    if (s is! Map) throw FormatException('第 ${i + 1} 条打卡记录格式不正确');
    final startedAt = s['startedAt'];
    final endedAt = s['endedAt'];
    final duration = s['durationSeconds'];
    final note = s['note'];
    if (startedAt is! int || endedAt is! int || duration is! int) {
      throw FormatException('第 ${i + 1} 条打卡记录字段类型不正确');
    }
    if (note != null && note is! String) {
      throw FormatException('第 ${i + 1} 条打卡记录备注类型不正确');
    }
    sessions.add({
      'startedAt': startedAt,
      'endedAt': endedAt,
      'durationSeconds': duration,
      'note': note,
    });
  }

  final presets = <Map<String, dynamic>>[];
  final ids = <int>{};
  for (var i = 0; i < presetsRaw.length; i++) {
    final p = presetsRaw[i];
    if (p is! Map) throw FormatException('第 ${i + 1} 个调弦预设格式不正确');
    final name = p['name'];
    final notes = p['notes'];
    if (name is! String || name.trim().isEmpty) {
      throw FormatException('第 ${i + 1} 个调弦预设名称无效');
    }
    if (notes is! String) {
      throw FormatException('调弦「$name」的音符字段类型不正确');
    }
    final parts = notes.split(',');
    if (parts.length != 6) {
      throw FormatException('调弦「$name」必须恰好包含 6 个音（实际 ${parts.length} 个）');
    }
    final midis = tuningMidis(parts);
    if (midis == null) {
      throw FormatException('调弦「$name」包含无法解析的音名: $notes');
    }
    for (final m in midis) {
      if (m < 28 || m > 88) {
        throw FormatException('调弦「$name」的音高超出合法范围（MIDI 28–88）: $notes');
      }
    }
    final createdAt = p['createdAt'];
    if (createdAt != null && createdAt is! int) {
      throw FormatException('调弦「$name」的创建时间类型不正确');
    }
    int? id;
    if (version == 2) {
      final rawId = p['id'];
      if (rawId is! int || rawId <= 0) {
        throw FormatException('调弦「$name」缺少有效的 id');
      }
      if (!ids.add(rawId)) {
        throw FormatException('调弦「$name」的 id 重复: $rawId');
      }
      id = rawId;
    }
    presets.add({
      'id': ?id,
      'name': name,
      'notes': notes,
      'createdAt': ?createdAt,
    });
  }

  final settings = <String, String>{};
  for (final e in settingsRaw.entries) {
    if (e.key is! String) {
      throw const FormatException('备份中的设置项名类型不正确');
    }
    if (e.value is! String) {
      throw FormatException('备份中设置项「${e.key}」的值类型不正确');
    }
    settings[e.key as String] = e.value as String;
  }

  // 当前调弦：内置 id 可保留；v2 的自定义 id 必须真在备份里；v1 无 id，
  // 无法判断 custom-N 对应哪条（编号碰巧对上也不算），一律回退标准；
  // 备份根本没带 currentTuning 时，恢复到别的设备同样会回到标准，也标记
  // 出来让用户知道。
  var currentFallback = false;
  final cur = settings['currentTuning'];
  if (cur == null) {
    currentFallback = true;
  } else {
    var resolvable = builtinTunings.any((t) => t.id == cur);
    if (!resolvable && version == 2 && cur.startsWith('custom-')) {
      final id = int.tryParse(cur.substring('custom-'.length));
      resolvable = id != null && ids.contains(id);
    }
    if (!resolvable) {
      currentFallback = true;
      // 去掉当前调弦设置（TuningState.load 无此设置时回退 Standard）。
      settings.remove('currentTuning');
    }
  }

  return ParsedBackup._(
    version: version,
    sessions: sessions,
    presets: presets,
    settings: settings,
    currentFallback: currentFallback,
  );
}

Future<ImportReport> importFromJson(AppDatabase db, Map<String, dynamic> json) async {
  final parsed = parseBackupJson(json);
  return _applyBackup(db, parsed);
}

Future<ImportReport> _applyBackup(AppDatabase db, ParsedBackup parsed,
    {String? snapshotName}) async {
  await db.transaction(() async {
    await db.delete(db.practiceSessions).go();
    await db.delete(db.tuningPresets).go();
    await db.delete(db.settings).go();
    for (final s in parsed.sessions) {
      await db.into(db.practiceSessions).insert(PracticeSessionsCompanion.insert(
          startedAt: DateTime.fromMillisecondsSinceEpoch(s['startedAt'] as int),
          endedAt: DateTime.fromMillisecondsSinceEpoch(s['endedAt'] as int),
          durationSeconds: s['durationSeconds'] as int,
          note: Value(s['note'] as String?)));
    }
    for (final p in parsed.presets) {
      final createdAt = p['createdAt'] as int?;
      await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
          id: p['id'] == null ? const Value.absent() : Value(p['id'] as int),
          name: p['name'] as String,
          notes: p['notes'] as String,
          createdAt: createdAt == null
              ? const Value.absent()
              : Value(DateTime.fromMillisecondsSinceEpoch(createdAt))));
    }
    for (final e in parsed.settings.entries) {
      await db.into(db.settings).insertOnConflictUpdate(
          SettingsCompanion.insert(key: e.key, value: e.value));
    }
  });
  return ImportReport(
    sessions: parsed.sessionCount,
    presets: parsed.presetCount,
    settings: parsed.settingCount,
    currentFallback: parsed.currentFallback,
    snapshotName: snapshotName,
  );
}

/// 恢复前快照：把当前数据按导出格式（v2）写到数据根下
/// `backup-prerestore-<时间戳>.json`，返回文件名。写失败直接抛出，
/// 调用方必须中止导入并提示。[dataRoot] 仅测试注入。
Future<String> writePreRestoreSnapshot(AppDatabase db,
    {Directory? dataRoot, DateTime? now}) async {
  final root = dataRoot ?? await resolveDataRoot();
  final json = await exportToJson(db);
  final name =
      'backup-prerestore-${(now ?? DateTime.now()).millisecondsSinceEpoch}.json';
  final file = File(p.join(root.path, name));
  file.writeAsStringSync(jsonEncode(json), flush: true);
  return name;
}

/// UI 用：先写恢复前快照再替换数据；快照写失败则中止，原数据不动。
Future<ImportReport> importJsonWithSnapshot(AppDatabase db, ParsedBackup backup,
    {Directory? dataRoot, DateTime? now}) async {
  final name = await writePreRestoreSnapshot(db, dataRoot: dataRoot, now: now);
  return _applyBackup(db, backup, snapshotName: name);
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
    // 包里没有曲谱文件时也建空的暂存目录（RC05）：换入时与库一起切换，
    // 活动目录里旧曲谱文件（录音、页图）不会残留。
    await incomingScores.create(recursive: true);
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
/// Windows 走 file_selector 保存对话框；iOS 走系统文件导出面板（原生通道）。
Future<bool> exportToFile(AppDatabase db) async {
  final json = await exportToJson(db);
  final name =
      'guitarbar-backup-${DateTime.now().millisecondsSinceEpoch}.json';
  final bytes = Uint8List.fromList(utf8.encode(jsonEncode(json)));
  if (isIOSPlatform) return saveFileOnIOS(bytes, name: name);
  final location = await getSaveLocation(suggestedName: name);
  if (location == null) return false;
  final f = XFile.fromData(bytes, mimeType: 'application/json');
  await f.saveTo(location.path);
  return true;
}

/// UI 用：选 JSON 备份文件并解析校验；取消选择返回 null。坏文件抛异常
/// （JSON 解析/字段类型/音高非法/版本不支持等），调用方需 catch 并提示。
Future<ParsedBackup?> pickBackupFile() async {
  // iOS 文件选择器只认 UTI（只给 extensions 会抛 ArgumentError）。
  final f = await openFile(acceptedTypeGroups: isIOSPlatform
      ? const [
          XTypeGroup(label: 'JSON', uniformTypeIdentifiers: ['public.json'])
        ]
      : const [
          XTypeGroup(label: 'JSON', extensions: ['json'])
        ]);
  if (f == null) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(await f.readAsString());
  } on FormatException {
    throw const FormatException('备份文件不是有效的 JSON');
  }
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('备份文件格式不正确');
  }
  return parseBackupJson(decoded);
}

/// UI 用：导出整库归档到用户选择的文件；取消选择返回 false。
/// [dataRoot] 仅测试注入（归档要打 scores/ 目录）。
Future<bool> exportArchiveToFile(AppDatabase db, {Directory? dataRoot}) async {
  final bytes = await buildArchive(db, dataRoot: dataRoot);
  final name =
      'guitarbar-archive-${DateTime.now().millisecondsSinceEpoch}.zip';
  if (isIOSPlatform) return saveFileOnIOS(bytes, name: name);
  final location = await getSaveLocation(suggestedName: name);
  if (location == null) return false;
  await File(location.path).writeAsBytes(bytes, flush: true);
  return true;
}

/// UI 用：选择归档包并恢复；取消选择返回 false。恢复成功后必须重启
/// 应用才生效——重启提示由调用方负责。会抛异常（zip 损坏/缺库文件/
/// 路径非法/库打不开），调用方需 catch 并提示失败原因。
Future<bool> importArchiveFromFile() async {
  final f = await openFile(acceptedTypeGroups: isIOSPlatform
      ? const [
          XTypeGroup(
              label: 'Zip', uniformTypeIdentifiers: ['public.zip-archive'])
        ]
      : const [
          XTypeGroup(label: 'Zip', extensions: ['zip'])
        ]);
  if (f == null) return false;
  await restoreArchive(await f.readAsBytes());
  return true;
}
