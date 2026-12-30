// 调音页的读数与动画（2026-12-11 稳定性升级）：设计文档的 TW-01 至 TW-04。
// 音高来自注入的假流（每帧 43ms），时钟也由测试控制，不需要麦克风。
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:guitarbar/audio/guitar_audition.dart';
import 'package:guitarbar/audio/mic_pitch_stream.dart';
import 'package:guitarbar/audio/pitch_detector.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_tuning.dart';
import 'package:guitarbar/core/music/builtin_tunings.dart';
import 'package:guitarbar/core/music/note.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/tuning_jump.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/tuner/guitar_headstock.dart';
import 'package:guitarbar/ui/tuner/tuner_page.dart';
import 'package:provider/provider.dart';

import 'audition_fake.dart';
import 'font_setup.dart';

const _frameMs = 43;
final _ring = find.byKey(const Key('tuner-target-ring'));

/// 标准音高下，[name] 这个音偏离 [cents] 时的频率。
PitchEstimate _note(String name, double cents) => PitchEstimate(
      freq: Note.parse(name).frequency(440) * math.pow(2, cents / 1200).toDouble(),
      confidence: 0.9,
    );

/// 假的音高来源：每调用一次 [frame]，时钟前进 43ms 并送出一帧。
class _Feed {
  final controller = StreamController<PitchEstimate?>();
  int now = 0;

  /// 页面用的调弦状态（换调弦 / 改 A4 用）。
  late TuningState tuning;

  Future<void> frame(PitchEstimate? e, WidgetTester tester) async {
    now += _frameMs;
    controller.add(e);
    await tester.pump(const Duration(milliseconds: _frameMs));
  }

  /// 连续送出同一帧若干次。
  Future<void> play(WidgetTester tester, PitchEstimate? e, int frames) async {
    for (var i = 0; i < frames; i++) {
      await frame(e, tester);
    }
  }
}

Future<_Feed> _pumpTuner(WidgetTester tester,
    {VoidCallback? openSoundSettings,
    Duration gridFlow = Duration.zero,
    bool dark = false,
    GuitarAudition? audition}) async {
  // 画面高一些，仪表区和琴头不用滚动就能看到。
  tester.view.physicalSize = const Size(900, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final db = AppDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  final tuning = TuningState(db);
  await tuning.load();
  final feed = _Feed()..tuning = tuning;
  addTearDown(feed.controller.close);
  await tester.pumpWidget(MultiProvider(
    providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<TuningState>.value(value: tuning),
      ChangeNotifierProvider<TuningJump>.value(value: TuningJump()),
      ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
    ],
    child: MaterialApp(
      theme: dark ? GuitarBarTheme.dark() : GuitarBarTheme.light(),
      // 应用里调音页放在主界面的 Scaffold 里，这里同款。
      home: Scaffold(
          body: TunerPage(
              pitchStream: feed.controller.stream,
              nowMs: () => feed.now,
              // 表盘网格的流动一直循环，默认关掉：开着的话 pumpAndSettle
              // 等不到画面稳定。
              gridFlow: gridFlow,
              openSoundSettings: openSoundSettings,
              audition: audition)),
    ),
  ));
  await tester.pump();
  return feed;
}

/// 把琴音送出去并等指针停稳，返回停稳后目标环中心的横坐标。
/// [frames] = 送出的帧数（起音的头两帧会被丢弃）。
Future<double> _settledX(_Feed feed, WidgetTester tester, PitchEstimate e,
    {int frames = 6}) async {
  await feed.play(tester, e, frames);
  await tester.pumpAndSettle();
  return tester.getCenter(_ring).dx;
}

double _midX(WidgetTester tester) =>
    tester.getRect(find.byType(TunerPage)).center.dx;

// —— R03：真实 `_startMic` 路径（权限/设备失败与恢复）的接缝夹具 ——
const _wasapiChannel = EventChannel('guitarbar/wasapi_capture');

/// 替换权限、设备枚举与 WASAPI 通道，记录开/停流次数，不碰真实设备。
class _MicHarness {
  bool permitted = true;
  List<InputDevice> devices = [];
  bool failDevice = false;
  int permissionCalls = 0;
  int listens = 0;
  int cancels = 0;
  int active = 0;
  int maxActive = 0;
  final openedDeviceIds = <String>[];

  void install() {
    final mic = MicPitchStream.I;
    mic.hasPermissionForTest = () async {
      permissionCalls++;
      return permitted;
    };
    mic.listDevicesForTest = () async => List.of(devices);
    mic.recordStreamForTest = (config) async {
      if (failDevice) {
        throw PlatformException(code: 'open_failed', message: '设备被占用');
      }
      return const Stream<Uint8List>.empty();
    };
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => null);
    m.setMockStreamHandler(_wasapiChannel, _FakeWasapi(this));
  }

  void uninstall() {
    final mic = MicPitchStream.I;
    mic.hasPermissionForTest = null;
    mic.listDevicesForTest = null;
    mic.recordStreamForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(_wasapiChannel, null);
  }
}

class _FakeWasapi extends MockStreamHandler {
  _FakeWasapi(this.mic);
  final _MicHarness mic;
  int _open = 0;

  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) {
    _open++;
    mic.listens++;
    mic.openedDeviceIds.add((arguments as Map)['deviceId'] as String? ?? '');
    mic.active++;
    if (mic.active > mic.maxActive) mic.maxActive = mic.active;
    if (mic.failDevice) {
      events.success(const {'type': 'error'});
    } else {
      events.success(const {
        'type': 'format',
        'sampleRate': 48000,
        'channels': 1,
        'format': 'float32',
        'raw': true,
      });
    }
  }

  @override
  void onCancel(Object? arguments) {
    if (_open <= 0) return;
    _open--;
    mic.cancels++;
    mic.active--;
  }
}

class _RealFeed {
  final active = ValueNotifier<bool>(true);
  int now = 0;
  late TuningState tuning;
}

Future<void> _flush(WidgetTester tester, {int rounds = 12}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 4)));
    await tester.pump(const Duration(milliseconds: 10));
  }
}

Future<void> _waitFor(
    WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 30 && !ready(); i++) {
    await _flush(tester, rounds: 2);
  }
}

