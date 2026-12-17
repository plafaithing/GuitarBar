import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'backup.dart';

part 'database.g.dart';

class PracticeSessions extends Table {
  IntColumn get id => integer().autoIncrement()();
  DateTimeColumn get startedAt => dateTime()();
  DateTimeColumn get endedAt => dateTime()();
  IntColumn get durationSeconds => integer()();
  TextColumn get note => text().nullable()();
}

class TuningPresets extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get notes => text()(); // "E2,A2,D3,G3,B3,E4"
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

class Settings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();
  @override
  Set<Column> get primaryKey => {key};
}

class Scores extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get title => text()();
  // 'image' | 'pdf' | 'gtp'（gtp/gp3/gp4/gp5/gpx）
  TextColumn get sourceType => text()();
  // 相对应用支持目录：scores/<id>/source.<ext>（原谱文件，永不改动）
  TextColumn get sourcePath => text()();
  // 识谱结果 IR JSON；null = 未识谱
  TextColumn get irJson => text().nullable()();
  // "E2,A2,D3,G3,B3,E4"；null = 未识谱
  TextColumn get tuning => text().nullable()();
  // 链接备注（2026-11-03 走查三件套）：教学/视频网址，详情页顶部栏可
  // 编辑、点击跳浏览器；null = 无备注。
  TextColumn get noteUrl => text().nullable()();
  // 回收站（2026-11-05 用户定案：删除先进回收站 30 天后自动清）：
  // 软删时间戳；null = 正常，非 null = 已进回收站。
  DateTimeColumn get deletedAt => dateTime().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  // 置顶常练（2026-12-11 规格书 2.2）：true = 出现在曲谱库顶部的"置顶常练"
  // 区，不会被新打开的曲谱挤出。
  BoolColumn get pinned => boolean().withDefault(const Constant(false))();
  // 最近一次打开的时间（进入详情页并加载成功后更新）；null = 从未打开。
  DateTimeColumn get lastOpenedAt => dateTime().nullable()();
  // 变调夹品位（V1.4）：null 或 0 = 无变调夹，1..12。
  IntColumn get capo => integer().nullable()();
  // 非 GTP 曲谱（图片/PDF）绑定的节拍器速度（V1.4）；null = 未设，30..240。
  IntColumn get bpm => integer().nullable()();
  // 单曲练琴状态 JSON（V1.4 规格 2.2）：倍速/AB 段/插针位置/书签/录音
  // 记录；null = 无记录。结构见 lib/core/score/practice_state.dart。
  TextColumn get practiceStateJson => text().nullable()();
}

/// 曲谱合集（2026-12-16 规格 1.1）：多对多分组，一首曲可属多个合集。
/// 删除合集只删分组关系，不删曲谱。
class ScoreCollections extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

/// 合集 ↔ 曲谱关联（复合主键）。曲谱进回收站保留关联（恢复回原合集），
/// 彻底清除曲谱时同步清理。
class ScoreCollectionItems extends Table {
  IntColumn get collectionId => integer()();
  IntColumn get scoreId => integer()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  @override
  Set<Column> get primaryKey => {collectionId, scoreId};
}

@DriftDatabase(tables: [
  PracticeSessions,
  TuningPresets,
  Settings,
  Scores,
  ScoreCollections,
  ScoreCollectionItems,
])
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  @override
  int get schemaVersion => 7;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onUpgrade: (m, from, to) async {
          // v2 建表分支用当前 schema 定义——已含全部新列，不能再
          // addColumn（duplicate column）；只有 v2+ 的旧库才逐级补列。
          if (from < 2) {
            await m.createTable(scores);
          } else {
            // 逐级补列，每一步先确认这一列还不存在。补列不在事务里，
            // 版本号要等全部补完才写入：两步之间中断（进程被结束、磁盘
            // 满）后，下次启动会从同一个旧版本重跑，不查的话会因重复
            // 加列报错，数据库从此打不开。
            final existing = {
              for (final row
                  in await customSelect('PRAGMA table_info(scores)').get())
                row.read<String>('name'),
            };
            if (from < 3 && !existing.contains('note_url')) {
              await m.addColumn(scores, scores.noteUrl);
            }
            if (from < 4 && !existing.contains('deleted_at')) {
              await m.addColumn(scores, scores.deletedAt);
            }
            if (from < 5) {
              if (!existing.contains('pinned')) {
                await m.addColumn(scores, scores.pinned);
              }
              if (!existing.contains('last_opened_at')) {
                await m.addColumn(scores, scores.lastOpenedAt);
              }
            }
            if (from < 6) {
              if (!existing.contains('capo')) {
                await m.addColumn(scores, scores.capo);
              }
              if (!existing.contains('bpm')) {
                await m.addColumn(scores, scores.bpm);
              }
              if (!existing.contains('practice_state_json')) {
                await m.addColumn(scores, scores.practiceStateJson);
              }
            }
          }
          // v7 合集两表：幂等建表（先查 sqlite_master，中断重跑不报错）。
          if (from < 7) {
            final tables = {
              for (final row in await customSelect(
                      "SELECT name FROM sqlite_master WHERE type='table'")
                  .get())
                row.read<String>('name'),
            };
            if (!tables.contains('score_collections')) {
              await m.createTable(scoreCollections);
            }
            if (!tables.contains('score_collection_items')) {
              await m.createTable(scoreCollectionItems);
            }
          }
        },
      );
}

