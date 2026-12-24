// 调音页的读数与动画（2026-12-11 稳定性升级）：设计文档的 TW-01 至 TW-04。
// 音高来自注入的假流（每帧 43ms），时钟也由测试控制，不需要麦克风。
import 'dart:async';
import 'dart:math' as math;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/mic_pitch_stream.dart';
import 'package:guitarbar/audio/pitch_detector.dart';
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
    bool dark = false}) async {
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
              openSoundSettings: openSoundSettings)),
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

void main() {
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
}