Future<_RealFeed> _pumpMicTuner(WidgetTester tester,
    {String? savedDeviceId}) async {
  tester.view.physicalSize = const Size(900, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final db = AppDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  if (savedDeviceId != null) {
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'micDeviceId', value: savedDeviceId));
  }
  final tuning = TuningState(db);
  await tuning.load();
  final feed = _RealFeed()..tuning = tuning;
  addTearDown(feed.active.dispose);
  await tester.pumpWidget(MultiProvider(
    providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider<TuningState>.value(value: tuning),
      ChangeNotifierProvider<TuningJump>.value(value: TuningJump()),
      ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
    ],
    child: MaterialApp(
      theme: GuitarBarTheme.light(),
      home: Scaffold(
        body: ValueListenableBuilder<bool>(
          valueListenable: feed.active,
          builder: (_, active, _) => TunerPage(
              active: active,
              nowMs: () => feed.now,
              gridFlow: Duration.zero),
        ),
      ),
    ),
  ));
  await _flush(tester);
  return feed;
}

Future<void> _cleanupMic(WidgetTester tester) async {
  unawaited(MicPitchStream.I.stop());
  for (var i = 0; i < 40 && MicPitchStream.I.captureMode.isNotEmpty; i++) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 5));
  await _flush(tester);
}

