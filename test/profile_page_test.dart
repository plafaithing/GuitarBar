import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/practice_timer.dart';
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/ui/profile/profile_page.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('13.4：个人中心不再有识谱模型入口', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        // ProfilePage 是页面内容（壳由 root 提供），测试补 Scaffold。
        home: const Scaffold(body: ProfilePage()))));
    // 固定 pump 代替 pumpAndSettle：打卡流（drift watch）在 FakeAsync 下
    // 会持续调度帧，pumpAndSettle 永不收敛（探针实测）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('识谱模型'), findsNothing);
    // 页面本体仍完整（外观分组在）。
    expect(find.text('外观'), findsOneWidget);
    // 先卸载再推时钟：drift watch 取消订阅后会用 Timer.run 短暂保留查询
    // 缓存（drift stream_queries.dart 注释明示），不清会让 timersPending
    // 不变量在测试收尾炸掉。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  testWidgets('循环间预备拍开关：默认开；点按后关闭并落库', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('循环间预备拍'), findsOneWidget);
    expect(find.text('每次回到 A 点前打一小节'), findsOneWidget,
        reason: '缺省 = 开（与 12-01 定稿的循环间预备拍一致）');
    // 设置面板里"调试模式"也有一枚 Switch——按所在行定位本项的开关。
    final row = find
        .ancestor(of: find.text('循环间预备拍'), matching: find.byType(Row))
        .first;
    final switchFinder = find.descendant(of: row, matching: find.byType(Switch));
    expect(tester.widget<Switch>(switchFinder).value, isTrue);
    // 该行在练习面板下方，默认 600 高的测试窗口里落在屏幕外——先滚进
    // 可视区再点（否则 tap 落空）。
    await tester.ensureVisible(switchFinder);
    await tester.pump();
    await tester.tap(switchFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(theme.countInOnLoops, isFalse);
    expect(find.text('只在第一次回到 A 点前打一小节'), findsOneWidget);
    final saved = await (db.select(db.settings)
          ..where((t) => t.key.equals('countInOnLoops')))
        .getSingleOrNull();
    expect(saved?.value, '0', reason: '设置需落库，下次打开仍生效');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  testWidgets('窄宽度（360，小屏平板下半屏）不溢出（12-03 复核发现，12-04 修）',
      (tester) async {
    // 复核探针实锤：外观设置的分段按钮溢出 53px、数据面板导出按钮行
    // 溢出 23px。
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull, reason: '360 宽下页面不应溢出');
    expect(find.text('外观'), findsOneWidget);
    expect(find.text('循环间预备拍'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  testWidgets('设置页不放入曲谱播放音量（它放在曲谱页的播放条上）', (tester) async {
    // 2026-12-08 用户需求：音量是播放时随时要调的，不该让用户切到设置页。
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(Slider), findsNothing);
    expect(find.textContaining('曲谱播放音量'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });
}
