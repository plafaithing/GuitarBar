// PlayBar 三态渲染（播放/暂停/停止）+ 固定一行高回归。
// 一行高回归源自 2026-10-31 走查修复：bottomSheet 槽的宽松约束下
// Container 被拉满可用高度盖住谱面，须在 Scaffold 三种 body 形态下
// 验证 PlayBar 高 < 100。
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/play_metronome.dart';
import 'package:guitarbar/ui/scores/play_bar.dart';
import 'package:guitarbar/ui/theme.dart';

void main() {
  /// 底部 PlayBar 宿主（Scaffold bottomSheet 槽，同详情页形态）。
  Widget host(
    bool playing,
    bool paused, {
    bool busy = false,
    VoidCallback? onToggle,
    VoidCallback? onStop,
  }) =>
      MaterialApp(
          theme: GuitarBarTheme.light(),
          home: Scaffold(
            appBar: AppBar(title: const Text('T')),
            body: Container(color: const Color(0xFFEDEBE6)),
            bottomSheet: PlayBar(
                playing: playing,
                paused: paused,
                positionSeconds: 1.0,
                durationSeconds: 100.0,
                busy: busy,
                onToggle: onToggle ?? () {},
                onStop: onStop ?? () {},
                onSeek: (_) {},
                rate: 1.0,
                onRateChanged: (_) {},
                onLoopA: () {},
                onLoopB: () {}),
          ));

  IconButton stopButton(WidgetTester tester) => tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.stop));

  testWidgets('未播放：主按钮 play 图标，停止钮禁用', (tester) async {
    await tester.pumpWidget(host(false, false));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    expect(find.byIcon(Icons.pause), findsNothing);
    expect(stopButton(tester).onPressed, isNull);
  });

  testWidgets('播放中：主按钮 pause 图标；停止钮可用并触发 onStop', (tester) async {
    var stops = 0;
    await tester.pumpWidget(host(true, false, onStop: () => stops++));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.pause), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow), findsNothing);
    expect(stopButton(tester).onPressed, isNotNull);
    await tester.tap(find.byIcon(Icons.stop));
    expect(stops, 1);
  });

  testWidgets('暂停中：主按钮回 play 图标（恢复语义），停止钮仍可用', (tester) async {
    await tester.pumpWidget(host(true, true));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    expect(find.byIcon(Icons.pause), findsNothing);
    expect(stopButton(tester).onPressed, isNotNull);
  });

  testWidgets('busy：主按钮换 spinner 且禁点', (tester) async {
    await tester.pumpWidget(host(true, false, busy: true));
    // spinner 无限转，pumpAndSettle 会超时——pump 单帧断言。
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(
        tester
            .widget<IconButton>(find.byType(IconButton).first)
            .onPressed,
        isNull);
    expect(stopButton(tester).onPressed, isNull);
  });

  // —— 音量面板（2026-12-09 用户："当前音量条我都看不到了"）——
  // 根因：系统滑杆"未填充轨道"的默认色与面板底色几乎相同，音量低时大半
  // 条轨道看不见。未填充轨道必须用与面板底色反差大的颜色。

  /// WCAG 相对亮度。
  double luminance(Color c) {
    double lin(double v) => v <= 0.03928
        ? v / 12.92
        : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
  }

  /// WCAG 对比度（1–21）。
  double contrast(Color a, Color b) {
    final la = luminance(a), lb = luminance(b);
    return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
  }

  for (final dark in [false, true]) {
    testWidgets('音量面板（${dark ? '深色' : '浅色'}）：显示当前音量数字，未填充轨道与面板底色反差明显',
        (tester) async {
      double? changed;
      await tester.pumpWidget(MaterialApp(
          theme: dark ? GuitarBarTheme.dark() : GuitarBarTheme.light(),
          home: Scaffold(
              appBar: AppBar(title: const Text('T')),
              body: const SizedBox.expand(),
              bottomSheet: PlayBar(
                  playing: false,
                  paused: false,
                  positionSeconds: 0,
                  durationSeconds: 100,
                  onToggle: _noop,
                  onStop: _noop,
                  onSeek: _noopSeek,
                  rate: 1.0,
                  onRateChanged: _noopRate,
                  onLoopA: _noop,
                  onLoopB: _noop,
                  volume: 0.17,
                  onVolumeChanged: (v) => changed = v))));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.volume_down));
      await tester.pumpAndSettle();
      expect(find.text('17'), findsOneWidget, reason: '面板顶部显示当前音量');

      final slider = find.ancestor(
          of: find.byType(Slider), matching: find.byType(RotatedBox));
      final theme = tester
          .widget<SliderTheme>(
              find.descendant(of: slider, matching: find.byType(SliderTheme)))
          .data;
      final palette = dark ? darkPalette : lightPalette;
      expect(contrast(theme.inactiveTrackColor!, palette.surface),
          greaterThanOrEqualTo(3.0),
          reason: '未填充轨道与面板底色反差不足，音量条会看不见');
      expect(theme.activeTrackColor, palette.dataHue);

      // 面板完整显示在播放条上方、屏幕以内。
      final panelRect = tester.getRect(find
          .ancestor(of: find.text('17'), matching: find.byType(DecoratedBox))
          .first);
      final barRect = tester.getRect(find.byType(PlayBar));
      expect(panelRect.bottom, lessThanOrEqualTo(barRect.top));
      expect(panelRect.left, greaterThanOrEqualTo(0));
      expect(panelRect.top, greaterThanOrEqualTo(0));

      // 点轨道靠上位置：音量变大，数字随之更新并回调。
      final box = tester.getRect(slider);
      await tester.tapAt(Offset(box.center.dx, box.top + box.height * 0.2));
      await tester.pump();
      expect(changed, greaterThan(0.5));
      expect(find.text('17'), findsNothing);
    });
  }

  testWidgets('一行高回归：Scaffold 三种 body 形态下均为单行（高 < 100）',
      (tester) async {
    const bar = PlayBar(
        playing: true,
        paused: false,
        positionSeconds: 1.0,
        durationSeconds: 100.0,
        onToggle: _noop,
        onStop: _noop,
        onSeek: _noopSeek,
        rate: 1.0,
        onRateChanged: _noopRate,
        onLoopA: _noop,
        onLoopB: _noop);
    Future<double> pumpHeight(Widget body) async {
      await tester.pumpWidget(MaterialApp(
          theme: GuitarBarTheme.light(),
          home: Scaffold(
              appBar: AppBar(title: const Text('T')),
              body: body,
              bottomSheet: bar)));
      await tester.pumpAndSettle();
      return tester.getSize(find.byType(PlayBar)).height;
    }

    expect(await pumpHeight(const SizedBox.expand()), lessThan(100));
    expect(
        await pumpHeight(LayoutBuilder(builder: (ctx, box) {
          // 宽屏形态（详情页 ≥900）：谱面 + 原图并排。
          return Row(children: const [
            Expanded(child: SizedBox()),
            SizedBox(width: 360, child: SizedBox.expand()),
          ]);
        })),
        lessThan(100));
    expect(
        await pumpHeight(DefaultTabController(
          length: 2,
          child: Column(children: const [
            TabBar(tabs: [Tab(text: 'A'), Tab(text: 'B')]),
            Expanded(child: SizedBox()),
          ]),
        )),
        lessThan(100));
  });

  testWidgets('渐进提速开启：倍速下拉置灰不可选、显示实际速度；关闭后恢复',
      (tester) async {
    Widget barWith(bool progressive) => MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(
            bottomSheet: PlayBar(
                playing: true,
                paused: false,
                positionSeconds: 1.0,
                durationSeconds: 100.0,
                onToggle: _noop,
                onStop: _noop,
                onSeek: _noopSeek,
                rate: 0.85, // 渐进档位：不在固定 8 档里
                onRateChanged: _noopRate,
                onLoopA: _noop,
                onLoopB: _noop,
                progressiveOn: progressive,
                onToggleProgressive: _noop)));

    await tester.pumpWidget(barWith(true));
    await tester.pumpAndSettle();
    // 锁定期间没有可操作的下拉，显示的是实际速度（下拉只能显示固定档，
    // 会误显示 1.0x）。
    expect(find.byType(DropdownButton<double>), findsNothing);
    expect(find.text('0.85x'), findsOneWidget);
    // 点它不会弹出档位菜单。
    await tester.tap(find.text('0.85x'));
    await tester.pumpAndSettle();
    expect(find.text('0.50x'), findsNothing);
    expect(find.text('1.00x'), findsNothing);

    await tester.pumpWidget(barWith(false));
    await tester.pumpAndSettle();
    expect(find.byType(DropdownButton<double>), findsOneWidget,
        reason: '渐进关闭后倍速下拉恢复');

    // 实际会出现的最窄宽度（iPad 竖屏 834；桌面窗口最小宽 900）：锁定态
    // 与下拉态都不得把播放条挤出界。锁定态显示实际速度（如 0.85x），
    // 比下拉里较短的 1.0x 多一个字符——窄屏下要看它不溢出。
    tester.view.physicalSize = const Size(834, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(barWith(true));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '锁定态 834 宽不应溢出');
    await tester.pumpWidget(barWith(false));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '下拉态 834 宽不应溢出');
  });

  testWidgets('当前速度不在固定档位里（如渐进中途关闭后停在 0.8x）：下拉显示实际速度',
      (tester) async {
    // 12-03 用户实测：0.8x 时关闭渐进提速，左侧倍速显示 1.0x，但实际
    // 播放速度仍是 0.8x——显示与实际不符。应显示实际速度。
    await tester.pumpWidget(MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(
            bottomSheet: PlayBar(
                playing: true,
                paused: false,
                positionSeconds: 1.0,
                durationSeconds: 100.0,
                onToggle: _noop,
                onStop: _noop,
                onSeek: _noopSeek,
                rate: 0.8,
                onRateChanged: _noopRate,
                onLoopA: _noop,
                onLoopB: _noop,
                progressiveOn: false,
                onToggleProgressive: _noop))));
    await tester.pumpAndSettle();
    final dd =
        tester.widget<DropdownButton<double>>(find.byType(DropdownButton<double>));
    expect(dd.value, 0.8,
        reason: '下拉显示的应是实际速度，而不是回落成 1.0x');
    expect(dd.items!.any((i) => i.value == 0.8), isTrue,
        reason: '实际速度作为一项出现在下拉里，才能被显示');
  });

  testWidgets('渐进开启期间即使 AB 被清除，渐进按钮仍可点（否则无法关闭渐进）',
      (tester) async {
    // 12-03 用户实测：关闭 AB 段后渐进按钮变灰不能点，倍速下拉又被渐进
    // 锁住——卡在中间。渐进开着时按钮必须保持可点。
    var toggles = 0;
    await tester.pumpWidget(MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(
            bottomSheet: PlayBar(
                playing: true,
                paused: false,
                positionSeconds: 1.0,
                durationSeconds: 100.0,
                onToggle: _noop,
                onStop: _noop,
                onSeek: _noopSeek,
                rate: 0.8,
                onRateChanged: _noopRate,
                loopA: null,
                loopB: null,
                onLoopA: _noop,
                onLoopB: _noop,
                progressiveOn: true,
                onToggleProgressive: () => toggles++))));
    await tester.pumpAndSettle();
    // 开启态的图标位显示当前速度数字。
    await tester.tap(find.text('0.80'));
    await tester.pumpAndSettle();
    expect(toggles, 1, reason: '渐进开着时按钮应可点');
  });

  testWidgets('打点三选：同一个按钮，图标随模式变化（关/仅视觉/声音+视觉）',
      (tester) async {
    Widget barWith(TickMode mode) => MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(
            bottomSheet: PlayBar(
                playing: false,
                paused: false,
                positionSeconds: 0,
                durationSeconds: 100.0,
                onToggle: _noop,
                onStop: _noop,
                onSeek: _noopSeek,
                rate: 1.0,
                onRateChanged: _noopRate,
                onLoopA: _noop,
                onLoopB: _noop,
                tickMode: mode,
                onToggleTickMode: _noop)));
    // 声音+视觉：实心节拍器。
    await tester.pumpWidget(barWith(TickMode.full));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.av_timer), findsOneWidget);
    expect(find.byIcon(Icons.visibility_outlined), findsNothing);
    // 仅视觉：眼睛图标。
    await tester.pumpWidget(barWith(TickMode.visual));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);
    expect(find.byIcon(Icons.av_timer), findsNothing);
    // 关：空心节拍器。
    await tester.pumpWidget(barWith(TickMode.off));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.av_timer_outlined), findsOneWidget);
  });
}

void _noop() {}

void _noopSeek(double seconds) {}

void _noopRate(double rate) {}