void main() {
  setUp(() {
    // 录音插件的平台通道打桩：AudioRecorder 构造/停止都走它，测试环境
    // 不连真实设备（R03 用例在此基础上再替换权限/流/设备枚举）。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async => null);
  });

  testWidgets('TW-01 断音期间目标环留在原地，不弹回中轴', (tester) async {
    final feed = await _pumpTuner(tester);
    // A2 偏低约 56 音分：指针位置限制在 -50。
    final settled = await _settledX(feed, tester, _note('A2', -56));
    expect(settled, lessThan(_midX(tester) - 200), reason: '偏低 50 音分：环在左侧');

    // 声音断了 400ms：环必须还在原地。
    await feed.frame(null, tester);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(tester.getCenter(_ring).dx, closeTo(settled, 1.0),
        reason: '断音 400ms 内读数保留，不归零');
    expect(tester.getCenter(_ring).dx, lessThan(_midX(tester) - 20));
    expect(find.text('56 音分 偏低'), findsOneWidget, reason: '胶囊保留读数');
  });

  testWidgets('TW-02 断音超过 950ms 才回到空闲：环滑回中轴，显示 --', (tester) async {
    final feed = await _pumpTuner(tester);
    await _settledX(feed, tester, _note('A2', -56));

    // 声音断了：过了 1 秒多都没有有效帧（时钟随真实时间流逝），下一帧
    // 到来时已超过 950ms，回到空闲。
    await feed.frame(null, tester);
    feed.now += 1000;
    await tester.pump(const Duration(milliseconds: 1000));
    await feed.frame(null, tester);
    await tester.pumpAndSettle();
    expect(tester.getCenter(_ring).dx, closeTo(_midX(tester), 2.0), reason: '滑回中轴');
    expect(find.text('--'), findsOneWidget);
    // 胶囊带着上次的音名淡出，不留一个空壳。
    final pillOpacity = find
        .ancestor(of: find.text('A2'), matching: find.byType(AnimatedOpacity))
        .first;
    expect(tester.widget<AnimatedOpacity>(pillOpacity).opacity, 0.0);
  });

  testWidgets('TW-03 读数变化和指针移动只刷新仪表区，不重建整页', (tester) async {
    final feed = await _pumpTuner(tester);
    T pageWidget<T extends Widget>(Finder f) => tester.widget<T>(f);
    final dropdown = find.byType(DropdownButtonFormField<String>);
    final grid = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is TunerGridPainter);
    final dropdownBefore = pageWidget<DropdownButtonFormField<String>>(dropdown);
    final gridBefore = pageWidget<CustomPaint>(grid);

    // 偏差逐帧变化（-20 → +8），指针跟着左右移动。
    for (var i = 0; i < 8; i++) {
      await feed.frame(_note('A2', -20 + i * 4), tester);
    }
    await tester.pumpAndSettle();
    final settled = tester.getCenter(_ring).dx;
    expect(settled, greaterThan(_midX(tester) - 130), reason: '偏差 +8：环离中轴不到 130');
    expect(settled, lessThan(_midX(tester)), reason: '仍偏左一点');
    // 设备栏和网格背景还是原来的那两个 widget（整页没有重建）。
    expect(identical(pageWidget<DropdownButtonFormField<String>>(dropdown), dropdownBefore), isTrue,
        reason: '设备栏不应随指针移动重建');
    expect(identical(pageWidget<CustomPaint>(grid), gridBefore), isTrue,
        reason: '网格背景不应随指针移动重建');
  });

  testWidgets('TW-04 准确的音持续 300ms 以上：环变绿、显示已调准、琴头对应弦亮起', (tester) async {
    final feed = await _pumpTuner(tester);
    // 丢弃起音的 2 帧之后还有 7 个有效帧（258ms），超过到位确认要的 240ms。
    await _settledX(feed, tester, _note('E4', 0), frames: 9);
    final ring = tester.widget<Container>(_ring).decoration as BoxDecoration;
    expect(ring.color, lightPalette.positive, reason: '目标环填充为到位色');
    expect(find.byKey(const Key('tuner-in-tune')), findsOneWidget);
    expect(find.text('已调准'), findsOneWidget);
    final head = tester.widget<GuitarHeadstock>(find.byType(GuitarHeadstock));
    expect(head.hasPitch, isTrue);
    expect(head.hitIndex, 5, reason: 'E4 是 1 弦');
    expect(head.cents, 0);
  });

  testWidgets('偏差 4.5 音分也能进入绿区并显示已调准', (tester) async {
    final feed = await _pumpTuner(tester);
    await _settledX(feed, tester, _note('E4', 4.5), frames: 9);
    final ring = tester.widget<Container>(_ring).decoration as BoxDecoration;
    expect(ring.color, lightPalette.positive, reason: '到位窗口 5 音分：4.5 在窗口里');
    expect(find.byKey(const Key('tuner-in-tune')), findsOneWidget);
  });

  testWidgets('确认后偏到 6.5 音分：滞回内不退出已调准状态', (tester) async {
    final feed = await _pumpTuner(tester);
    await _settledX(feed, tester, _note('E4', 0), frames: 9);
    expect(find.byKey(const Key('tuner-in-tune')), findsOneWidget);
    for (var i = 0; i < 8; i++) {
      await feed.frame(_note('E4', 6.5), tester);
    }
    await tester.pump();
    expect(find.byKey(const Key('tuner-in-tune')), findsOneWidget,
        reason: '确认后偏出 7 音分才退出，6.5 仍在滞回区');
  });

  testWidgets('宽屏下指针半程封顶：1150 与 900 宽的最大横向位置相同', (tester) async {
    final feed = await _pumpTuner(tester);
    tester.view.physicalSize = const Size(1150, 1400);
    await tester.pump();
    final wide = await _settledX(feed, tester, _note('A2', -56));
    final wideMid = _midX(tester);
    tester.view.physicalSize = const Size(900, 1400);
    await tester.pump();
    final narrow = await _settledX(feed, tester, _note('A2', -56));
    final narrowMid = _midX(tester);
    final wideSpan = (wide - wideMid).abs();
    final narrowSpan = (narrow - narrowMid).abs();
    expect(wideSpan, closeTo(narrowSpan, 1.0),
        reason: '半程封顶后指针最大跨度与窗口宽度无关');
    expect(wideSpan / 50, lessThanOrEqualTo(4.4), reason: '1 音分 ≤ 4.4px');
  });

  testWidgets('保持期间改了 A4：留着的那份读数立即收回', (tester) async {
    final feed = await _pumpTuner(tester);
    await _settledX(feed, tester, _note('A2', -56));
    await feed.frame(null, tester); // 断音：读数进入保持
    await feed.tuning.setA4(442);
    await tester.pumpAndSettle();
    expect(tester.getCenter(_ring).dx, closeTo(_midX(tester), 2.0),
        reason: '读数是按旧的 A4 算的，不等保持时间结束就收回');
    expect(find.text('--'), findsOneWidget);
  });

  testWidgets('诊断行随每一帧刷新数值', (tester) async {
    final feed = await _pumpTuner(tester);
    final theme = Provider.of<ThemeSettingsState>(
        tester.element(find.byType(TunerPage)),
        listen: false);
    await theme.toggleDebugDiagnostics();
    await tester.pump();
    MicPitchStream.I.lastRms = 0.012345;
    await feed.frame(null, tester);
    expect(find.textContaining('rms:0.01235'), findsOneWidget,
        reason: '页面不再随音高整页重建，诊断数值要跟着每一帧更新');
  });

  testWidgets('偏得较多时环用警示色，琴头对应的弦亮起但不到位', (tester) async {
    final feed = await _pumpTuner(tester);
    await _settledX(feed, tester, _note('D3', 30));
    final ring = tester.widget<Container>(_ring).decoration as BoxDecoration;
    expect(ring.color, isNot(lightPalette.positive));
    expect(find.byKey(const Key('tuner-in-tune')), findsNothing);
    final head = tester.widget<GuitarHeadstock>(find.byType(GuitarHeadstock));
    expect(head.hitIndex, 2, reason: 'D3 是 3 弦');
  });

  testWidgets('声音反复被掐断时出现引导条：可打开声音设置、可关闭，关掉后不再出现', (tester) async {
    var opened = 0;
    final feed = await _pumpTuner(tester, openSoundSettings: () => opened++);
    final hint = find.byKey(const Key('tuner-mic-hint'));
    expect(hint, findsNothing, reason: '没有异常时不打扰');

    // 通用采集通道下，声音刚起来就被掐断的情况出现了 3 次。
    final mic = MicPitchStream.I;
    final savedMode = mic.captureMode;
    final savedShort = mic.shortWakes;
    addTearDown(() {
      mic.captureMode = savedMode;
      mic.shortWakes = savedShort;
    });
    mic.captureMode = 'record';
    mic.shortWakes = 3;
    await feed.frame(null, tester);
    await tester.pump();
    expect(hint, findsOneWidget);
    expect(find.textContaining('请关闭「音频增强」'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '引导条不应让页面溢出');
    // 指引要完整显示出来，不能被省略号截掉。
    final hintText = tester.widget<Text>(find.textContaining('疑似被 Windows'));
    final hintTextSpan = hintText.textSpan?.toPlainText() ?? hintText.data ?? '';
    void checkNoTruncation(RenderParagraph paragraph) {
      expect(paragraph.didExceedMaxLines, isFalse,
          reason: '引导文字被截断："$hintTextSpan"');
    }

    checkNoTruncation(
        tester.renderObject<RenderParagraph>(find.textContaining('疑似被 Windows')));

    await tester.tap(find.byKey(const Key('tuner-open-sound-settings')));
    await tester.pump();
    expect(opened, 1);

    await tester.tap(find.byTooltip('关闭提示'));
    await tester.pump();
    expect(hint, findsNothing);
    // 关掉之后，同样的情况再出现也不反复弹出。
    await feed.frame(null, tester);
    await tester.pump();
    expect(hint, findsNothing);
  });

  testWidgets('窄屏（宽 360）下引导条分两行排，指引完整显示', (tester) async {
    // 用真实字体量宽度：测试默认字体每个字占一个方块，宽度不真实。
    await loadScoreFonts();
    final feed = await _pumpTuner(tester);
    tester.view.physicalSize = const Size(360, 740);
    await tester.pump();
    final mic = MicPitchStream.I;
    final savedMode = mic.captureMode;
    final savedShort = mic.shortWakes;
    addTearDown(() {
      mic.captureMode = savedMode;
      mic.shortWakes = savedShort;
    });
    mic.captureMode = 'record';
    mic.shortWakes = 3;
    await feed.frame(null, tester);
    await tester.pump();

    expect(tester.takeException(), isNull, reason: '窄屏下页面不应溢出');
    final paragraph =
        tester.renderObject<RenderParagraph>(find.textContaining('疑似被 Windows'));
    expect(paragraph.didExceedMaxLines, isFalse, reason: '指引文字不能被截断');
    expect(find.textContaining('请关闭「音频增强」'), findsOneWidget);
    // 按钮和关闭图标都在窗口范围之内。
    final page = tester.getRect(find.byType(TunerPage));
    final button = tester.getRect(find.byKey(const Key('tuner-open-sound-settings')));
    expect(button.right, lessThanOrEqualTo(page.right));
    expect(button.left, greaterThanOrEqualTo(page.left));
  });

  testWidgets('窄屏加调试模式：诊断行折行变高后，上方内容让位、不被它盖住', (tester) async {
    await loadScoreFonts();
    await _pumpTuner(tester);
    tester.view.physicalSize = const Size(360, 740);
    final theme = Provider.of<ThemeSettingsState>(
        tester.element(find.byType(TunerPage)),
        listen: false);
    await theme.toggleDebugDiagnostics();
    // 第一帧先按估算高度排版，量出设备栏的实际高度后再走一帧才稳定。
    await tester.pump();
    await tester.pump();
    final scroll = tester.getRect(find.byType(SingleChildScrollView));
    final devBarTop =
        tester.getRect(find.byType(DropdownButtonFormField<String>)).top;
    // 上方内容区与设备栏之间固定留 12px：折行多出来的高度也要让出来。
    expect(scroll.bottom, closeTo(devBarTop - 12, 0.01),
        reason: '诊断行折行后比预留的高度高，会盖住上方内容');
  });

  testWidgets('已经在用原始信号通道时不出现这条引导', (tester) async {
    final feed = await _pumpTuner(tester);
    final mic = MicPitchStream.I;
    final savedMode = mic.captureMode;
    final savedShort = mic.shortWakes;
    addTearDown(() {
      mic.captureMode = savedMode;
      mic.shortWakes = savedShort;
    });
    mic.captureMode = 'wasapi-raw';
    mic.shortWakes = 6;
    await feed.frame(null, tester);
    await tester.pump();
    expect(find.byKey(const Key('tuner-mic-hint')), findsNothing);
  });

  testWidgets('表盘网格缓慢向下流动：4 秒走一格、循环不停，读数不受影响',
      (tester) async {
    final feed =
        await _pumpTuner(tester, gridFlow: const Duration(seconds: 4));
    // 网格那一层由流动控制器驱动重画，读它的进度。
    double flow() => (tester
            .widget<CustomPaint>(find.byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is TunerGridPainter))
            .painter as TunerGridPainter)
        .flow!
        .value;
    expect(flow(), 0);
    await tester.pump(const Duration(seconds: 1));
    expect(flow(), closeTo(0.25, 0.01), reason: '1 秒走过四分之一格');
    await tester.pump(const Duration(seconds: 1));
    expect(flow(), closeTo(0.5, 0.01));
    // 走满一格回到起点，继续循环。
    await tester.pump(const Duration(seconds: 2));
    expect(flow(), closeTo(0, 0.01));
    // 网格流动时，调准的琴音照常让目标环变绿。
    await feed.play(tester, _note('A2', 0), 14);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('tuner-in-tune')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('暗色主题下目标环偏黄时，数字用固定的深墨色（不是暖白色）', (tester) async {
    final feed = await _pumpTuner(tester, dark: true);
    // 多送几帧，让读数稳定在 20 音分（读数是逐步逼近的）。
    await _settledX(feed, tester, _note('A2', 20), frames: 16);
    final ring = find.byKey(const Key('tuner-target-ring'));
    final text = tester
        .widget<Text>(find.descendant(of: ring, matching: find.byType(Text)));
    expect(text.style?.color, lightPalette.ink,
        reason: '暗色主题的 ink 是暖白色，亮黄的底上会看不清');
    expect(text.style?.color, isNot(darkPalette.ink));
  });

  testWidgets('校准：同一根弦连续 2 秒确认在准后按钮常绿；六根都绿后顶部提示；换调弦清空',
      (tester) async {
    final feed = await _pumpTuner(tester);
    Color buttonColor(int i) => tester
        .widget<Material>(find
            .descendant(
                of: find.byKey(ValueKey('string-button-$i')),
                matching: find.byType(Material))
            .first)
        .color!;
    // 按钮的校准色与表盘目标环的到位色同源。
    final green = lightPalette.positive;

    // 在准不到 2 秒就偏离：不算校准。
    await feed.play(tester, _note('E2', 0), 40);
    await feed.play(tester, _note('E2', 30), 6);
    expect(buttonColor(0), isNot(green));

    // 六根弦依次在准超过 2 秒（确认 240ms + 校准 2000ms）。
    for (final name in ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']) {
      await feed.play(tester, _note(name, 0), 64);
    }
    for (var i = 0; i < 6; i++) {
      expect(buttonColor(i), green, reason: '第 ${i + 1} 弦已校准');
    }
    expect(find.text('六弦已校准，可以练了'), findsOneWidget);

    // 换调弦：已校准的弦清空。
    await feed.tuning.select(builtinTunings.firstWhere((t) => t.name == 'Drop D'));
    await tester.pump();
    await tester.pump();
    expect(buttonColor(0), isNot(green));

    // 校准结束、提示消失之后页面不应继续调度帧（没有停不下来的动画）。
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 4));
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: '校准后不应持续调度帧');
  });

  testWidgets('A04 点弦参考音：锁弦、再次点按重播、换弦旧音停止、切回自动',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpTuner(tester, audition: audition);

    // 点 6 弦 E2：走真实采样，与曲谱普通拨弦同一份采样；A4=440 时移调
    // 倍率为 1，再乘采样实测音准校正。
    await tester.tap(find.byKey(const ValueKey('string-button-0')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, 1);
    final e2 = fake.plays.single;
    expect(e2.sample,
        'ogg:${SteelSampleBank.resolve(string: 6, fret: 0, soundingMidi: 40)!.file}');
    expect(e2.scale,
        closeTo(sampleSpeedCorrection(sampleFileOf(e2.sample)!), 1e-9));
    expect(soundingMidiOf(e2, 440), closeTo(40, 1e-6));
    expect(fake.pcmLoads, 0);
    expect(fake.oggLoads.toSet(), hasLength(6),
        reason: '首音真实采样播出后预热其余空弦');
    expect(tester.widget<GuitarHeadstock>(find.byType(GuitarHeadstock)).lockedIndex,
        0);

    // 再次点按同一弦：重播，旧音淡出后停止。
    await tester.tap(find.byKey(const ValueKey('string-button-0')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, 2);
    await tester.pump(const Duration(milliseconds: 60));
    expect(fake.stopped, contains(1), reason: '旧音淡出后停止');
    expect(tester.widget<GuitarHeadstock>(find.byType(GuitarHeadstock)).lockedIndex,
        0);

    // 切换另一弦（5 弦 A2）：锁到新弦，旧音停止；旧加载不会晚到。
    await tester.tap(find.byKey(const ValueKey('string-button-1')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, 3);
    final a2 = fake.plays.last;
    expect(sampleStringOf(a2.sample), 5);
    expect(soundingMidiOf(a2, 440), closeTo(45, 1e-6));
    expect(tester.widget<GuitarHeadstock>(find.byType(GuitarHeadstock)).lockedIndex,
        1);
    await tester.pump(const Duration(milliseconds: 60));
    expect(fake.stopped.length, 2, reason: '之前的旧音都已停止');

    // 切回自动：锁定清除。
    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(tester.widget<GuitarHeadstock>(find.byType(GuitarHeadstock)).lockedIndex,
        isNull);
    audition.stop('tuner');
    await tester.pump(const Duration(milliseconds: 60));
    expect(tester.takeException(), isNull);
  });

  testWidgets('A02 A4=442：第 5 弦 A2 参考音立即按 442Hz 计算（110.5Hz）',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    final feed = await _pumpTuner(tester, audition: audition);
    await feed.tuning.setA4(442);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('string-button-1')));
    await tester.pump();
    await tester.pump();
    final p = fake.plays.single;
    expect(p.scale,
        closeTo(442 / 440 * sampleSpeedCorrection(sampleFileOf(p.sample)!), 1e-9));
    expect(soundingHzOf(p, 442), closeTo(110.5, 1e-6));
    audition.stop('tuner');
    await tester.pump(const Duration(milliseconds: 60));
    expect(tester.takeException(), isNull);
  });

  testWidgets('引擎不可用：点弦参考音安全结束并给出提示；失败后恢复校准监听',
      (tester) async {
    final fake = FakeAuditionPlayer()..engineDown = true;
    final audition = fakeAudition(fake);
    final feed = await _pumpTuner(tester, audition: audition);
    await tester.tap(find.byKey(const ValueKey('string-button-0')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays, isEmpty);
    expect(find.textContaining('音频输出设备启动失败'), findsOneWidget);
    expect(tester.takeException(), isNull);
    // 失败开始又结束：等回声尾音窗口过去后校准监听恢复（锁的是 6 弦 E2）。
    await tester.pump(const Duration(milliseconds: 450));
    await feed.play(tester, _note('E2', 0), 64);
    await feed.play(tester, _note('E2', 30), 6);
    final green = lightPalette.positive;
    final color = tester
        .widget<Material>(find
            .descendant(
                of: find.byKey(const ValueKey('string-button-0')),
                matching: find.byType(Material))
            .first)
        .color!;
    expect(color, green, reason: '失败、停止后恢复校准判定');
    await tester.pump(const Duration(seconds: 3)); // SnackBar 自动收起
  });

  testWidgets('A10 试听期间暂停校准：不清已校准、不新增；停止后等回声尾音再恢复',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    final feed = await _pumpTuner(tester, audition: audition);
    Color buttonColor(int i) => tester
        .widget<Material>(find
            .descendant(
                of: find.byKey(ValueKey('string-button-$i')),
                matching: find.byType(Material))
            .first)
        .color!;
    final green = lightPalette.positive;

    // 先把 1 弦（E2）校准。
    await feed.play(tester, _note('E2', 0), 64);
    expect(buttonColor(0), green);

    // 弹窗试听（source = preset-editor）开始：暂停新增校准。
    unawaited(audition.playNote(
        source: 'preset-editor', stringNumber: 5, midi: 45, a4: 440));
    await tester.pump();
    await tester.pump();
    expect(audition.isSounding, isTrue);
    // 外放期间送回 5 弦 A2 在准的读数超过 2 秒：不得新增已校准标记。
    await feed.play(tester, _note('A2', 0), 64);
    expect(find.text('已调准'), findsOneWidget, reason: '读数本身仍可显示');
    // 送一段偏离读数让「命中且在准」的绿变回普通态，剩下的绿只能是校准标记。
    await feed.play(tester, _note('A2', 30), 6);
    expect(buttonColor(0), green, reason: '保留此前已校准的琴弦');
    expect(buttonColor(1), isNot(green), reason: '试听期间不计入校准');
    expect(find.text('六弦已校准，可以练了'), findsNothing);

    // 再送回一段在准读数，让停止时跟踪器正处于已确认状态。
    await feed.play(tester, _note('A2', 0), 64);

    // 停止试听：回声尾音不计入连续计时，尾音过后恢复。
    audition.stop('preset-editor');
    await tester.pump();
    // 停止后送约 2.24 秒在准读数：无尾音等待时约 2 秒就凑满校准；有
    // 400ms 尾音等待时连续计时从尾音结束才起算，只剩约 1.76 秒，不够。
    await feed.play(tester, _note('A2', 0), 52);
    await feed.play(tester, _note('A2', 30), 6);
    expect(buttonColor(1), isNot(green), reason: '回声尾音期间仍暂停判定');
    await feed.play(tester, _note('A2', 0), 64);
    await feed.play(tester, _note('A2', 30), 6);
    expect(buttonColor(1), green, reason: '恢复后按原规则计时并标记');
    expect(find.text('六弦已校准，可以练了'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('A10 试听打断连续计时；播放状态卡住超过上限后兜底恢复',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    final feed = await _pumpTuner(tester, audition: audition);
    Color buttonColor(int i) => tester
        .widget<Material>(find
            .descendant(
                of: find.byKey(ValueKey('string-button-$i')),
                matching: find.byType(Material))
            .first)
        .color!;
    final green = lightPalette.positive;

    // 先攒约 1.4 秒 E2 在准（还不到 2 秒）。
    await feed.play(tester, _note('E2', 0), 40);

    // 调音器自己的参考音（source = tuner）打断连续计时。
    unawaited(audition.playNote(
        source: 'tuner', stringNumber: 6, midi: 40, a4: 440));
    await tester.pump();
    await tester.pump();
    expect(audition.isSoundingFor('tuner'), isTrue);
    // 播放期间继续送在准读数：若未暂停，40+30 帧会凑满 2 秒记为校准。
    await feed.play(tester, _note('E2', 0), 30);
    audition.stop('tuner');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450)); // 过回声尾音
    // 再喂 30 帧（1.3s）不应凑满 2 秒：旧计时已清除。
    await feed.play(tester, _note('E2', 0), 30);
    await feed.play(tester, _note('E2', 30), 6);
    expect(buttonColor(0), isNot(green), reason: '试听打断了连续计时');
    await feed.play(tester, _note('E2', 0), 64);
    await feed.play(tester, _note('E2', 30), 6);
    expect(buttonColor(0), green);

    // 换调弦清空校准；之后模拟播放状态一直为真，超时兜底恢复判定。
    await feed.tuning.select(
        builtinTunings.firstWhere((t) => t.name == 'Drop D'));
    await tester.pump();
    await tester.pump();
    expect(buttonColor(0), isNot(green), reason: '换调弦沿用清空规则');
    unawaited(audition.playNote(
        source: 'preset-editor', stringNumber: 6, midi: 38, a4: 440));
    await tester.pump();
    await tester.pump();
    expect(audition.isSounding, isTrue);
    await feed.play(tester, _note('D2', 0), 180); // 约 7.7 秒，仍在暂停期
    await feed.play(tester, _note('D2', 30), 6);
    expect(buttonColor(0), isNot(green), reason: '暂停期内不记校准');
    await feed.play(tester, _note('D2', 0), 140); // 越过 10 秒上限后再计数
    await feed.play(tester, _note('D2', 30), 6);
    expect(buttonColor(0), green, reason: '超时兜底恢复校准判定');
    audition.stop('preset-editor');
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.takeException(), isNull);
  });

  testWidgets('A10 连续多次试听累计超过 10 秒：每次新请求重设兜底，期间不记校准',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    final feed = await _pumpTuner(tester, audition: audition);
    Color buttonColor(int i) => tester
        .widget<Material>(find
            .descendant(
                of: find.byKey(ValueKey('string-button-$i')),
                matching: find.byType(Material))
            .first)
        .color!;
    final green = lightPalette.positive;

    // 先让跟踪器确认在准（还不到 2 秒）。
    await feed.play(tester, _note('E2', 0), 30);
    // 连续 14 次试听，每次约 0.86 秒（中间不间隔 400ms 尾音，累计超过 10 秒）。
    for (var i = 0; i < 14; i++) {
      unawaited(audition.playNote(
          source: 'preset-editor', stringNumber: 6, midi: 40, a4: 440));
      await tester.pump();
      await tester.pump();
      expect(audition.isSounding, isTrue);
      await feed.play(tester, _note('E2', 0), 20);
    }
    // 送一段偏离读数看真实校准标记：暂停期间不应新增。
    await feed.play(tester, _note('E2', 30), 6);
    expect(buttonColor(0), isNot(green),
        reason: '反复试听累计超过 10 秒也不得触发兜底提前恢复判定');
    expect(find.text('六弦已校准，可以练了'), findsNothing);

    // 真正停止并等过回声尾音后，校准判定恢复。
    audition.stop('preset-editor');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    await feed.play(tester, _note('E2', 0), 64);
    await feed.play(tester, _note('E2', 30), 6);
    expect(buttonColor(0), green);
    expect(tester.takeException(), isNull);
  });

  testWidgets('R03 权限被拒：页面内面板不显示弹拨提示，重试仍在拒保持、放行后恢复',
      (tester) async {
    final mic = _MicHarness()..permitted = false;
    mic.install();
    try {
      await _pumpMicTuner(tester);
      await _waitFor(
          tester, () => find.byKey(const Key('tuner-mic-error')).evaluate().isNotEmpty);
      expect(find.byKey(const Key('tuner-mic-error')), findsOneWidget);
      expect(find.text('麦克风未开启'), findsOneWidget);
      expect(find.byKey(const Key('tuner-mic-retry')), findsOneWidget);
      if (Platform.isWindows) {
        expect(find.textContaining('隐私和安全性 › 麦克风'), findsOneWidget);
      }
      expect(find.text('弹拨任意琴弦开始调音'), findsNothing,
          reason: '失败时不能误导用户去弹琴');
      expect(find.byType(SnackBar), findsNothing, reason: '失败不弹根 SnackBar');
      expect(mic.permissionCalls, 1);
      expect(mic.listens, 0);

      // 仍拒绝时点重试：保持面板，不打开流。
      await tester.tap(find.byKey(const Key('tuner-mic-retry')));
      await _flush(tester);
      expect(find.byKey(const Key('tuner-mic-error')), findsOneWidget);
      expect(mic.permissionCalls, 2);
      expect(mic.listens, 0);
      expect(find.text('弹拨任意琴弦开始调音'), findsNothing);

      // 系统已授权后点重试：面板消失、进入监听、恢复提示。
      mic.permitted = true;
      await tester.tap(find.byKey(const Key('tuner-mic-retry')));
      await _waitFor(tester,
          () => find.byKey(const Key('tuner-mic-error')).evaluate().isEmpty);
      await _flush(tester);
      expect(find.byKey(const Key('tuner-mic-error')), findsNothing);
      expect(MicPitchStream.I.captureMode, 'wasapi-raw');
      expect(mic.listens, 1);
      expect(find.text('弹拨任意琴弦开始调音'), findsOneWidget);
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('R03 权限被拒后切页再回：自动重试，失败保持面板、放行后恢复且不弹底栏提示',
      (tester) async {
    final mic = _MicHarness()..permitted = false;
    mic.install();
    try {
      final feed = await _pumpMicTuner(tester);
      await _waitFor(tester, () => mic.permissionCalls >= 1);
      expect(find.byKey(const Key('tuner-mic-error')), findsOneWidget);

      // 切到别的页签：不采集、不弹提示。
      feed.active.value = false;
      await _flush(tester);
      expect(MicPitchStream.I.captureMode, isEmpty);
      expect(find.byType(SnackBar), findsNothing);

      // 回来仍被拒：自动重试失败，面板保持。
      feed.active.value = true;
      await _flush(tester);
      expect(mic.permissionCalls, 2);
      expect(find.byKey(const Key('tuner-mic-error')), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      // 放行后切走再回来：自动重试成功，面板消失、进入监听。
      feed.active.value = false;
      await _flush(tester);
      mic.permitted = true;
      feed.active.value = true;
      await _waitFor(tester,
          () => find.byKey(const Key('tuner-mic-error')).evaluate().isEmpty);
      await _flush(tester);
      expect(find.byKey(const Key('tuner-mic-error')), findsNothing);
      expect(MicPitchStream.I.captureMode, 'wasapi-raw');
      expect(mic.listens, 1);
      expect(find.byType(SnackBar), findsNothing);
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('R03 设备被占用：设备类文案与原因，可重试恢复', (tester) async {
    final mic = _MicHarness()..failDevice = true;
    mic.install();
    try {
      await _pumpMicTuner(tester);
      await _waitFor(
          tester, () => find.byKey(const Key('tuner-mic-error')).evaluate().isNotEmpty);
      expect(find.text('麦克风未开启'), findsOneWidget);
      expect(find.text('麦克风打开失败，请检查设备是否被占用后重试'), findsOneWidget);
      expect(find.textContaining('原因：'), findsOneWidget);
      expect(find.textContaining('隐私和安全性'), findsNothing,
          reason: '设备类失败不应给权限引导');
      expect(find.text('弹拨任意琴弦开始调音'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);

      mic.failDevice = false;
      await tester.tap(find.byKey(const Key('tuner-mic-retry')));
      await _waitFor(tester,
          () => find.byKey(const Key('tuner-mic-error')).evaluate().isEmpty);
      await _flush(tester);
      expect(find.byKey(const Key('tuner-mic-error')), findsNothing);
      expect(MicPitchStream.I.captureMode, 'wasapi-raw');
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('R03 设备被移除：回退默认并重启成功才提示回退成功', (tester) async {
    final mic = _MicHarness()
      ..devices = [InputDevice(id: 'dev-a', label: 'USB 麦')];
    mic.install();
    try {
      await _pumpMicTuner(tester, savedDeviceId: 'dev-a');
      await _waitFor(tester, () => mic.openedDeviceIds.isNotEmpty);
      await _flush(tester);
      expect(mic.openedDeviceIds, ['dev-a']);

      // 拔出设备：回退系统默认并重新打开采集，成功才提示。
      mic.devices = [];
      await tester.pump(const Duration(seconds: 2));
      await _waitFor(tester, () => mic.openedDeviceIds.length >= 2);
      await _flush(tester);
      expect(mic.openedDeviceIds, ['dev-a', '']);
      expect(mic.maxActive, 1, reason: '旧流先停再开新流，始终最多一条');
      expect(mic.active, 1);
      expect(find.byKey(const Key('tuner-mic-error')), findsNothing);
      expect(find.text('设备已移除，已回退系统默认设备'), findsOneWidget);
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('R03 设备被移除后默认设备打不开：走失败面板，不提示回退成功', (tester) async {
    final mic = _MicHarness()
      ..devices = [InputDevice(id: 'dev-a', label: 'USB 麦')];
    mic.install();
    try {
      await _pumpMicTuner(tester, savedDeviceId: 'dev-a');
      await _waitFor(tester, () => mic.openedDeviceIds.isNotEmpty);
      await _flush(tester);
      expect(mic.openedDeviceIds, ['dev-a']);

      mic
        ..devices = []
        ..failDevice = true;
      await tester.pump(const Duration(seconds: 2));
      await _waitFor(
          tester, () => find.byKey(const Key('tuner-mic-error')).evaluate().isNotEmpty);
      expect(mic.openedDeviceIds, ['dev-a', '']);
      expect(find.text('设备已移除，已回退系统默认设备'), findsNothing);
      expect(find.byKey(const Key('tuner-mic-error')), findsOneWidget);
      expect(find.text('麦克风打开失败，请检查设备是否被占用后重试'), findsOneWidget);
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('R03 始终最多一条采集流，离页停止、回来恢复', (tester) async {
    final mic = _MicHarness();
    mic.install();
    try {
      final feed = await _pumpMicTuner(tester);
      await _waitFor(tester, () => MicPitchStream.I.captureMode.isNotEmpty);
      expect(MicPitchStream.I.captureMode, 'wasapi-raw');
      expect(mic.listens, 1);
      expect(mic.active, 1);
      expect(mic.maxActive, 1);

      feed.active.value = false;
      await _waitFor(tester, () => MicPitchStream.I.captureMode.isEmpty);
      await _flush(tester);
      expect(MicPitchStream.I.captureMode, isEmpty);
      expect(mic.active, 0);
      expect(mic.cancels, 1);

      feed.active.value = true;
      await _waitFor(tester, () => MicPitchStream.I.captureMode.isNotEmpty);
      await _flush(tester);
      expect(MicPitchStream.I.captureMode, 'wasapi-raw');
      expect(mic.listens, 2);
      expect(mic.active, 1);
      expect(mic.maxActive, 1);
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('R03 采集流被外部结束：显示中断面板，设备轮询自动重开恢复', (tester) async {
    final mic = _MicHarness();
    mic.install();
    try {
      await _pumpMicTuner(tester);
      await _waitFor(tester, () => MicPitchStream.I.captureMode.isNotEmpty);
      expect(find.byKey(const Key('tuner-mic-error')), findsNothing);

      // 模拟后台/锁屏时系统停掉采集（root 生命周期里调 stop）。
      unawaited(MicPitchStream.I.stop());
      await _flush(tester);
      expect(find.byKey(const Key('tuner-mic-error')), findsOneWidget);
      expect(find.text('麦克风未开启'), findsOneWidget);
      expect(find.textContaining('弹拨任意琴弦开始调音'), findsNothing);

      // 不点重试：2 秒设备轮询发现"用户想开着但没有流"就自动重开。
      await tester.pump(const Duration(seconds: 2));
      await _waitFor(tester, () => MicPitchStream.I.captureMode.isNotEmpty);
      await _flush(tester);
      expect(find.byKey(const Key('tuner-mic-error')), findsNothing,
          reason: '自动重开成功后清除失败面板');
      expect(mic.active, 1, reason: '仍然只有一条采集流');
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('RC04 权限被拒后静置十秒：权限只查一次，设备不变不重建；点重试可恢复',
      (tester) async {
    final mic = _MicHarness()..permitted = false;
    mic.install();
    try {
      await _pumpMicTuner(tester);
      await _waitFor(tester,
          () => find.byKey(const Key('tuner-mic-error')).evaluate().isNotEmpty);
      expect(mic.permissionCalls, 1);

      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 2));
        await _flush(tester);
      }
      expect(mic.permissionCalls, 1, reason: '设备不变时轮询不重复查权限');
      expect(mic.listens, 0);

      // 设备列表变了（多了一个）但仍在拒绝：也不自动重开。
      mic.devices = [InputDevice(id: 'dev-b', label: '新设备')];
      await tester.pump(const Duration(seconds: 2));
      await _flush(tester);
      expect(mic.permissionCalls, 1);
      expect(mic.listens, 0);

      // 放行后点重试：恢复采集。
      mic.permitted = true;
      await tester.tap(find.byKey(const Key('tuner-mic-retry')));
      await _waitFor(tester,
          () => find.byKey(const Key('tuner-mic-error')).evaluate().isEmpty);
      await _flush(tester);
      expect(mic.listens, 1);
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('RC04 启动时设备枚举慢于首个轮询：轮询已判拒绝后不再重复查权限',
      (tester) async {
    final mic = _MicHarness()
      ..permitted = false
      ..devices = [InputDevice(id: 'dev-a', label: 'USB 麦')];
    mic.install();
    // 首次枚举（_initDevices）卡住，直到首个轮询走完"设备变化"分支。
    final gate = Completer<void>();
    var first = true;
    MicPitchStream.I.listDevicesForTest = () async {
      if (first) {
        first = false;
        await gate.future;
      }
      return List.of(mic.devices);
    };
    try {
      await _pumpMicTuner(tester);
      await tester.pump(const Duration(seconds: 2));
      await _waitFor(tester, () => mic.permissionCalls >= 1);
      expect(find.byKey(const Key('tuner-mic-error')), findsOneWidget);
      gate.complete();
      await _flush(tester);
      expect(mic.permissionCalls, 1, reason: '_initDevices 完成后不再启动');
      expect(mic.listens, 0);
    } finally {
      if (!gate.isCompleted) gate.complete();
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('隐藏页不枚举输入设备；恢复可见时刷新一次再恢复轮询', (tester) async {
    final mic = _MicHarness()
      ..devices = [InputDevice(id: 'dev-a', label: 'USB 麦')];
    mic.install();
    var enumerations = 0;
    MicPitchStream.I.listDevicesForTest = () async {
      enumerations++;
      return List.of(mic.devices);
    };
    try {
      final feed = await _pumpMicTuner(tester);
      await _waitFor(tester, () => enumerations >= 1);
      final before = enumerations;

      // 切到别的页签：轮询停掉，推进 8 秒也不再有原生枚举（record 插件的
      // 枚举会改写共享音频会话，隐藏页轮询会把播放路由来回切）。
      feed.active.value = false;
      await _flush(tester);
      await tester.pump(const Duration(seconds: 8));
      await _flush(tester);
      expect(enumerations, before, reason: '隐藏页零枚举');

      // 回来：先刷新一次，之后按 2 秒轮询。
      feed.active.value = true;
      await _waitFor(tester, () => enumerations == before + 1);
      await tester.pump(const Duration(seconds: 2));
      await _flush(tester);
      expect(enumerations, before + 2, reason: '恢复轮询');
    } finally {
      await _cleanupMic(tester);
      mic.uninstall();
    }
  });

  testWidgets('2.0 矮窗口（360×660，文字 150%）：首屏保留六弦与音准反馈', (tester) async {
    await loadScoreFonts();
    tester.view.physicalSize = const Size(360, 660);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final tuning = TuningState(db);
    await tuning.load();
    final feed = StreamController<PitchEstimate?>();
    addTearDown(feed.close);
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        ChangeNotifierProvider<TuningState>.value(value: tuning),
        ChangeNotifierProvider<TuningJump>.value(value: TuningJump()),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
        theme: GuitarBarTheme.light(),
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.5)),
            child: child!),
        home: Scaffold(
          appBar: AppBar(title: const Text('调音器')),
          body: TunerPage(
              pitchStream: feed.stream,
              nowMs: () => 0,
              gridFlow: Duration.zero),
          bottomNavigationBar: NavigationBar(
            selectedIndex: 0,
            destinations: const [
              NavigationDestination(icon: Icon(Icons.music_note), label: '调音器'),
              NavigationDestination(
                  icon: Icon(Icons.home_repair_service), label: '工具箱'),
              NavigationDestination(icon: Icon(Icons.person), label: '个人中心'),
            ],
          ),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    // 底部导航之上是首屏可见区域（body 高 660−56−80 = 524）。
    final body = tester.getRect(find.byType(TunerPage));
    for (var i = 0; i < 6; i++) {
      final rect = tester.getRect(find.byKey(ValueKey('string-button-$i')));
      expect(rect.top, greaterThanOrEqualTo(body.top), reason: '第 ${i + 1} 弦在首屏内');
      expect(rect.bottom, lessThanOrEqualTo(body.bottom),
          reason: '第 ${i + 1} 弦按钮不被底部设备栏/导航挤出首屏');
    }
    // 音准反馈（目标环 + 状态胶囊）也在首屏。
    expect(tester.getRect(_ring).bottom, lessThanOrEqualTo(body.bottom));
    expect(find.text('弹拨任意琴弦开始调音'), findsOneWidget);
  });
}
