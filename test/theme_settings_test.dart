import 'dart:io' show Platform;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/dark_score_tone.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/main.dart' show applyUiScale;
import 'package:guitarbar/state/theme_settings.dart';

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('load 默认 system', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.mode, ThemeMode.system);
  });

  test('setMode(dark) → 新实例 load 得 dark', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    await s.setMode(ThemeMode.dark);
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.mode, ThemeMode.dark);
  });

  test('setMode(system) 往返', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    await s.setMode(ThemeMode.dark);
    await s.setMode(ThemeMode.system);
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.mode, ThemeMode.system);
  });

  test('toggleDebugDiagnostics 往返持久化', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.debugDiagnostics, isFalse);
    await s.toggleDebugDiagnostics();
    expect(s.debugDiagnostics, isTrue);
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.debugDiagnostics, isTrue);
    await s2.toggleDebugDiagnostics();
    final s3 = ThemeSettingsState(db);
    await s3.load();
    expect(s3.debugDiagnostics, isFalse);
  });

  test('循环间预备拍开关：默认开，往返持久化', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.countInOnLoops, isTrue, reason: '缺省 = 每次回 A 前都打一小节');
    await s.setCountInOnLoops(false);
    expect(s.countInOnLoops, isFalse);
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.countInOnLoops, isFalse);
    await s2.setCountInOnLoops(true);
    final s3 = ThemeSettingsState(db);
    await s3.load();
    expect(s3.countInOnLoops, isTrue);
  });

  test('曲谱播放音量：默认 1，设置后持久化，越界自动限制在 0–1', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.scoreVolume, 1.0);
    await s.setScoreVolume(0.35);
    expect(s.scoreVolume, closeTo(0.35, 1e-9));
    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.scoreVolume, closeTo(0.35, 1e-3), reason: '重新打开仍是 0.35');
    await s2.setScoreVolume(5);
    expect(s2.scoreVolume, 1.0, reason: '上限 1');
    await s2.setScoreVolume(-1);
    expect(s2.scoreVolume, 0.0, reason: '下限 0');
  });

  test('界面缩放默认档位：iOS/iPadOS 115%，桌面 100%；切换落库并重新加载',
      () async {
    final theme = ThemeSettingsState(db);
    await theme.load();
    final expectedDefault = Platform.isIOS ? 1.15 : 1.0;
    expect(ThemeSettingsState.defaultUiScale, expectedDefault);
    expect(theme.uiScale, expectedDefault);

    await theme.setUiScale(1.3);
    expect(theme.uiScale, 1.3);
    final saved = await (db.select(db.settings)
          ..where((t) => t.key.equals('uiScale')))
        .getSingleOrNull();
    expect(saved?.value, '1.3');

    final reloaded = ThemeSettingsState(db);
    await reloaded.load();
    expect(reloaded.uiScale, 1.3);
  });

  test('深色护眼设置：默认值、持久化往返与越界夹持', () async {
    final s = ThemeSettingsState(db);
    await s.load();
    expect(s.darkScoreTone, DarkScoreTone.invert);
    expect(s.darkScoreSoftBrightness, closeTo(0.68, 1e-9));
    expect(s.allowPerScoreDarkTone, isTrue);

    await s.setDarkScoreTone(DarkScoreTone.soft);
    await s.setDarkScoreSoftBrightness(0.75);
    await s.setAllowPerScoreDarkTone(false);
    expect(s.darkScoreTone, DarkScoreTone.soft);
    expect(s.darkScoreSoftBrightness, closeTo(0.75, 1e-9));
    expect(s.allowPerScoreDarkTone, isFalse);

    final s2 = ThemeSettingsState(db);
    await s2.load();
    expect(s2.darkScoreTone, DarkScoreTone.soft);
    expect(s2.darkScoreSoftBrightness, closeTo(0.75, 1e-6));
    expect(s2.allowPerScoreDarkTone, isFalse);
    for (final key in [
      'darkScoreTone',
      'darkScoreSoftBrightness',
      'allowPerScoreDarkTone',
    ]) {
      final row = await (db.select(db.settings)
            ..where((t) => t.key.equals(key)))
          .getSingleOrNull();
      expect(row, isNotNull, reason: '应写入现有 settings 表：$key');
    }

    // 越界值夹持到 0.48..0.86。
    await s2.setDarkScoreSoftBrightness(0.1);
    expect(s2.darkScoreSoftBrightness, closeTo(0.48, 1e-9));
    await s2.setDarkScoreSoftBrightness(5);
    expect(s2.darkScoreSoftBrightness, closeTo(0.86, 1e-9));
    // 旧值/非法值直接写库：加载回落默认。
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'darkScoreTone', value: 'bogus'));
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(
            key: 'darkScoreSoftBrightness', value: '0.99'));
    final s3 = ThemeSettingsState(db);
    await s3.load();
    expect(s3.darkScoreTone, DarkScoreTone.invert);
    expect(s3.darkScoreSoftBrightness, closeTo(0.68, 1e-9));
  });

  group('界面缩放后整窗布局（iPad 尺寸）', () {
    void configureView(WidgetTester tester, Size size,
        {double top = 0, double bottom = 0}) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      tester.view.padding = FakeViewPadding(top: top, bottom: bottom);
      tester.view.viewPadding = FakeViewPadding(top: top, bottom: bottom);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.view.resetViewPadding);
    }

    Widget probeApp(double scale) => MaterialApp(
          builder: (context, child) => applyUiScale(context, child, scale),
          home: const _ScaleProbeRoot(),
        );

    void expectInsideScreen(WidgetTester tester, Size size, String label) {
      final rect = tester.getRect(find.byKey(Key(label)));
      const eps = 0.01;
      expect(rect.left, greaterThanOrEqualTo(-eps),
          reason: '$label 左越界：$rect（屏幕 $size）');
      expect(rect.top, greaterThanOrEqualTo(-eps),
          reason: '$label 上越界：$rect（屏幕 $size）');
      expect(rect.right, lessThanOrEqualTo(size.width + eps),
          reason: '$label 右越界：$rect（屏幕 $size）');
      expect(rect.bottom, lessThanOrEqualTo(size.height + eps),
          reason: '$label 下越界：$rect（屏幕 $size）');
      expect(rect.width, greaterThan(0), reason: '$label 宽度为 0');
      expect(rect.height, greaterThan(0), reason: '$label 高度为 0');
    }

    Future<void> expectInteractiveWithinScreen(
        WidgetTester tester, Size size, double scale, {double top = 0}) async {
      await tester.pumpWidget(probeApp(scale));
      await tester.pumpAndSettle();

      expectInsideScreen(tester, size, 'probe-appbar');
      expectInsideScreen(tester, size, 'probe-nav');

      // 顶栏确实被放大了（不是只改了 MediaQuery.size）；状态栏安全区
      // 折算后乘回屏幕应保持真实像素（top），不随缩放放大。
      final appBar = tester.getRect(find.byKey(const Key('probe-appbar')));
      expect(appBar.height, closeTo(top + kToolbarHeight * scale, 0.6),
          reason: '顶栏高度应按缩放比放大且安全区不放大');

      // 放大后底栏仍然能点中正确页签。
      await tester.tap(find.byIcon(Icons.home_repair_service));
      await tester.pumpAndSettle();
      expect(find.text('当前页签 1'), findsOneWidget,
          reason: '点击底栏第二项应切到工具箱');
      await tester.tap(find.byIcon(Icons.person));
      await tester.pumpAndSettle();
      expect(find.text('当前页签 2'), findsOneWidget,
          reason: '点击底栏第三项应切到个人中心');
    }

    testWidgets('横屏 1194×834、130%：顶栏与底栏完整在屏内且可点击',
        (tester) async {
      const size = Size(1194, 834);
      configureView(tester, size);
      await expectInteractiveWithinScreen(tester, size, 1.3);
    });

    testWidgets('竖屏 834×1194、130%：顶栏与底栏完整在屏内且可点击',
        (tester) async {
      const size = Size(834, 1194);
      configureView(tester, size);
      await expectInteractiveWithinScreen(tester, size, 1.3);
    });

    testWidgets('iPad 默认 115%（竖屏 + 安全区）：底栏不被裁掉',
        (tester) async {
      const size = Size(834, 1194);
      configureView(tester, size, top: 24, bottom: 20);
      await expectInteractiveWithinScreen(tester, size, 1.15, top: 24);
    });

    testWidgets('桌面 100%：原样布局（顶栏 56 高、底栏贴底）', (tester) async {
      const size = Size(1280, 800);
      configureView(tester, size);
      await tester.pumpWidget(probeApp(1.0));
      await tester.pumpAndSettle();
      final appBar = tester.getRect(find.byKey(const Key('probe-appbar')));
      final nav = tester.getRect(find.byKey(const Key('probe-nav')));
      expect(appBar.height, kToolbarHeight);
      expect(appBar.width, size.width);
      expect(nav.bottom, closeTo(size.height, 0.01));
      expectInsideScreen(tester, size, 'probe-appbar');
      expectInsideScreen(tester, size, 'probe-nav');
    });
  });
}

class _ScaleProbeRoot extends StatefulWidget {
  const _ScaleProbeRoot();

  @override
  State<_ScaleProbeRoot> createState() => _ScaleProbeRootState();
}

class _ScaleProbeRootState extends State<_ScaleProbeRoot> {
  int _tab = 0;
  static const _labels = ['调音器', '工具箱', '个人中心'];
  static const _icons = [
    Icons.music_note,
    Icons.home_repair_service,
    Icons.person,
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        key: const Key('probe-appbar'),
        title: Text(_labels[_tab]),
      ),
      body: Center(child: Text('当前页签 $_tab')),
      bottomNavigationBar: NavigationBar(
        key: const Key('probe-nav'),
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: [
          for (var i = 0; i < _labels.length; i++)
            NavigationDestination(icon: Icon(_icons[i]), label: _labels[i]),
        ],
      ),
    );
  }
}
