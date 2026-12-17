// 灵动岛播放条（2026-12-10 重设计）回归：岛上走带三态、回 A 点、速度
// 步进与预设、左右两档拖拽磁吸、工具翼同侧对齐防越界、对比度、极端宽度
// 防溢出。
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/play_metronome.dart';
import 'package:guitarbar/ui/scores/play_bar.dart';
import 'package:guitarbar/ui/theme.dart';

import 'font_setup.dart';

const _toggleKey = Key('playbar-drawer-toggle');
const _drawerKey = Key('playbar-drawer');
final _island = find.byKey(Key('playbar-island'));

void main() {
  setUpAll(loadScoreFonts);

  // 用例侧状态（每个用例前复位）；回调把它写回并重建。
  var playing = false, paused = false, busy = false, progressiveOn = false;
  var rate = 1.0, position = 1.0, volume = 0.17;
  double? loopA, loopB, seeked;
  var tickMode = TickMode.off;
  var toggles = 0, stops = 0, jumps = 0;
  var open = false;
  var corner = PlayBarCorner.right;
  late void Function(void Function()) rebuild;

  setUp(() {
    playing = paused = busy = progressiveOn = false;
    rate = 1.0;
    position = 1.0;
    volume = 0.17;
    loopA = loopB = seeked = null;
    tickMode = TickMode.off;
    toggles = stops = jumps = 0;
    open = false;
    corner = PlayBarCorner.right;
  });

  /// 贴底播放条浮层（同详情页形态：内容在上，浮层铺满宽度贴底）。
  Future<void> pump(
    WidgetTester tester, {
    bool dark = false,
    Size? size,
    // 自录自检（V1.4 3.1）：入口按钮与面板承载。
    bool recActive = false,
    VoidCallback? onToggleRec,
    Widget? recPanel,
    VoidCallback? onCollapse,
  }) async {
    if (size != null) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }
    await tester.pumpWidget(
      MaterialApp(
        theme: dark ? GuitarBarTheme.dark() : GuitarBarTheme.light(),
        home: Scaffold(
          body: Stack(
            children: [
              const Positioned.fill(child: SizedBox.expand()),
              Align(
                alignment: Alignment.bottomCenter,
                child: StatefulBuilder(
                  builder: (context, setState) {
                    rebuild = setState;
                    return PlayBar(
                      playing: playing,
                      paused: paused,
                      positionSeconds: position,
                      durationSeconds: 100,
                      busy: busy,
                      onToggle: () => toggles++,
                      onStop: () => stops++,
                      onSeek: (s) => seeked = s,
                      rate: rate,
                      onRateChanged: (r) => rebuild(() => rate = r),
                      loopA: loopA,
                      loopB: loopB,
                      onLoopA: _noop,
                      onLoopB: _noop,
                      progressiveOn: progressiveOn,
                      onToggleProgressive: () =>
                          rebuild(() => progressiveOn = !progressiveOn),
                      onClearLoop: () => rebuild(() {
                        loopA = null;
                        loopB = null;
                      }),
                      tickMode: tickMode,
                      onToggleTickMode: () =>
                          rebuild(() => tickMode = tickMode.next),
                      tickBeat: ValueNotifier(-1),
                      tickPerBar: ValueNotifier(4),
                      volume: volume,
                      onVolumeChanged: (v) => rebuild(() => volume = v),
                      corner: corner,
                      onCornerChanged: (c) => rebuild(() => corner = c),
                      drawerOpen: open,
                      onDrawerOpenChanged: (v) => rebuild(() => open = v),
                      onReplay: () => jumps++,
                      recOpen: recPanel != null,
                      recActive: recActive,
                      onToggleRec: onToggleRec,
                      recPanel: recPanel,
                      onCollapse: onCollapse,
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    // 只走两帧：忙碌态的 spinner 无限转，pumpAndSettle 会超时（开合动画
    // 由各用例在操作后自行 settle）。
    await tester.pump();
    await tester.pump();
  }

  Future<void> openTools(WidgetTester tester) async {
    await tester.tap(find.byKey(_toggleKey));
    await tester.pumpAndSettle();
  }

  Future<void> openToolsAfterPump(WidgetTester tester) async {
    await pump(tester);
    await openTools(tester);
  }

  /// 岛上按键是否可点（InkWell 的 onTap 非空）。
  bool enabled(WidgetTester tester, IconData icon) =>
      tester
          .widget<InkWell>(
            find.ancestor(
              of: find.byIcon(icon),
              matching: find.byType(InkWell),
            ),
          )
          .onTap !=
      null;

  Finder inDrawer(Finder f) =>
      find.descendant(of: find.byKey(_drawerKey), matching: f);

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

  testWidgets('镜像排布：抓手永远里侧（右停靠最左 / 左停靠最右），时钟正向',
      (tester) async {
    await pump(tester);
    // 右停靠：里侧=左 → 抓手在主播放左边。
    final dragR = tester.getCenter(find.byIcon(Icons.drag_indicator));
    final playR = tester.getCenter(find.byIcon(Icons.play_arrow));
    expect(dragR.dx, lessThan(playR.dx));
    expect(find.text('0:01'), findsOneWidget);
    // 左停靠：镜像 → 抓手在主播放右边（里侧=右）。
    corner = PlayBarCorner.left;
    rebuild(() {});
    await tester.pumpAndSettle();
    final dragL = tester.getCenter(find.byIcon(Icons.drag_indicator));
    final playL = tester.getCenter(find.byIcon(Icons.play_arrow));
    expect(dragL.dx, greaterThan(playL.dx));
    expect(find.text('0:01'), findsOneWidget);
    // 无收起钮（最终规格去掉 >< 按钮）。
    expect(find.byKey(const Key('playbar-collapse')), findsNothing);
  });

  testWidgets('全岛双向拖：向外推过阈值收起、向内拖换边（左右镜像）',
      (tester) async {
    var collapsed = 0;
    await pump(tester, onCollapse: () => collapsed++);
    // 右停靠向外=右推 80px（阻尼 0.45 → 36 >= 28）→ 收起。
    await tester.drag(find.byIcon(Icons.drag_indicator), const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(collapsed, 1);
    // 向内（左）拖过 22% 行程 → 换边到左下。
    await tester.drag(find.byIcon(Icons.drag_indicator), const Offset(-400, 0));
    await tester.pumpAndSettle();
    expect(corner, PlayBarCorner.left);
    expect(collapsed, 1);
    // 左停靠向外=左推 80px → 收起（镜像）。
    await tester.drag(find.byIcon(Icons.drag_indicator), const Offset(-80, 0));
    await tester.pumpAndSettle();
    expect(collapsed, 2);
  });

  testWidgets('非沉浸 / 自录锁定（onCollapse null）：向外推不溢出也不收起',
      (tester) async {
    await pump(tester);
    await tester.drag(find.byIcon(Icons.drag_indicator), const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(corner, PlayBarCorner.right);
  });

  testWidgets('未播放：主按钮 play 图标；停止钮禁用、回放钮可点；时间显示 m:ss',
      (tester) async {
    position = 65;
    await pump(tester);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    expect(find.byIcon(Icons.pause), findsNothing);
    expect(enabled(tester, Icons.stop), isFalse, reason: '未播放无可停');
    expect(
      enabled(tester, Icons.replay),
      isTrue,
      reason: '没设 AB 段时回放钮 = 整曲从头重播，停止态也可以点',
    );
    expect(find.text('1:05'), findsOneWidget);
    // 岛停在右下角：距右缘 16，岛底在进度线上方 10（+ 轨道高 4）。
    final island = tester.getRect(_island);
    expect(800 - island.right, closeTo(16, 0.5));
    expect(600 - island.bottom, closeTo(14, 0.5));
    expect(island.height, 50);
  });

  testWidgets('播放中：主按钮 pause 图标；停止钮可用并触发 onStop', (tester) async {
    playing = true;
    await pump(tester);
    expect(find.byIcon(Icons.pause), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow), findsNothing);
    expect(enabled(tester, Icons.stop), isTrue);
    await tester.tap(find.byIcon(Icons.stop));
    expect(stops, 1);
  });

  testWidgets('暂停中：主按钮回 play 图标（恢复语义），停止钮仍可用', (tester) async {
    playing = true;
    paused = true;
    await pump(tester);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    expect(find.byIcon(Icons.pause), findsNothing);
    expect(enabled(tester, Icons.stop), isTrue);
  });

  testWidgets('busy：主按钮换 spinner 且禁点，停止钮一并禁用', (tester) async {
    playing = true;
    busy = true;
    await pump(tester);
    // spinner 无限转，pumpAndSettle 会超时——pump 单帧断言。
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(enabled(tester, Icons.stop), isFalse);
    await tester.tap(find.byType(CircularProgressIndicator));
    expect(toggles, 0);
  });

  testWidgets('回放钮：没设 AB 段也能点（整曲重播）；设了 AB 段提示回 A 点；忙碌时禁用', (tester) async {
    await pump(tester);
    // 2026-12-11 用户定：没设 AB 段时这个钮是"整曲从头重播"，所以常亮。
    expect(enabled(tester, Icons.replay), isTrue);
    expect(find.byTooltip('从头重播'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.replay));
    expect(jumps, 1);

    loopA = 10;
    loopB = 30;
    rebuild(() {});
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到 A 点'), findsOneWidget);

    busy = true;
    rebuild(() {});
    await tester.pump();
    expect(enabled(tester, Icons.replay), isFalse, reason: '加载中不可点');
  });

  testWidgets('工具翼：点胶囊展开，再点收起；展开后岛身位置不变', (tester) async {
    await pump(tester);
    expect(find.byKey(_toggleKey), findsOneWidget);
    final before = tester.getRect(_island);
    await openTools(tester);
    expect(open, isTrue);
    expect(find.byKey(_drawerKey), findsOneWidget);
    // 工具翼在岛身正上方 8px。
    final drawer = tester.getRect(find.byKey(_drawerKey));
    expect(tester.getRect(_island).top - drawer.bottom, closeTo(8, 0.5));
    expect(tester.getRect(_island), before);
    await tester.tap(find.byKey(_toggleKey));
    await tester.pumpAndSettle();
    expect(open, isFalse);
  });

  testWidgets('速度步进：− / + 每次 0.05，下限 0.25、上限 2.00', (tester) async {
    await openToolsAfterPump(tester);
    await tester.tap(inDrawer(find.byIcon(Icons.remove)));
    await tester.pumpAndSettle();
    expect(rate, closeTo(0.95, 1e-9));
    await tester.tap(inDrawer(find.byIcon(Icons.add)));
    await tester.pumpAndSettle();
    await tester.tap(inDrawer(find.byIcon(Icons.add)));
    await tester.pumpAndSettle();
    expect(rate, closeTo(1.05, 1e-9));

    rate = 2.0;
    rebuild(() {});
    await tester.pumpAndSettle();
    await tester.tap(inDrawer(find.byIcon(Icons.add)));
    expect(rate, 2.0, reason: '上限 2.00x');
    rate = 0.25;
    rebuild(() {});
    await tester.pumpAndSettle();
    await tester.tap(inDrawer(find.byIcon(Icons.remove)));
    expect(rate, 0.25, reason: '下限 0.25x');
  });

  testWidgets('速度预设：点中间数字原地展开 8 档，选后立即生效并收起', (tester) async {
    await openToolsAfterPump(tester);
    expect(find.byKey(const Key('playbar-rate-presets')), findsNothing);
    await tester.tap(inDrawer(find.text('1.0x')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-rate-presets')), findsOneWidget);
    // 当前档在步进器上也显示一次，所以只在预设面板里数。
    final presets = find.byKey(const Key('playbar-rate-presets'));
    const labels = [
      '0.25x',
      '0.5x',
      '0.75x',
      '1.0x',
      '1.25x',
      '1.5x',
      '1.75x',
      '2.0x',
    ];
    for (final label in labels) {
      final text = find.descendant(of: presets, matching: find.text(label));
      expect(text, findsOneWidget);
      // 每一档都要完整显示成一行（渲染图核对发现过折行后压字）。
      final paragraph = tester.renderObject<RenderParagraph>(text);
      expect(paragraph.didExceedMaxLines, isFalse, reason: '$label 被截断');
      expect(paragraph.size.height, lessThan(20), reason: '$label 折成了两行');
    }
    await tester.tap(inDrawer(find.text('0.75x')));
    await tester.pumpAndSettle();
    expect(rate, 0.75);
    expect(
      find.byKey(const Key('playbar-rate-presets')),
      findsNothing,
      reason: '选择后预设网格自动收起',
    );
    expect(find.text('0.75x'), findsWidgets);
  });

  testWidgets('渐进提速开启：步进器与预设锁定，仍显示实际速度', (tester) async {
    progressiveOn = true;
    loopA = 10;
    loopB = 30;
    rate = 0.85;
    await openToolsAfterPump(tester);
    expect(find.text('渐进接管中'), findsOneWidget);
    expect(
      inDrawer(find.text('0.85x')),
      findsOneWidget,
      reason: '渐进档位不在固定 8 档里，要显示实际速度',
    );
    await tester.tap(inDrawer(find.byIcon(Icons.add)));
    await tester.tap(inDrawer(find.text('0.85x')));
    await tester.pumpAndSettle();
    expect(rate, 0.85, reason: '渐进接管中步进器被锁');
    expect(find.byKey(const Key('playbar-rate-presets')), findsNothing);
  });

  testWidgets('当前速度不在固定档位（0.8x）：显示实际速度而不是 1.0x', (tester) async {
    rate = 0.8;
    await openToolsAfterPump(tester);
    expect(inDrawer(find.text('0.8x')), findsOneWidget);
    expect(find.text('1.0x'), findsNothing);
  });

  testWidgets('渐进开启期间即使 AB 被清除，渐进钮仍可点（否则无法关闭渐进）', (tester) async {
    // 12-03 用户实测：AB 清掉后渐进钮变灰不能点，速度步进器又被渐进锁住。
    progressiveOn = true;
    await openToolsAfterPump(tester);
    expect(
      tester
          .widget<InkWell>(
            find.descendant(
              of: find.byKey(const Key('playbar-progressive')),
              matching: find.byType(InkWell),
            ),
          )
          .onTap,
      isNotNull,
    );
    await tester.tap(find.byKey(const Key('playbar-progressive')));
    await tester.pumpAndSettle();
    expect(progressiveOn, isFalse);
  });

  testWidgets('AB 钮：已设的显示时间，出现清除钮；清除后两钮回到"设 A / 设 B"', (tester) async {
    loopA = 12;
    loopB = 48;
    await openToolsAfterPump(tester);
    expect(inDrawer(find.text('A 0:12')), findsOneWidget);
    expect(inDrawer(find.text('B 0:48')), findsOneWidget);
    await tester.tap(find.byKey(const Key('playbar-clear-loop')));
    await tester.pumpAndSettle();
    expect(loopA, isNull);
    expect(loopB, isNull);
    expect(inDrawer(find.text('设 A')), findsOneWidget);
    expect(inDrawer(find.text('设 B')), findsOneWidget);
    expect(find.byKey(const Key('playbar-clear-loop')), findsNothing);
  });

  testWidgets('工具翼里的曲谱音量：显示百分比，滑杆可调', (tester) async {
    await openToolsAfterPump(tester);
    expect(inDrawer(find.text('17%')), findsOneWidget);
    final slider = find.byKey(const Key('playbar-volume'));
    final box = tester.getRect(slider);
    await tester.tapAt(Offset(box.left + box.width * 0.9, box.center.dy));
    await tester.pumpAndSettle();
    expect(volume, greaterThan(0.5));
    expect(inDrawer(find.text('17%')), findsNothing);
  });

  testWidgets('打点三选钮：图标随模式变化（关 / 仅视觉 / 声音+视觉）', (tester) async {
    await openToolsAfterPump(tester);
    expect(find.byIcon(Icons.av_timer_outlined), findsOneWidget);
    tickMode = TickMode.visual;
    rebuild(() {});
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);
    tickMode = TickMode.full;
    rebuild(() {});
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.av_timer), findsOneWidget);
  });

  testWidgets('点岛上灯排也能循环切换打点模式', (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const Key('playbar-lights')));
    await tester.pumpAndSettle();
    expect(tickMode, TickMode.visual);
  });

  group('左右两档拖拽磁吸', () {
    /// 朝左快拨约 [dx] 像素（每 2ms 走 2px，约 1000px/s），中间不出帧。
    /// 不用 tester.fling：系统的速度估算按真实时间算，上一次移动到抬手
    /// 之间隔了一帧的话，机器慢时会被当成已经停住、速度记成 0，时过时
    /// 不过。这里给每个事件显式写时间戳，结果与机器快慢无关。
    Future<void> flickLeft(WidgetTester tester, double dx) async {
      final g = await tester.startGesture(tester.getCenter(_island));
      var us = 0;
      for (var moved = 0.0; moved < dx; moved += 2) {
        us += 2000;
        await g.moveBy(
          const Offset(-2, 0),
          timeStamp: Duration(microseconds: us),
        );
      }
      await g.up(timeStamp: Duration(microseconds: us + 1000));
    }

    testWidgets('从右侧拖过 22% 行程松手：吸到左侧并通知换边', (tester) async {
      await pump(tester);
      final island = tester.getRect(_island);
      final travel = 800 - island.width - 32;
      await tester.drag(_island, Offset(-travel * 0.3, 0));
      await tester.pumpAndSettle();
      expect(corner, PlayBarCorner.left);
      expect(tester.getRect(_island).left, closeTo(16, 0.5));
    });

    testWidgets('轻拖不到 10% 行程松手：弹回右侧，不换边', (tester) async {
      await pump(tester);
      final travel = 800 - tester.getRect(_island).width - 32;
      await tester.drag(_island, Offset(-travel * 0.08, 0));
      await tester.pumpAndSettle();
      expect(corner, PlayBarCorner.right);
      expect(800 - tester.getRect(_island).right, closeTo(16, 0.5));
    });

    testWidgets('朝另一侧快速一拨（不足 22% 行程）：凭速度吸到左侧', (tester) async {
      await pump(tester);
      final travel = 800 - tester.getRect(_island).width - 32;
      await flickLeft(tester, travel * 0.1);
      await tester.pumpAndSettle();
      expect(corner, PlayBarCorner.left);
    });

    testWidgets('在播放按钮上微抖（< 6px）点击：触发 onToggle，不进入拖拽', (tester) async {
      await pump(tester);
      final before = tester.getRect(_island);
      final g = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.play_arrow)),
      );
      await g.moveBy(const Offset(4, 1));
      await g.up();
      await tester.pumpAndSettle();
      expect(toggles, 1);
      expect(tester.getRect(_island), before);
      expect(corner, PlayBarCorner.right);
    });

    testWidgets('在播放按钮上拖过 6px：进入拖拽，松手不触发按钮', (tester) async {
      await pump(tester);
      final before = tester.getRect(_island);
      final g = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.play_arrow)),
      );
      await g.moveBy(const Offset(-30, 0));
      await tester.pump();
      expect(
        tester.getRect(_island).center.dx,
        closeTo(before.center.dx - 30, 0.5),
        reason: '岛身实时跟手',
      );
      await g.up();
      await tester.pumpAndSettle();
      expect(toggles, 0, reason: '拖拽过的按下不算点击');
      expect(tester.getRect(_island), before, reason: '未过阈值弹回右侧');
    });

    testWidgets('鼠标：点播放键时手抖 4px 仍算点击；移动超过 6px 才算拖拽', (tester) async {
      await pump(tester);
      final center = tester.getCenter(find.byIcon(Icons.play_arrow));
      // 系统的水平拖拽识别器对鼠标固定用 1px 阈值：不处理的话，鼠标点
      // 按钮时抖 2–5px 就会被判成拖拽，按钮反而不触发。
      final click = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
      );
      await click.moveBy(const Offset(4, 0));
      await click.up();
      await tester.pumpAndSettle();
      expect(toggles, 1, reason: '不足 6px 的抖动算点击');
      expect(corner, PlayBarCorner.right);

      final before = tester.getRect(_island);
      final drag = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(-30, 0));
      await tester.pump();
      expect(
        tester.getRect(_island).center.dx,
        closeTo(before.center.dx - 30, 0.5),
        reason: '鼠标拖动同样跟手',
      );
      await drag.up();
      await tester.pumpAndSettle();
      expect(toggles, 1, reason: '拖拽过的按下不算点击');
    });

    testWidgets('吸附动画没走完就再次抓住：从岛所在的位置接着拖，不跳位，停靠角与位置一致', (tester) async {
      await pump(tester);
      final travel = 800 - tester.getRect(_island).width - 32;
      // 往左甩：松手即换边（页面已记成左侧），240ms 吸附动画开始。
      await flickLeft(tester, travel * 0.1);
      await tester.pump();
      expect(corner, PlayBarCorner.left);

      // 动画刚开始就再抓住，往右挪 20px 后松手。岛离右侧还近，应吸回
      // 右侧，页面记录的停靠角也要跟着变回右侧。
      final g = await tester.startGesture(tester.getCenter(_island));
      final grabbed = tester.getRect(_island).left;
      await g.moveBy(const Offset(20, 0));
      await tester.pump();
      expect(
        tester.getRect(_island).left,
        closeTo(grabbed + 20, 1.0),
        reason: '再次抓住时不跳回原停靠位',
      );
      await g.up();
      await tester.pumpAndSettle();
      expect(tester.getRect(_island).right, closeTo(784, 0.5));
      expect(corner, PlayBarCorner.right, reason: '停靠角必须与岛的实际位置一致，不能各说各话');
    });

    testWidgets('拖拽时工具翼立即收起', (tester) async {
      await openToolsAfterPump(tester);
      await tester.drag(_island, const Offset(-40, 0));
      await tester.pumpAndSettle();
      expect(open, isFalse);
    });
  });

  group('工具翼同侧对齐防越界', () {
    for (final c in PlayBarCorner.values) {
      final name = c == PlayBarCorner.left ? '左' : '右';
      testWidgets('停在$name 下角：翼与岛同侧对齐，整体不出界', (tester) async {
        corner = c;
        open = true;
        await pump(tester, size: const Size(834, 1194));
        final island = tester.getRect(_island);
        final drawer = tester.getRect(find.byKey(_drawerKey));
        expect(drawer.left, greaterThanOrEqualTo(0));
        expect(drawer.right, lessThanOrEqualTo(834));
        expect(drawer.bottom, lessThanOrEqualTo(island.top));
        if (c == PlayBarCorner.left) {
          expect(drawer.left, closeTo(island.left, 0.5));
        } else {
          expect(drawer.right, closeTo(island.right, 0.5));
        }
      });
    }
  });

  group('对比度（WCAG ≥ 3.0）', () {
    for (final dark in [false, true]) {
      final palette = dark ? darkPalette : lightPalette;
      testWidgets('${dark ? '深色' : '浅色'}：进度线底轨、音量滑杆未填充轨道对各自底色 ≥ 3:1', (
        tester,
      ) async {
        expect(
          contrast(playBarTrackColor(palette), palette.ground),
          greaterThanOrEqualTo(3.0),
          reason: '底轨与页面底色反差不足，进度线会看不见',
        );
        open = true;
        await pump(tester, dark: dark);
        final sliderTheme = tester
            .widget<SliderTheme>(
              find.ancestor(
                of: find.byKey(const Key('playbar-volume')),
                matching: find.byType(SliderTheme),
              ),
            )
            .data;
        // 翼底 = 半透明 surface 叠在页面底色上。
        final wing = Color.alphaBlend(palette.overlay, palette.ground);
        final inactive = Color.alphaBlend(
          sliderTheme.inactiveTrackColor!,
          wing,
        );
        expect(
          contrast(inactive, wing),
          greaterThanOrEqualTo(3.0),
          reason: '未填充轨道与翼底反差不足，音量低时看不见',
        );
        expect(sliderTheme.activeTrackColor, palette.dataHue);
      });
    }
  });

  group('极端宽度防溢出', () {
    for (final width in [360.0, 834.0]) {
      testWidgets('${width.toInt()} 宽：收起 / 展开 / 预设子面板展开都无溢出', (tester) async {
        loopA = 12;
        loopB = 48;
        position = 50;
        await pump(tester, size: Size(width, 780));
        expect(tester.takeException(), isNull, reason: '收起态');
        await openTools(tester);
        expect(tester.takeException(), isNull, reason: '展开态');
        await tester.tap(inDrawer(find.text('1.0x')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('playbar-rate-presets')), findsOneWidget);
        expect(tester.takeException(), isNull, reason: '预设子面板展开态');
        final drawer = tester.getRect(find.byKey(_drawerKey));
        expect(drawer.left, greaterThanOrEqualTo(0));
        expect(drawer.right, lessThanOrEqualTo(width));
        // 360 宽降为单列（4 个模块上下排），834 宽为 2 列。
        final firstRowBottom = tester.getRect(find.text('AB 循环')).top;
        final speedTop = tester.getRect(find.text('速度')).top;
        expect(firstRowBottom == speedTop, width >= 380);
      });
    }
  });

  testWidgets('贴底进度线画得出来：底轨铺满宽度贴着底边，按下时加粗', (tester) async {
    await pump(tester);
    // 进度线是播放条里唯一带画笔的 CustomPaint（水波纹等也用 CustomPaint）。
    final track = find.descendant(
      of: find.byType(PlayBar),
      matching: find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter != null,
      ),
    );
    expect(track, findsOneWidget);
    // 渲染图核对发现过整条进度线没画出来（宽度为 0）：光测点击和拖动
    // 发现不了，这里直接量绘制区域的尺寸。
    final rect = tester.getRect(track);
    expect(rect.width, 800, reason: '底轨要铺满宽度');
    expect(rect.height, 4);
    expect(rect.bottom, 600, reason: '贴着内容区底边');
    final g = await tester.startGesture(const Offset(100, 595));
    // 按下回调要等系统的按下判定时间（100ms）才触发，加粗动画再走 140ms。
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.getRect(track).height, 10, reason: '按下时加粗到 10');
    expect(tester.getRect(track).bottom, 600, reason: '加粗时仍然贴底');
    await g.up();
    await tester.pumpAndSettle();
    expect(tester.getRect(track).height, 4, reason: '松手后回到 4');
  });

  testWidgets('贴底进度线：拖动只预览并显示时间胶囊，松手才 onSeek', (tester) async {
    await pump(tester);
    final g = await tester.startGesture(const Offset(80, 595));
    await g.moveBy(const Offset(30, 0));
    await tester.pump();
    await g.moveTo(const Offset(500, 595));
    await tester.pump();
    expect(seeked, isNull, reason: '拖动中不连续切音');
    // 松手位置 500/800 = 62.5s。
    expect(find.text('1:03'), findsOneWidget, reason: '拖动时显示目标时间');
    await g.up();
    await tester.pumpAndSettle();
    expect(seeked, closeTo(62.5, 2.0));
    expect(find.text('1:03'), findsNothing, reason: '松手后胶囊消失');
  });

  testWidgets('进度线按下后（还没拖动）指针被取消：丢弃预览，不 seek', (tester) async {
    await pump(tester);
    final g = await tester.startGesture(const Offset(400, 595));
    // 按下回调要等系统的按下判定时间（100ms）才触发。
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('0:50'), findsOneWidget, reason: '按下即预览');
    await g.cancel();
    await tester.pumpAndSettle();
    expect(seeked, isNull, reason: '被取消的按下不应定位，更不应在停止态起播');
    expect(find.text('0:50'), findsNothing);
  });

  testWidgets('开关节进提速：工具翼入口与岛身的宽度不变，左边的走带键不位移', (tester) async {
    await pump(tester);
    final toggle = tester.getSize(find.byKey(_toggleKey)).width;
    final island = tester.getSize(_island).width;
    final play = tester.getRect(find.byIcon(Icons.play_arrow));
    // 开启后速度从 1.0x 变成 0.75x，入口里还多一个闪电标记。
    progressiveOn = true;
    rate = 0.75;
    rebuild(() {});
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(_toggleKey)).width, toggle);
    expect(tester.getSize(_island).width, island);
    expect(tester.getRect(find.byIcon(Icons.play_arrow)), play);
  });

  testWidgets('工具翼收起后，岛身与进度线之外不拦点击', (tester) async {
    var bodyTaps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(
          body: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => bodyTaps++,
                  child: const SizedBox.expand(),
                ),
              ),
              const Align(
                alignment: Alignment.bottomCenter,
                child: PlayBar(
                  playing: false,
                  paused: false,
                  positionSeconds: 0,
                  durationSeconds: 100,
                  onToggle: _noop,
                  onStop: _noop,
                  onSeek: _noopSeek,
                  rate: 1,
                  onRateChanged: _noopRate,
                  loopA: null,
                  loopB: null,
                  onLoopA: _noop,
                  onLoopB: _noop,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final island = tester.getRect(_island);
    // 岛身左侧同一高度、工具翼原占位区：点击应落到下层内容。
    await tester.tapAt(Offset(island.left - 40, island.center.dy));
    await tester.tapAt(Offset(island.right - 20, island.top - 40));
    expect(bodyTaps, 2);
    // 岛身与底部进度线自身照常拦截。
    await tester.tapAt(const Offset(400, 596));
    expect(bodyTaps, 2);
  });

  testWidgets('自录入口：默认灰色话筒钮，点击触发 onToggleRec；干录中换红色实心话筒',
      (tester) async {
    var recTaps = 0;
    await pump(tester, onToggleRec: () => recTaps++);
    expect(find.byIcon(Icons.mic_none), findsOneWidget);
    expect(find.byIcon(Icons.mic), findsNothing);
    await tester.tap(find.byTooltip('自录自检'));
    await tester.pump();
    expect(recTaps, 1);

    // 干录进行中：红色 + mic 图标（按钮样式，回调照常）。
    await pump(tester, recActive: true, onToggleRec: () => recTaps++);
    expect(find.byIcon(Icons.mic), findsOneWidget);
    expect(find.byIcon(Icons.mic_none), findsNothing);
    // 岛上按键的底色画在 InkWell 外层的 DecoratedBox 上（Material 是
    // transparency）。
    final box = tester.widget<DecoratedBox>(
      find.ancestor(
          of: find.byIcon(Icons.mic),
          matching: find.byType(DecoratedBox)).first,
    );
    final deco = box.decoration as BoxDecoration;
    expect(
        deco.color,
        lightPalette.negative,
        reason: '干录中按钮底色 = negative（正在录音提示）');
  });

  testWidgets('自录面板：传入 recPanel 时在岛的正上方显示，收起时不占位',
      (tester) async {
    await pump(tester);
    expect(find.text('AB 段自检'), findsNothing);
    await pump(tester,
        recPanel: SizedBox(height: 40, child: const Text('AB 段自检')));
    expect(find.text('AB 段自检'), findsOneWidget);
    final panelTop = tester.getTopLeft(find.text('AB 段自检')).dy;
    final islandTop = tester.getTopLeft(_island).dy;
    expect(panelTop < islandTop, isTrue, reason: '面板在岛上方');
    // 收起（recPanel 传 null）：面板消失。
    await pump(tester);
    expect(find.text('AB 段自检'), findsNothing);
  });
}

void _noop() {}

void _noopSeek(double seconds) {}

void _noopRate(double rate) {}