LazyDatabase openConnection() => LazyDatabase(() async {
      // 数据库位置（2026-11-03 AppData/Documents 不可写事故）：候选链
      // exe 旁 data（第一顺位）→ Documents\GuitarBar 兜底。旧 AppData 库
      // 存在则一次性迁入（保打卡+曲谱），旧文件保留作备份。
      final root = await resolveDataRoot();
      // 上次导入的整库归档还放在暂存位时，在打开数据库之前换入（"恢复要
      // 重启才生效"指的就是这一步）。换入失败不挡启动：仍用原来的数据。
      try {
        await applyPendingRestore(root);
      } catch (e) {
        debugPrint('整库归档没有换入，继续使用原来的数据：$e');
      }
      final file = File(p.join(root.path, 'guitarbar.sqlite'));
      return NativeDatabase(file, setup: (raw) {
        // 锁等待 5s：外部进程瞬锁先等待再失败。
        raw.execute('PRAGMA busy_timeout = 5000');
      });
    });

/// 数据根目录（2026-11-03 迁移）：候选 **exe 旁 data（第一顺位）** →
/// Documents\GuitarBar 兜底，写验证通过才采用；附一次性迁移旧 AppData
/// 数据库。曲谱文件根（scores/）也基于此（ScoreRepository 共用，保证
/// 同盘可写）。
Future<Directory> resolveDataRoot() async {
  // 历史位置（AppData\Roaming\com.guitarbar\guitarbar）。
  final legacyDir = await getApplicationSupportDirectory();
  final legacyFile = File(p.join(legacyDir.path, 'guitarbar.sqlite'));

  // 候选链（2026-11-03 用户定案：数据放应用自身目录，对齐 iOS 沙盒
  // 惯例——exe 旁 data 第一顺位，Documents 仅兜底）。
  // GB_DATA_ROOT 环境变量最高顺位（2026-11-24 开发期统一数据根）：
  // debug/profile/release 三种构建的 exe 分居 build\...\{Debug,Profile,
  // Release}\——exe 旁 data 第一顺位使各模式各建一库（用户实测"导入的
  // 曲谱没了"根因，实际数据全在 Release\data）。设该变量后开发期所有
  // 构建共享同一数据根；产品安装包不设变量、行为不变。
  final envRoot = Platform.environment['GB_DATA_ROOT'];
  final docs = await getApplicationDocumentsDirectory();
  final candidates = <Directory>[
    if (envRoot != null && envRoot.isNotEmpty) Directory(envRoot),
    Directory(p.join(File(Platform.resolvedExecutable).parent.path, 'data')),
    Directory(p.join(docs.path, 'GuitarBar')),
  ];

  for (final dir in candidates) {
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final file = File(p.join(dir.path, 'guitarbar.sqlite'));
      // 一次性迁移：候选位置无库而历史库存在（含打卡/曲谱）→ 复制。
      if (!file.existsSync() && legacyFile.existsSync()) {
        legacyFile.copySync(file.path);
      }
      // 写验证：该位置真的可写才采用。
      final probe = File(p.join(dir.path, '.write-probe'));
      probe.writeAsStringSync('x');
      probe.deleteSync();
      return dir;
    } catch (_) {
      continue; // 该位置不可写 → 下一候选
    }
  }
  // 兜底：全候选不可写——回历史位置（读至少可用，错误可见化会提示）。
  return legacyDir;
}
