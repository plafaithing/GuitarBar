import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/ui/scores/collection_dialogs.dart';
import 'package:guitarbar/ui/scores/score_filter.dart';
import 'package:guitarbar/ui/theme.dart';

void main() {
  late AppDatabase db;
  late Directory tmp;
  late ScoreRepository repo;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    tmp = Directory.systemTemp.createTempSync('gb_collections');
    repo = ScoreRepository(db, ScoreFiles(tmp));
  });
  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<int> addScore(String title) async =>
      (await repo.importScore(
              title: title,
              source: File('${tmp.path}/$title.png')
                ..writeAsBytesSync(_tinyPng())))
          .id;

  group('合集 CRUD 与排序', () {
    test('新建 / 重命名 / 重名报错 / 删除只删分组', () async {
      final a = await repo.createCollection(' 热手基本功 ');
      expect(a.name, '热手基本功');
      expect(a.sortOrder, 1);
      final b = await repo.createCollection('DADGAD 专练');
      expect(b.sortOrder, 2);
      await expectLater(
          repo.createCollection('热手基本功'), throwsArgumentError);
      await repo.renameCollection(a.id, '热手');
      expect((await repo.listCollections()).first.name, '热手');
      await expectLater(repo.renameCollection(b.id, '热手'), throwsArgumentError);

      final sid = await addScore('曲一');
      await repo.addScoresToCollection(a.id, [sid]);
      await repo.deleteCollection(a.id);
      // 曲谱保留、关联清掉。
      expect(await repo.getScore(sid), isNotNull);
      expect(await repo.collectionIdsByScore(), isEmpty);
      expect((await repo.listCollections()).map((c) => c.id), [b.id]);
    });

    test('setCollectionOrder 重排', () async {
      final a = await repo.createCollection('A');
      final b = await repo.createCollection('B');
      final c = await repo.createCollection('C');
      await repo.setCollectionOrder([c.id, a.id, b.id]);
      expect((await repo.listCollections()).map((e) => e.name), ['C', 'A', 'B']);
    });
  });

  group('归属与回收站生命周期', () {
    test('多对多：一首曲属多个合集；未归类不计入任何合集', () async {
      final a = await repo.createCollection('热手');
      final b = await repo.createCollection('专练');
      final s1 = await addScore('曲一');
      final s2 = await addScore('曲二');
      await repo.setScoreCollections(s1, {a.id, b.id});
      await repo.addScoresToCollection(a.id, [s2]);
      final map = await repo.collectionIdsByScore();
      expect(map[s1]!.toSet(), {a.id, b.id});
      expect(map[s2], [a.id]);
      expect(await repo.collectionCount(a.id), 2);
      expect(await repo.collectionCount(b.id), 1);
      expect(await repo.scoreIdsInCollection(a.id), [s1, s2]);
    });

    test('进回收站保留关联、恢复回原合集；彻底删除清关联', () async {
      final a = await repo.createCollection('热手');
      final s1 = await addScore('曲一');
      await repo.addScoresToCollection(a.id, [s1]);
      await repo.deleteScore(s1); // 软删
      // 在库统计不含回收站曲谱。
      expect(await repo.collectionCount(a.id), 0);
      expect(await repo.collectionIdsByScore(), isEmpty);
      await repo.restoreScore(s1);
      expect(await repo.collectionCount(a.id), 1);
      expect((await repo.collectionIdsByScore())[s1], [a.id]);
      // 彻底删除：关联一并清。
      await repo.deleteScore(s1);
      await repo.purgeScore(s1);
      expect(await repo.getScore(s1), isNull);
      final items = await db.select(db.scoreCollectionItems).get();
      expect(items, isEmpty);
    });

    test('批量加入 / 移出', () async {
      final a = await repo.createCollection('热手');
      final s1 = await addScore('曲一');
      final s2 = await addScore('曲二');
      final s3 = await addScore('曲三');
      await repo.addScoresToCollection(a.id, [s1, s2, s3]);
      await repo.removeScoresFromCollection(a.id, [s2]);
      expect(await repo.scoreIdsInCollection(a.id), [s1, s3]);
      // 重复加入不产生重复行（复合主键 upsert）。
      await repo.addScoresToCollection(a.id, [s1]);
      expect(await repo.collectionCount(a.id), 2);
    });
  });

  group('单曲合集弹窗加载态', () {
    testWidgets('加载中「完成」不可提交（不清空已有归属）', (tester) async {
      final c = await repo.createCollection('热手');
      // 不走 importScore：真实异步文件 IO 在 FakeAsync 测试区会挂死。
      final sid = await db.into(db.scores).insert(ScoresCompanion.insert(
          title: '曲一', sourceType: 'image', sourcePath: ''));
      await repo.addScoresToCollection(c.id, [sid]);
      final gate = Completer<void>();
      final slow = _GatedRepo(db, ScoreFiles(tmp), gate);
      final score = (await repo.getScore(sid))!;
      bool? result;
      await tester.pumpWidget(MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  showSingleScoreCollectionsDialog(ctx, repo: slow, score: score)
                      .then((v) => result = v);
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开'));
      await tester.pump();
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      final btn = find.widgetWithText(FilledButton, '完成');
      expect(tester.widget<FilledButton>(btn).onPressed, isNull,
          reason: '加载中按钮置灰，不能提交空勾选');
      await tester.tap(btn, warnIfMissed: false);
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);
      gate.complete();
      for (var i = 0;
          i < 10 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
          i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(AlertDialog), findsOneWidget, reason: '加载中点击不关闭弹窗');
      expect(slow.setCalls, 0);
      expect((await repo.collectionIdsByScore())[sid], [c.id],
          reason: '原有归属不能被清空');
      // 加载完成后正常保存路径仍可用。
      final enabled = find.widgetWithText(FilledButton, '完成');
      expect(tester.widget<FilledButton>(enabled).onPressed, isNotNull);
      await tester.tap(enabled);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(result, isTrue);
      expect((await repo.collectionIdsByScore())[sid], [c.id]);
    });
  });

  group('多选筛选纯逻辑（维内 OR / 跨维 AND）', () {
    test('matchesAny / 类型 OR', () {
      expect(matchesAny(<String>{}, 'pdf'), isTrue);
      expect(matchesAny({'pdf', 'image'}, 'pdf'), isTrue);
      expect(matchesAny({'pdf', 'image'}, 'gtp'), isFalse);
    });

    test('合集 OR 含未归类', () {
      expect(matchesCollectionFilter({}, [1]), isTrue);
      expect(matchesCollectionFilter({1, 2}, [2]), isTrue);
      expect(matchesCollectionFilter({1, 2}, [3]), isFalse);
      // 未归类：无合集的曲命中；有合集的不命中。
      expect(matchesCollectionFilter({unclassifiedKey}, []), isTrue);
      expect(matchesCollectionFilter({unclassifiedKey}, [1]), isFalse);
      // 未归类 + 具体合集一起多选。
      expect(matchesCollectionFilter({unclassifiedKey, 1}, []), isTrue);
      expect(matchesCollectionFilter({unclassifiedKey, 1}, [1]), isTrue);
      expect(matchesCollectionFilter({unclassifiedKey, 1}, [2]), isFalse);
    });

    test('胶囊文案：全部 / 单名 / +N', () {
      expect(multiCapsuleLabel('类型', []), '类型: 全部');
      expect(multiCapsuleLabel('类型', ['PDF']), '类型: PDF');
      expect(multiCapsuleLabel('类型', ['PDF', '图片']), '类型: PDF +1');
      expect(multiCapsuleLabel('调弦', ['DADGAD', 'Open D', 'Drop D']),
          '调弦: DADGAD +2');
    });
  });
}

/// 合集列表读取可被闸门卡住的仓库替身（模拟弹窗加载中）。
class _GatedRepo extends ScoreRepository {
  _GatedRepo(super.db, super.files, this.gate);
  final Completer<void> gate;
  int setCalls = 0;

  @override
  Future<List<ScoreCollection>> listCollections() async {
    await gate.future;
    return super.listCollections();
  }

  @override
  Future<void> setScoreCollections(int scoreId, Set<int> collectionIds) {
    setCalls++;
    return super.setScoreCollections(scoreId, collectionIds);
  }
}

/// 1×1 合法 PNG（importScore 需要可解码图片）。
List<int> _tinyPng() {
  // 最小 PNG：签名 + IHDR + IDAT + IEND（1x1 灰度）。
  return [
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x00, 0x00, 0x00, 0x00, 0x3A, 0x7E, 0x9B,
    0x55, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
  ];
}
