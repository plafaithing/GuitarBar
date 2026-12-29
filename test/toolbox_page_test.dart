// 工具箱页（2.0 评审 UI 建议）：曲谱库排第一、继续上次曲谱、空库导入入口、
// 窄屏不重复页标题。
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/tuning_jump.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/scores/score_detail_page.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/toolbox/toolbox_page.dart';
import 'package:provider/provider.dart';

void main() {
  late Directory tmp;
  late AppDatabase db;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('toolbox');
    db = AppDatabase(NativeDatabase.memory());
  });
  tearDown(() async {
    // 页面未卸载时 drift 的 watch 流未关闭，db.close() 可能一直等；加超时
    // 避免单个用例失败后把整个测试进程挂住。
    await db.close().timeout(const Duration(seconds: 2), onTimeout: () {});
    tmp.deleteSync(recursive: true);
  });

  Future<void> pump(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final tuning = TuningState(db);
    await tuning.load();
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        ChangeNotifierProvider<TuningState>.value(value: tuning),
        ChangeNotifierProvider(create: (_) => TuningJump()),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(
          body: ToolboxPage(
            repoFactory: () => ScoreRepository(db, ScoreFiles(tmp)),
          ),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// 卸载页面并消费 drift watch 关闭时排的零时长 Timer。
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets('空库：曲谱库排第一，给导入第一份曲谱入口，没有继续入口', (tester) async {
    await pump(tester, const Size(900, 1200));
    // 2 列网格：曲谱库与和弦库同一行，曲谱库在左（第一格）。
    final lib = tester.getTopLeft(find.text('曲谱库'));
    final chord = tester.getTopLeft(find.text('和弦库'));
    final metro = tester.getTopLeft(find.text('节拍器'));
    expect(lib.dy, chord.dy);
    expect(lib.dx, lessThan(chord.dx), reason: '曲谱库排在第一格');
    expect(lib.dy, lessThan(metro.dy), reason: '曲谱库在第一行');
    expect(find.text('导入第一份曲谱'), findsOneWidget);
    expect(find.byKey(const Key('continue-last-score')), findsNothing);
    await unmount(tester);
  });

  testWidgets('继续上次曲谱：显示最近打开的曲谱，删除后入口消失', (tester) async {
    await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '旧曲', sourceType: 'gtp', sourcePath: ''));
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '最近练的曲子',
        sourceType: 'gtp',
        sourcePath: '',
        lastOpenedAt: Value(DateTime(2026, 12, 27, 20))));
    await pump(tester, const Size(900, 1200));
    expect(find.byKey(const Key('continue-last-score')), findsOneWidget);
    expect(find.text('继续上次曲谱'), findsOneWidget);
    expect(find.text('最近练的曲子'), findsOneWidget);
    expect(find.text('导入第一份曲谱'), findsNothing, reason: '有曲谱后空库入口消失');

    // 点继续入口 → 打开该曲谱详情页。
    await tester.tap(find.byKey(const Key('continue-last-score')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final detail = tester.widget<ScoreDetailPage>(find.byType(ScoreDetailPage));
    expect(detail.scoreId, id);
    // 返回后回到工具箱。
    Navigator.of(tester.element(find.byType(ScoreDetailPage))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ToolboxPage), findsOneWidget);

    // 删除该曲谱 → 入口消失，回退到剩下的曲谱。
    await (db.update(db.scores)..where((s) => s.id.equals(id)))
        .write(ScoresCompanion(deletedAt: Value(DateTime(2026, 12, 28))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('最近练的曲子'), findsNothing);
    expect(find.text('旧曲'), findsOneWidget, reason: '回退到下一首可继续的曲谱');

    // 全部删除 → 入口消失，重新出现空库导入入口。
    await (db.update(db.scores))
        .write(ScoresCompanion(deletedAt: Value(DateTime(2026, 12, 28))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('continue-last-score')), findsNothing);
    expect(find.text('导入第一份曲谱'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('标题：窄屏（< 900，由顶栏提供）正文不重复；宽屏显示一次', (tester) async {
    await pump(tester, const Size(800, 1000));
    expect(find.text('工具箱'), findsNothing, reason: '窄屏顶栏已有标题');
    await unmount(tester);
    await pump(tester, const Size(1100, 1000));
    expect(find.text('工具箱'), findsOneWidget);
    await unmount(tester);
  });
}
