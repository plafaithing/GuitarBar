import 'dart:convert';
import 'dart:io';

// FileSelectorPlatform / XFile 测试替身挂 instance 用。
// ignore: unnecessary_import
import 'package:file_selector/file_selector.dart';
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:drift/drift.dart' hide isNull, Column;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/dark_score_tone.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/data/file_export_channel.dart';
import 'package:guitarbar/state/practice_timer.dart';
import 'package:guitarbar/state/shortcut_settings.dart';
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/profile/profile_page.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

class _FakeBackupSelector extends FileSelectorPlatform {
  XFile? result;

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async =>
      result;
}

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
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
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

  testWidgets('设置页列出曲谱详情页快捷键（2026-12-16 用户需求）', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 面板在列表下方：滚到可见再断言。
    await tester.scrollUntilVisible(find.text('曲谱详情页快捷键'), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('曲谱详情页快捷键'), findsOneWidget);
    // 默认折叠：点标题行展开后才看到各动作。
    expect(find.text('播放 / 暂停'), findsNothing);
    await tester.tap(find.byKey(const Key('collapse-shortcuts')));
    await tester.pumpAndSettle();
    expect(find.text('播放 / 暂停'), findsOneWidget);
    expect(find.text('沉浸全屏（播放条收成小圆球，点球展开）'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  testWidgets('快捷键面板可改键：捕获新键落库；撞键拒绝（2026-12-16）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    final sc = ShortcutSettings(db);
    await sc.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>.value(value: sc),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.scrollUntilVisible(find.text('曲谱详情页快捷键'), 200,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.byKey(const Key('collapse-shortcuts')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('shortcut-key-play')));
    await tester.pump();
    // 点 play 键帽 → 捕获对话框 → 按 P 改键。
    await tester.tap(find.byKey(const Key('shortcut-key-play')));
    await tester.pumpAndSettle();
    expect(find.text('按下新按键（Esc 取消）'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pumpAndSettle();
    expect(sc.keyFor(ScoreShortcut.play), LogicalKeyboardKey.keyP);
    // 撞键：再改 play 按 R（replay 占用）→ 提示且保持 P。
    await tester.tap(find.byKey(const Key('shortcut-key-play')));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.pumpAndSettle();
    expect(sc.keyFor(ScoreShortcut.play), LogicalKeyboardKey.keyP);
    expect(find.textContaining('已用于'), findsOneWidget);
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
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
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

  testWidgets('2.0：窄屏不重复页标题；正文无第二个「开始练习」入口；热力图文案为点选',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 窄屏（< 900）：标题交给 RootPage 顶栏，正文不再重复。
    expect(find.text('个人中心'), findsNothing);
    // 本页不再有「开始练习」按钮（全页唯一入口在顶栏 / 侧栏）。
    expect(find.text('开始练习'), findsNothing);
    expect(find.text('本次'), findsOneWidget);
    expect(find.text('点选日期查看详情'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  testWidgets('停止不足 30 秒：不落库并提示（2026-12 规格书 2.6.1 防误触）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 主计时入口在全局顶栏 / 侧栏（本页只显示本次时长）；这里直接开始计时，
    // 再点统计区的「停止」（走同一套不足 30 秒确认）。
    await PracticeTimer.I.start();
    await tester.pump();
    expect(find.text('本次'), findsOneWidget);
    await tester.tap(find.text('停止'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('练习不足 30 秒，未计入打卡'), findsOneWidget);
    expect(await db.select(db.practiceSessions).get(), isEmpty,
        reason: '不足 30 秒的停止不得写入打卡库');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  testWidgets('练习记录明细：展开可见、单条删除后连续天数重算（规格书 2.6.1）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    final now = DateTime.now();
    final today0 = DateTime(now.year, now.month, now.day);
    final yesterday0 = today0.subtract(const Duration(days: 1));
    await db.into(db.practiceSessions).insert(
        PracticeSessionsCompanion.insert(
            startedAt: today0.add(const Duration(hours: 20)),
            endedAt: today0.add(const Duration(hours: 20, minutes: 10)),
            durationSeconds: 600,
            note: const Value('爬格子')));
    await db.into(db.practiceSessions).insert(
        PracticeSessionsCompanion.insert(
            startedAt: yesterday0.add(const Duration(hours: 20)),
            endedAt: yesterday0.add(const Duration(hours: 20, minutes: 5)),
            durationSeconds: 300));
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 今天 + 昨天 → 连续 2 天（页面里数字 2 仅此一处，可精确定位）。
    expect(find.text('2'), findsOneWidget);
    // 默认收起；展开后可见明细行。
    expect(find.textContaining('爬格子'), findsNothing);
    final toggle = find.text('最近练习记录');
    await tester.ensureVisible(toggle);
    await tester.pump();
    await tester.tap(toggle);
    await tester.pump();
    expect(find.textContaining('爬格子'), findsOneWidget);
    // 删今天那条（列表按时间倒序，第一条）→ 连续天数从 2 重算为 1。
    await tester.tap(find.byTooltip('删除此条记录').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('爬格子'), findsNothing);
    expect(await db.select(db.practiceSessions).get(), hasLength(1));
    expect(find.text('2'), findsNothing);
    expect(find.text('1'), findsOneWidget,
        reason: '删掉今天的记录后连续天数应重算为 1（昨天）');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  testWidgets('同一天两次不足一分钟的练习：今日 1 分钟，热力图今天的格子亮起',
      (tester) async {
    // 2026-12-12 用户实测：练了 32 秒和 49 秒，统计显示今日 1 分钟，热力图
    // 今天却是空的。
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    final now = DateTime.now();
    final today0 = DateTime(now.year, now.month, now.day);
    for (final (h, seconds) in [(17, 32), (18, 49)]) {
      await db.into(db.practiceSessions).insert(PracticeSessionsCompanion.insert(
          startedAt: today0.add(Duration(hours: h)),
          endedAt: today0.add(Duration(hours: h, seconds: seconds)),
          durationSeconds: seconds));
    }
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 统计卡片"今日"的数值：标签所在的竖列里，标签下面那个文字。
    final todayColumn = find
        .ancestor(of: find.text('今日（分）'), matching: find.byType(Column))
        .first;
    expect(
        find.descendant(of: todayColumn, matching: find.text('1')),
        findsOneWidget);
    // 热力图里今天的格子是最后一个有颜色的 16px 圆角格（今天之后可能还有
    // 不显示的补位格）：应当是最浅一档的琥珀色，而不是"没练"的底色。
    final cells = find.byWidgetPredicate((w) =>
        w is Container &&
        w.decoration is BoxDecoration &&
        (w.decoration as BoxDecoration).color != null &&
        (w.decoration as BoxDecoration).borderRadius ==
            BorderRadius.circular(3));
    final todayCell = tester.widget<Container>(cells.last);
    expect((todayCell.decoration as BoxDecoration).color,
        lightPalette.dataHue.withValues(alpha: 0.3));
    // 明细里两条记录按秒显示，不写成"0 分钟"。
    final toggle = find.text('最近练习记录');
    await tester.ensureVisible(toggle);
    await tester.pump();
    await tester.tap(toggle);
    await tester.pump();
    expect(find.text('32 秒'), findsOneWidget);
    expect(find.text('49 秒'), findsOneWidget);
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
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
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
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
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

  testWidgets('浅色模式不渲染暗色谱面护眼设置区', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('暗色谱面效果'), findsNothing);
    expect(find.text('暖黑反色'), findsNothing);
    expect(find.text('允许在曲谱页独立调节'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  testWidgets('深色模式：暗色谱面设置可切默认效果、调滑块、开关单曲独立调节',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final theme = ThemeSettingsState(db);
    await theme.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
      ChangeNotifierProvider<TuningState>(create: (_) => TuningState(db)..load()),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
      ChangeNotifierProvider<ShortcutSettings>(
          create: (_) => ShortcutSettings(db)..load()),
    ], child: MaterialApp(
        theme: GuitarBarTheme.dark(),
        home: const Scaffold(body: ProfilePage()))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 默认折叠：只有标题行；点开后才渲染设置项。
    expect(find.text('暗色谱面效果'), findsOneWidget);
    expect(find.text('暖黑反色'), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('collapse-dark-score')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('collapse-dark-score')));
    await tester.pumpAndSettle();

    expect(find.text('暖黑反色'), findsOneWidget);
    expect(find.text('柔光暗纸'), findsOneWidget);
    expect(find.text('原色'), findsOneWidget);
    expect(find.text('68%'), findsOneWidget);
    expect(find.text('允许在曲谱页独立调节'), findsOneWidget);
    expect(
        find.text('开启后可在 PDF/图片右下角按曲谱单独调整效果与柔光亮度；关闭则统一按全局默认显示'),
        findsOneWidget);

    // 切默认效果 → 柔光暗纸。
    await tester.ensureVisible(find.text('柔光暗纸'));
    await tester.pump();
    await tester.tap(find.text('柔光暗纸'));
    await tester.pump();
    expect(theme.darkScoreTone, DarkScoreTone.soft);

    // 拖滑块 → 亮度下降并更新百分比文案。
    final slider = find.byKey(const Key('dark-soft-brightness-slider'));
    await tester.ensureVisible(slider);
    await tester.pump();
    final before = theme.darkScoreSoftBrightness;
    await tester.drag(slider, const Offset(-80, 0));
    await tester.pump();
    expect(theme.darkScoreSoftBrightness, lessThan(before));
    expect(find.text('${(theme.darkScoreSoftBrightness * 100).round()}%'),
        findsOneWidget);

    // 关掉「允许在曲谱页独立调节」。
    final sw = find.descendant(
        of: find.byKey(const Key('allow-per-score-dark-tone')),
        matching: find.byType(Switch));
    await tester.ensureVisible(sw);
    await tester.pump();
    await tester.tap(sw);
    await tester.pump();
    expect(theme.allowPerScoreDarkTone, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  });

  // ---- R01 / R02：备份导出提示与 JSON 导入确认流程 ----

  Future<void> pumpRealProviders(
    WidgetTester tester,
    AppDatabase db, {
    ThemeSettingsState? theme,
    TuningState? tuning,
    ShortcutSettings? shortcuts,
    Directory? dataRoot,
  }) async {
    final themeState = theme ?? ThemeSettingsState(db);
    if (theme == null) await themeState.load();
    final tuningState = tuning ?? TuningState(db);
    if (tuning == null) await tuningState.load();
    final shortcutState = shortcuts ?? ShortcutSettings(db);
    if (shortcuts == null) await shortcutState.load();
    await tester.pumpWidget(MultiProvider(providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<ThemeSettingsState>.value(value: themeState),
      ChangeNotifierProvider<TuningState>.value(value: tuningState),
      ChangeNotifierProvider<ShortcutSettings>.value(value: shortcutState),
      ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
    ], child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(body: ProfilePage(dataRoot: dataRoot)))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> waitIo(WidgetTester tester, [int ms = 80]) async {
    await tester
        .runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
  }

  Future<void> pumpAway(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 10));
  }

  Future<void> tapDataButton(WidgetTester tester, String label) async {
    final finder = find.text(label);
    await tester.scrollUntilVisible(finder, 200,
        scrollable: find.byType(Scrollable).first);
    await tester.pump();
    await tester.tap(finder);
  }

  testWidgets('R01 导出 JSON 成功提示「已导出」，调用 iOS 导出通道',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    debugForceIOS = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel(fileExportChannelName);
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() {
      debugForceIOS = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
    await pumpRealProviders(tester, db);
    await tapDataButton(tester, '导出 JSON');
    await waitIo(tester);
    expect(calls.single.method, 'saveFile');
    expect((calls.single.arguments as Map)['name'], endsWith('.json'));
    expect(find.text('已导出'), findsOneWidget);
    await pumpAway(tester);
  });

  testWidgets('R01 导出 JSON 取消（false）静默不提示', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    debugForceIOS = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel(fileExportChannelName);
    messenger.setMockMethodCallHandler(channel, (call) async => false);
    addTearDown(() {
      debugForceIOS = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
    await pumpRealProviders(tester, db);
    await tapDataButton(tester, '导出 JSON');
    await waitIo(tester);
    expect(find.text('已导出'), findsNothing);
    expect(find.textContaining('导出失败'), findsNothing);
    await pumpAway(tester);
  });

  testWidgets('R01 导出 JSON 失败给出错误提示（可再点按钮重试）', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    debugForceIOS = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel(fileExportChannelName);
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'write_failed', message: '空间不足');
    });
    addTearDown(() {
      debugForceIOS = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
    await pumpRealProviders(tester, db);
    await tapDataButton(tester, '导出 JSON');
    await waitIo(tester);
    expect(find.textContaining('导出失败'), findsOneWidget);
    expect(find.text('已导出'), findsNothing);
    await pumpAway(tester);
  });

  testWidgets('R02 导入 JSON 确认对话框列计数；取消不改数据不写快照', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final tmp = Directory.systemTemp.createTempSync('gb-profile-cancel-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final oldSelector = FileSelectorPlatform.instance;
    addTearDown(() => FileSelectorPlatform.instance = oldSelector);
    final selector = _FakeBackupSelector();
    FileSelectorPlatform.instance = selector;

    // 现有数据：2 条打卡、1 个自定义调弦、3 项设置。
    for (final h in [9, 10]) {
      await db.into(db.practiceSessions).insert(PracticeSessionsCompanion.insert(
          startedAt: DateTime(2026, 1, 1, h),
          endedAt: DateTime(2026, 1, 1, h, 1),
          durationSeconds: 60,
          note: const Value('原始')));
    }
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '旧预设', notes: 'D2,A2,D3,G3,B3,E4'));
    for (final e in {
      'a4': '440',
      'themeMode': 'light',
      'currentTuning': 'custom-1',
    }.entries) {
      await db.into(db.settings).insertOnConflictUpdate(
          SettingsCompanion.insert(key: e.key, value: e.value));
    }

    selector.result = XFile.fromData(
        utf8.encode(jsonEncode({
          'version': 2,
          'sessions': [
            {
              'startedAt': 1000,
              'endedAt': 2000,
              'durationSeconds': 1,
              'note': '导入',
            }
          ],
          'presets': [
            {'id': 1, 'name': 'one', 'notes': 'D2,A2,D3,G3,B3,E4'},
            {'id': 2, 'name': 'two', 'notes': 'C2,A2,D3,G3,B3,E4'},
          ],
          'settings': {'a4': '432', 'themeMode': 'dark', 'countInOnLoops': '0'},
        })),
        name: 'backup.json');
    final snapshotDir = Directory(p.join(tmp.path, 'snapshots'))..createSync();

    await pumpRealProviders(tester, db, dataRoot: snapshotDir);
    await tapDataButton(tester, '导入 JSON');
    await waitIo(tester);

    expect(find.text('导入 JSON 备份'), findsOneWidget);
    expect(find.textContaining('打卡记录 2 条（备份含 1 条）'), findsOneWidget);
    expect(find.textContaining('自定义调弦 1 个（备份含 2 个）'), findsOneWidget);
    expect(find.textContaining('设置项 3 项（备份含 3 项）'), findsOneWidget);
    expect(find.textContaining('backup-prerestore-'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pump();
    // 原数据不变，也没有写快照。
    expect(await db.select(db.practiceSessions).get(), hasLength(2));
    expect((await db.select(db.tuningPresets).get()).single.name, '旧预设');
    expect((await db.select(db.settings).get()).any((s) => s.value == '432'),
        isFalse);
    expect(snapshotDir.listSync(), isEmpty);
    expect(find.textContaining('导入完成'), findsNothing);
    await pumpAway(tester);
  });

  testWidgets('R02 导入 JSON 确认后：快照落盘、数据替换、依赖状态刷新并提示',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final tmp = Directory.systemTemp.createTempSync('gb-profile-import-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final oldSelector = FileSelectorPlatform.instance;
    addTearDown(() => FileSelectorPlatform.instance = oldSelector);
    final selector = _FakeBackupSelector();
    FileSelectorPlatform.instance = selector;

    await db.into(db.practiceSessions).insert(PracticeSessionsCompanion.insert(
        startedAt: DateTime(2026, 1, 1, 9),
        endedAt: DateTime(2026, 1, 1, 9, 1),
        durationSeconds: 60,
        note: const Value('原始记录')));
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '旧预设', notes: 'D2,A2,D3,G3,B3,E4'));
    for (final e in {
      'a4': '440',
      'themeMode': 'light',
      'currentTuning': 'custom-1',
    }.entries) {
      await db.into(db.settings).insertOnConflictUpdate(
          SettingsCompanion.insert(key: e.key, value: e.value));
    }

    selector.result = XFile.fromData(
        utf8.encode(jsonEncode({
          'version': 2,
          'sessions': [
            {
              'startedAt': 1000,
              'endedAt': 2000,
              'durationSeconds': 1,
              'note': '导入',
            }
          ],
          'presets': [
            {'id': 1, 'name': 'one', 'notes': 'D2,A2,D3,G3,B3,E4'},
            {'id': 2, 'name': 'two', 'notes': 'C2,A2,D3,G3,B3,E4'},
          ],
          'settings': {
            'a4': '432',
            'themeMode': 'dark',
            'countInOnLoops': '0',
            'currentTuning': 'custom-1',
            'scoreShortcuts:${Platform.operatingSystem}': jsonEncode({
              ScoreShortcut.play.name: LogicalKeyboardKey.keyZ.keyId
            }),
          },
        })),
        name: 'backup.json');
    final snapshotDir = Directory(p.join(tmp.path, 'snapshots'))..createSync();

    final theme = ThemeSettingsState(db);
    await theme.load();
    final tuning = TuningState(db);
    await tuning.load();
    final shortcuts = ShortcutSettings(db);
    await shortcuts.load();
    expect(tuning.current.name, '旧预设');
    expect(theme.mode, ThemeMode.light);
    expect(shortcuts.keyFor(ScoreShortcut.play),
        LogicalKeyboardKey.space);

    await pumpRealProviders(tester, db,
        theme: theme, tuning: tuning, shortcuts: shortcuts, dataRoot: snapshotDir);
    await tapDataButton(tester, '导入 JSON');
    await waitIo(tester);
    expect(find.text('导入 JSON 备份'), findsOneWidget);
    await tester.tap(find.text('确认导入'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        final rows = await db.select(db.settings).get();
        if (rows.any((r) => r.key == 'a4' && r.value == '432')) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 数据替换
    expect((await db.select(db.practiceSessions).get()).single.note, '导入');
    final rows = await db.select(db.tuningPresets).get();
    expect(rows.map((r) => r.id), [1, 2]);
    expect(rows.map((r) => r.name), ['one', 'two']);
    // 恢复前快照落盘，内容是导入前的数据。
    final snapshots = snapshotDir.listSync();
    expect(snapshots, hasLength(1));
    final snapshotName = p.basename(snapshots.single.path);
    expect(snapshotName, startsWith('backup-prerestore-'));
    expect(snapshotName, endsWith('.json'));
    final snap = jsonDecode(File(snapshots.single.path).readAsStringSync())
        as Map<String, dynamic>;
    expect(snap['version'], 2);
    expect((snap['presets'] as List).single['name'], '旧预设');

    // 依赖状态统一刷新
    expect(theme.mode, ThemeMode.dark);
    expect(theme.countInOnLoops, isFalse);
    expect(tuning.a4, 432);
    expect(tuning.current.id, 'custom-1');
    expect(tuning.current.name, 'one');
    expect(tuning.custom.map((t) => t.name), ['one', 'two']);
    expect(shortcuts.keyFor(ScoreShortcut.play), LogicalKeyboardKey.keyZ);

    expect(find.textContaining('导入完成'), findsOneWidget);
    expect(find.textContaining('恢复前数据已存为 $snapshotName'), findsOneWidget);
    expect(find.textContaining('回退为标准调弦'), findsNothing);
    await pumpAway(tester);
  });

  testWidgets('R02 v1 备份当前调弦回退：确认框说明、完成后提示并回标准',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final tmp = Directory.systemTemp.createTempSync('gb-profile-v1-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final oldSelector = FileSelectorPlatform.instance;
    addTearDown(() => FileSelectorPlatform.instance = oldSelector);
    final selector = _FakeBackupSelector();
    FileSelectorPlatform.instance = selector;
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'a4', value: '440'));
    selector.result = XFile.fromData(
        utf8.encode(jsonEncode({
          'version': 1,
          'sessions': [],
          'presets': [
            {'name': 'one', 'notes': 'D2,A2,D3,G3,B3,E4'}
          ],
          'settings': {'a4': '432', 'currentTuning': 'custom-1'},
        })),
        name: 'v1.json');
    final snapshotDir = Directory(p.join(tmp.path, 'snapshots'))..createSync();
    final tuning = TuningState(db);
    await tuning.load();
    await pumpRealProviders(tester, db, tuning: tuning, dataRoot: snapshotDir);
    await tapDataButton(tester, '导入 JSON');
    await waitIo(tester);
    expect(
        find.textContaining('当前调弦在备份中无对应记录，导入后将回退为标准调弦'),
        findsOneWidget);
    await tester.tap(find.text('确认导入'));
    await tester.pump();
    await tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        final rows = await db.select(db.settings).get();
        if (rows.any((r) => r.key == 'a4' && r.value == '432')) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tuning.current.name, 'Standard');
    expect(
        (await db.select(db.settings).get())
            .any((r) => r.key == 'currentTuning'),
        isFalse);
    expect(find.textContaining('当前调弦已回退为标准调弦'), findsOneWidget);
    await pumpAway(tester);
  });

  testWidgets('R02 损坏的 JSON 文件：提示失败原因，不弹确认框不改数据',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PracticeTimer.init(db);
    final tmp = Directory.systemTemp.createTempSync('gb-profile-bad-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final oldSelector = FileSelectorPlatform.instance;
    addTearDown(() => FileSelectorPlatform.instance = oldSelector);
    final selector = _FakeBackupSelector();
    FileSelectorPlatform.instance = selector;
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'a4', value: '440'));
    selector.result = XFile.fromData(utf8.encode('{broken'), name: 'bad.json');

    await pumpRealProviders(tester, db);
    await tapDataButton(tester, '导入 JSON');
    await waitIo(tester);
    expect(find.text('导入 JSON 备份'), findsNothing);
    expect(find.textContaining('导入失败'), findsOneWidget);
    expect(find.textContaining('不是有效的 JSON'), findsOneWidget);
    expect((await db.select(db.settings).get()).single.value, '440');
    await pumpAway(tester);
  });
}
