// 主界面外壳（2026-12-11 全局界面统一）：宽屏侧栏底部的练习计时卡、
// 窄屏底栏的三个页签、窄屏顶栏的练习计时按钮。
import 'dart:async' show unawaited;
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/mic_pitch_stream.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/practice_timer.dart';
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/tuning_jump.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/root.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:provider/provider.dart';

import 'font_setup.dart';

/// 本机有微软雅黑时加载它：360 宽的用例要用真实字体的宽度来排版（测试
/// 默认字体每个字占一个方块，页面会被撑得溢出）。字体文件不存在时跳过
/// 那条用例。
final _wasapiChannel = const EventChannel('guitarbar/wasapi_capture');

/// 假 WASAPI 通道：一打开就回格式，用来数开/停次数。
class _FakeWasapi extends MockStreamHandler {
  int listens = 0;
  int cancels = 0;

  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) {
    listens++;
    events.success(const {
      'type': 'format',
      'sampleRate': 48000,
      'channels': 1,
      'format': 'float32',
      'raw': true,
    });
  }

  @override
  void onCancel(Object? arguments) {
    cancels++;
  }
}

final _hasRealFont = File(r'C:\Windows\Fonts\msyh.ttc').existsSync();

void main() {
  setUpAll(() async {
    if (_hasRealFont) await loadScoreFonts();
  });

  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    PracticeTimer.init(db);
    // window_manager / record 插件通道（主界面与调音器页启动时调用）。
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final ch in const ['window_manager', 'com.llfbandit.record/messages']) {
      m.setMockMethodCallHandler(MethodChannel(ch), (call) async => null);
    }
  });

  tearDown(() async {
    // 必须 await：不等关闭完成，flutter_test 会报 Timer 残留。
    await db.close();
  });

  Future<void> pumpRoot(WidgetTester tester, Size size) async {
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
        ChangeNotifierProvider<TuningJump>.value(value: TuningJump()),
        ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: const RootPage(),
      ),
    ));
    // 调音器页里有周期性定时器，用固定帧推进，不用 pumpAndSettle。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  /// 卸载整棵树并让页面里的周期定时器走完：否则 tearDown 关数据库时会
  /// 等着仍在监听的查询，直到超时。
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    // 调音器页销毁时会停麦克风；平台通道回包要在真实事件循环里跑完，
    // 否则 AudioRecorder 的信号量会卡在后面的用例里。
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await tester.pump();
    }
  }

  // 放最前面：麦克风单例（AudioRecorder 的信号量）在测试环境里只有首个
  // 用例能可靠跑通平台通道调用，后面的用例拿到的 listDevices/stop 会挂起。
  testWidgets('切到工具箱页签停止麦克风，切回调音器恢复采集', (tester) async {
    final m =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // 录音权限放行；采集走假 WASAPI 通道（测试里不碰真设备）。
    m.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? true : null);
    final wasapi = _FakeWasapi();
    m.setMockStreamHandler(_wasapiChannel, wasapi);
    addTearDown(() {
      m.setMockStreamHandler(_wasapiChannel, null);
      MicPitchStream.I.recordStreamForTest = null;
    });
    await pumpRoot(tester, const Size(1150, 780));
    Future<void> waitCapture(bool on) async {
      for (var i = 0; i < 30 && (MicPitchStream.I.captureMode.isNotEmpty) != on; i++) {
        // 停采集要等平台通道的 cancel 回包，fake async 里要放真实事件循环。
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    try {
      await waitCapture(true);
      expect(MicPitchStream.I.captureMode, 'wasapi-raw', reason: '调音器页签采集开启');
      expect(wasapi.listens, 1);

      // 切到工具箱：麦克风停止。
      await tester.tap(find.text('工具箱').first);
      await tester.pump();
      await waitCapture(false);
      expect(MicPitchStream.I.captureMode, isEmpty, reason: '离开调音器页签应停止采集');
      expect(wasapi.cancels, 1);

      // 切回调音器：此前是开的状态，自动恢复采集。
      await tester.tap(find.text('调音器').first);
      await tester.pump();
      await waitCapture(true);
      expect(MicPitchStream.I.captureMode, 'wasapi-raw',
          reason: '回到调音器页签应恢复采集');
      expect(wasapi.listens, 2);
    } finally {
      // 收尾：把麦克风停干净，避免影响后续用例（fake async 要搭配真实事件循环）。
      unawaited(MicPitchStream.I.stop());
      for (var i = 0; i < 10 && MicPitchStream.I.captureMode.isNotEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await unmount(tester);
    }
  });

  testWidgets('宽屏侧栏底部的练习计时卡：一键开始和停止；不足 30 秒不计入打卡并提示', (tester) async {
    await pumpRoot(tester, const Size(1150, 780));
    // 调音器页签启动时会自动开麦克风，测试环境里必然失败并弹出一条 2 秒
    // 的提示；提示条在窗口左下角，正好盖住侧栏底部的计时卡。等它淡出并
    // 多走两帧让它从树上摘掉，再点计时卡。
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    // 个人中心页（常驻保活）里也有一个"开始练习"，用键锁定侧栏里的这个。
    final startButton = find.byKey(const Key('side-nav-timer'));
    expect(startButton, findsOneWidget);

    await tester.tap(startButton);
    await tester.pump();
    expect(PracticeTimer.I.running, isTrue);
    expect(find.text('停止 0:00'), findsOneWidget);

    // 开始后立刻停止：时长不足 30 秒，不写入打卡记录，并提示原因。
    await tester.tap(startButton);
    await tester.pump();
    expect(PracticeTimer.I.running, isFalse);
    // 提示只在按下按钮的地方出一条（提示条）。
    expect(
        find.descendant(
            of: find.byType(SnackBar),
            matching: find.text('练习不足 30 秒，未计入打卡')),
        findsOneWidget);
    expect(find.text('开始练习'), findsWidgets);
    expect(await db.select(db.practiceSessions).get(), isEmpty);
    await unmount(tester);
  });

  testWidgets('窄屏底栏保持三个页签：调音器、工具箱、个人中心', (tester) async {
    // 520 宽仍是窄屏布局（< 900）。测试环境的字体每个字都占一个方块，
    // 更窄时调音器页顶部一行会因字体过宽报溢出，那是测试字体的假象。
    await pumpRoot(tester, const Size(520, 900));
    final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(
        [for (final d in bar.destinations) (d as NavigationDestination).label],
        ['调音器', '工具箱', '个人中心']);
    expect(bar.selectedIndex, 0);
    await unmount(tester);
  });

  testWidgets('工具箱卡片上的曲数随曲谱库实时更新', (tester) async {
    await pumpRoot(tester, const Size(1150, 780));
    await tester.tap(find.text('工具箱').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('已收录 0 首'), findsOneWidget);

    // 曲谱表一变（这里是导入了一份新曲谱），不用回到这一页，曲数自己更新。
    await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '新曲', sourceType: 'gtp', sourcePath: ''));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('已收录 1 首'), findsOneWidget);
    await unmount(tester);
  });

  // iPad 竖屏宽度下显示"开始练习"，手机宽度（< 400）下缩短为"练习"。
  for (final (size, startLabel) in const [
    (Size(834, 1194), '开始练习'),
    (Size(360, 740), '练习'),
  ]) {
    testWidgets('窄屏顶栏的练习按钮（宽 ${size.width.toInt()}）：一键开始和停止，不足 30 秒提示且不写库', (tester) async {
      if (!_hasRealFont) return;
      await pumpRoot(tester, size);
      final button = find.byKey(const Key('appbar-timer'));
      expect(button, findsOneWidget);
      expect(find.descendant(of: button, matching: find.text(startLabel)),
          findsOneWidget);
      expect(tester.takeException(), isNull, reason: '顶栏不应溢出');

      // 切到底栏的另一个页签，顶栏按钮仍然在。
      await tester.tap(find.text('工具箱').last);
      await tester.pump(const Duration(milliseconds: 300));
      expect(button, findsOneWidget);

      await tester.tap(button);
      await tester.pump();
      expect(PracticeTimer.I.running, isTrue);
      expect(find.descendant(of: button, matching: find.text('0:00')),
          findsOneWidget);

      await tester.tap(button);
      await tester.pump();
      expect(PracticeTimer.I.running, isFalse);
      expect(find.descendant(of: button, matching: find.text(startLabel)),
          findsOneWidget);
      // 提示只出一条（提示条），并且这次停止没有写进打卡。
      expect(find.text('练习不足 30 秒，未计入打卡'), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(SnackBar),
              matching: find.text('练习不足 30 秒，未计入打卡')),
          findsOneWidget);
      expect(await db.select(db.practiceSessions).get(), isEmpty);
      await unmount(tester);
    });
  }
}
