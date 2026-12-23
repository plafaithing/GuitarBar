import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/dark_score_tone.dart';
import 'package:guitarbar/ui/scores/source_viewer.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:image/image.dart' as img;

// 1x1 合法 PNG（同 score_detail_page_test 用法，真实可解码）。
const _pngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

/// 临时目录造 n 张页图。
Directory _makePages(int n) {
  final tmp = Directory.systemTemp.createTempSync('sourceviewer');
  addTearDown(() => tmp.deleteSync(recursive: true));
  for (var i = 1; i <= n; i++) {
    File('${tmp.path}${Platform.pathSeparator}'
            'page-${i.toString().padLeft(3, '0')}.png')
        .writeAsBytesSync(base64Decode(_pngBase64));
  }
  return tmp;
}

List<File> _files(Directory dir, int n) => [
      for (var i = 1; i <= n; i++)
        File('${dir.path}${Platform.pathSeparator}'
            'page-${i.toString().padLeft(3, '0')}.png')
    ];

Future<void> _pumpViewer(WidgetTester tester, SourceViewer viewer,
    {TargetPlatform? platform}) async {
  final theme = GuitarBarTheme.light();
  await tester.pumpWidget(MaterialApp(
      theme: platform == null ? theme : theme.copyWith(platform: platform),
      home: Scaffold(body: viewer)));
  await tester.pumpAndSettle();
}

Future<void> _wheel(WidgetTester tester, Offset delta,
    {bool ctrl = false}) async {
  if (ctrl) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendEventToBinding(PointerScrollEvent(
      position: tester.getCenter(find.byType(SourceViewer)),
      scrollDelta: delta));
  await tester.pump();
  if (ctrl) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

Matrix4 _matrix(WidgetTester tester) {
  final els = find.byKey(SourceViewer.transformKey).evaluate().toList();
  return (els.first.widget as Transform).transform;
}

/// 双击（两次 tap 间隔 kDoubleTapMinTime）。
Future<void> _doubleTap(WidgetTester tester) async {
  await tester.tap(find.byType(SourceViewer));
  await tester.pump(kDoubleTapMinTime);
  await tester.tap(find.byType(SourceViewer));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Ctrl+滚轮缩放锚在光标位置（局部放大）', (tester) async {
    final dir = _makePages(1);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 1)));
    // 光标停在偏离中心处 Ctrl+上滚两格 → 1.2 倍，光标处内容点不动。
    final at = tester.getTopLeft(find.byType(SourceViewer)) +
        const Offset(600, 200);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    for (var i = 0; i < 2; i++) {
      await tester.sendEventToBinding(
          PointerScrollEvent(position: at, scrollDelta: const Offset(0, -120)));
      await tester.pump();
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    final m = _matrix(tester);
    final s = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    // 锚定不变量：p' = p·s + t，锚点处 p' == p。
    expect(600 * s + t.x, closeTo(600, 0.5));
    expect(200 * s + t.y, closeTo(200, 0.5));
  });

  testWidgets('单击上报沉浸态切换回调；双击不触发', (tester) async {
    // 沉浸态（隐藏标题栏）归页面层管——查看器只上报点击。
    var toggles = 0;
    final dir = _makePages(1);
    await _pumpViewer(
        tester,
        SourceViewer(
            pagePngs: _files(dir, 1),
            onToggleImmersive: () => toggles++));
    // 与双击共存：单击识别器要等双击超时窗口（kDoubleTapTimeout）确认
    // 没有第二击才放行——推进时钟后断言。
    Future<void> click() async {
      await tester.tap(find.byType(SourceViewer));
      await tester.pump();
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
      await tester.pumpAndSettle();
    }

    await click();
    expect(toggles, 1);
    await click();
    expect(toggles, 2);
    // 双击不应触发（两次点击间隔 < kDoubleTapMinTime）。
    await tester.tap(find.byType(SourceViewer));
    await tester.pump(kDoubleTapMinTime);
    await tester.tap(find.byType(SourceViewer));
    await tester.pumpAndSettle();
    expect(toggles, 2);
  });

  testWidgets('单页图放大后也有缩放指示（右下角独立浮层），可复位',
      (tester) async {
    // 单页没有页码浮层——缩放指示须独立出现。
    final dir = _makePages(1);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 1)));
    expect(find.byIcon(Icons.restore), findsNothing);
    await _wheel(tester, const Offset(0, -120), ctrl: true);
    await tester.pumpAndSettle();
    expect(find.text('110%'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.restore));
    await tester.pumpAndSettle();
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.0, 0.001));
    expect(find.byIcon(Icons.restore), findsNothing);
  });

  testWidgets('缩放指示：放大后显示百分比，点它一键回 100%', (tester) async {
    // 底部浮层（页码/缩放指示）仅多页时显示。
    final dir = _makePages(2);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 2)));
    // 未放大：不显示缩放指示。
    expect(find.byIcon(Icons.restore), findsNothing);
    // Ctrl+上滚 3 格 → 130%。
    for (var i = 0; i < 3; i++) {
      await _wheel(tester, const Offset(0, -120), ctrl: true);
    }
    await tester.pumpAndSettle();
    expect(find.text('130%'), findsOneWidget);
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.3, 0.001));
    // 点缩放指示 → 复位 100%，指示消失。
    await tester.tap(find.byIcon(Icons.restore));
    await tester.pumpAndSettle();
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.0, 0.001));
    expect(find.byIcon(Icons.restore), findsNothing);
  });

  testWidgets('翻页动画进行中 Ctrl+滚轮：缩放不被翻页复位吃掉', (tester) async {
    // 2026-11-30 用户实测"Ctrl+滚轮概率失效"根因之一：普通滚轮翻页的
    // 250ms 动画中 Ctrl+滚轮缩放，动画完成 onPageChanged 复位矩阵——
    // 缩放被吃回 100%。修复：Ctrl 回调先 jump 对齐当前页（触发复位）
    // 再缩放。
    final dir = _makePages(2);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 2)));
    // 普通滚轮翻页（起动画，不 settle）。
    await _wheel(tester, const Offset(0, 120));
    // 等动画走到中途（100ms 处 page≈0.4——0 时长 pump 时页码还是
    // 整数，"动画中 jump 对齐"的修复条件不会触发）。
    await tester.pump(const Duration(milliseconds: 100));
    // 动画中 Ctrl+滚轮缩放。
    await _wheel(tester, const Offset(0, -120), ctrl: true);
    await tester.pumpAndSettle();
    // 复位已先于缩放发生 → 终态是缩放，不是 identity。
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.1, 0.001),
        reason: '翻页动画中的 Ctrl+滚轮缩放不得被 onPageChanged 复位');
  });

  testWidgets('空页图显示占位文案', (tester) async {
    await _pumpViewer(tester, const SourceViewer(pagePngs: []));
    expect(find.text('没有页图'), findsOneWidget);
  });

  testWidgets('滚轮翻页：下滚下一页、上滚上一页', (tester) async {
    final dir = _makePages(2);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 2)));
    expect(find.text('1 / 2'), findsOneWidget);
    await _wheel(tester, const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await _wheel(tester, const Offset(0, -120));
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
  });

  testWidgets('Ctrl+滚轮缩放；缩放态滚轮翻页锁定（平移不翻页）', (tester) async {
    final dir = _makePages(2);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 2)));
    // Ctrl+上滚 → 放大一格（1.0 + 0.1）
    await _wheel(tester, const Offset(0, -120), ctrl: true);
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.1, 0.001));
    // 缩放态普通滚轮 → 垂直平移：页码不变、translate.y 减小（内容上移）
    final tyBefore = _matrix(tester).getTranslation().y;
    await _wheel(tester, const Offset(0, 120));
    expect(find.text('1 / 2'), findsOneWidget);
    expect(_matrix(tester).getTranslation().y, lessThan(tyBefore));
    // 双击复位后滚轮恢复翻页
    await _doubleTap(tester);
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.0, 0.001));
    await _wheel(tester, const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
  });

  testWidgets('双击放大到 2.5 倍，锚在双击位置（点哪里放大哪里）；再双击复位',
      (tester) async {
    final dir = _makePages(1);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 1)));
    // 偏离中心的双击点：局部放大锚定——该点的内容放大后仍留在原屏幕位。
    final anchor = tester.getTopLeft(find.byType(SourceViewer)) +
        const Offset(150, 90);
    await tester.tapAt(anchor);
    await tester.pump(kDoubleTapMinTime);
    await tester.tapAt(anchor);
    await tester.pumpAndSettle();
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(2.5, 0.001));
    // 锚定不变量：p' = p·s + t，锚点处 p' == p → t = p·(1-s)
    final t = _matrix(tester).getTranslation();
    expect(t.x, closeTo(150 * (1 - 2.5), 0.5));
    expect(t.y, closeTo(90 * (1 - 2.5), 0.5));
    await _doubleTap(tester);
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.0, 0.001));
  });

  testWidgets('双指捏合放大（锚点指间）', (tester) async {
    final dir = _makePages(1);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 1)));
    final g1 = await tester.startGesture(const Offset(300, 300));
    final g2 = await tester.startGesture(const Offset(500, 300));
    await tester.pump();
    // 张开 200 → 300：比例 1.5
    await g1.moveBy(const Offset(-50, 0));
    await g2.moveBy(const Offset(50, 0));
    await tester.pump();
    await g1.up();
    await g2.up();
    await tester.pumpAndSettle();
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.5, 0.01));
  });

  testWidgets('触摸横拉翻页（拖过半屏松手进下一页）', (tester) async {
    final dir = _makePages(2);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 2)));
    final g = await tester
        .startGesture(tester.getCenter(find.byType(SourceViewer)));
    await tester.pump();
    // 拖 500/800 过半屏：松手按 round(0.625) 对齐下一页。甩动速度路径
    // 不在此测——widget 测试 fake clock 不推进 pointer 事件时间戳（恒 0），
    // dt=0 时速度恒 0，settle 走 round 分支。
    await g.moveBy(const Offset(-250, 0));
    await tester.pump();
    await g.moveBy(const Offset(-250, 0));
    await tester.pump();
    await g.up();
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
  });

  testWidgets('触屏横滑循环：末页左滑回首页、首页右滑到末页', (tester) async {
    final dir = _makePages(2);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 2)));
    Future<void> swipe(double dx) async {
      final g = await tester
          .startGesture(tester.getCenter(find.byType(SourceViewer)));
      await tester.pump();
      await g.moveBy(Offset(dx / 2, 0));
      await tester.pump();
      await g.moveBy(Offset(dx / 2, 0));
      await tester.pump();
      await g.up();
      await tester.pumpAndSettle();
    }

    bool hintShown() => tester
            .widget<AnimatedOpacity>(find.ancestor(
                of: find.text('已回到第一页'),
                matching: find.byType(AnimatedOpacity)))
            .opacity ==
        1;
    expect(find.text('1 / 2'), findsOneWidget);
    // 左滑到末页，再左滑 → 循环回首页（末→首）。
    await swipe(-500);
    expect(find.text('2 / 2'), findsOneWidget);
    await swipe(-500);
    expect(find.text('1 / 2'), findsOneWidget);
    expect(hintShown(), isTrue, reason: '循环回绕须有轻提醒');
    await tester.pump(const Duration(seconds: 2));
    // 首页右滑 → 循环到末页（首→末）。
    await swipe(500);
    expect(find.text('2 / 2'), findsOneWidget);
    expect(hintShown(), isTrue);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('单页不循环：触屏横滑不翻页、不触发回绕提醒', (tester) async {
    final dir = _makePages(1);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 1)));
    final controller =
        tester.widget<PageView>(find.byType(PageView)).controller!;
    final before = controller.page!;
    final g = await tester
        .startGesture(tester.getCenter(find.byType(SourceViewer)));
    await tester.pump();
    await g.moveBy(const Offset(-250, 0));
    await tester.pump();
    await g.moveBy(const Offset(-250, 0));
    await tester.pump();
    await g.up();
    await tester.pumpAndSettle();
    expect(controller.page, closeTo(before, 0.001), reason: '单页横滑不移动');
    expect(
        tester
            .widget<AnimatedOpacity>(find.ancestor(
                of: find.text('已回到第一页'),
                matching: find.byType(AnimatedOpacity)))
            .opacity,
        0,
        reason: '单页不触发循环提醒');
  });

  testWidgets('页模式缩放态单指拖动是平移，不触发翻页/循环', (tester) async {
    final dir = _makePages(2);
    await _pumpViewer(tester, SourceViewer(pagePngs: _files(dir, 2)));
    await _wheel(tester, const Offset(0, -120), ctrl: true);
    await tester.pumpAndSettle();
    final t0 = _matrix(tester).getTranslation();
    final g = await tester
        .startGesture(tester.getCenter(find.byType(SourceViewer)));
    await tester.pump();
    await g.moveBy(const Offset(-250, 0));
    await tester.pump();
    await g.moveBy(const Offset(-250, 0));
    await tester.pump();
    await g.up();
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget, reason: '缩放态拖动不翻页');
    expect(_matrix(tester).getTranslation().x, lessThan(t0.x),
        reason: '缩放态拖动应平移内容');
  });

  testWidgets('文本模式：全文展示、无翻页、复制按钮写剪贴板', (tester) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = call.arguments['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    const text = '<GPIF><Score>hello</Score></GPIF>';
    await _pumpViewer(
        tester, const SourceViewer(pagePngs: [], gpxSourceText: text));
    expect(find.textContaining('<GPIF>'), findsOneWidget);
    expect(find.byType(PageView), findsNothing); // 文本模式无翻页
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(clipboard, text);
  });

  testWidgets('文本模式：滚轮滚动（内容上移）、Ctrl+滚轮缩放', (tester) async {
    // 长文本（50 行 ≈ 840px > 视口 600px）才有滚动余量。
    final long = [for (var i = 0; i < 50; i++) 'line $i'].join('\n');
    await _pumpViewer(
        tester, SourceViewer(pagePngs: const [], gpxSourceText: long));
    await _wheel(tester, const Offset(0, 120));
    expect(_matrix(tester).getTranslation().y, lessThan(0));
    await _wheel(tester, const Offset(0, -120), ctrl: true);
    expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.1, 0.001));
  });

  group('竖看（连续滚动）模式', () {
    /// 等页图真正解码并完成布局：Image.file 的解码是真实异步 IO，
    /// pumpAndSettle 不等它。**必须在 runAsync 内交替"等真实时间 +
    /// pump"**——只 runAsync 延时不 pump，解码回调不会触发重新布局
    ///（探针实证：Image 高度停在 0、列表滚动范围 0；8 轮 80ms 交替
    /// 后高 2400、范围 6618）。
    Future<void> settleImages(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 80)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    /// 造 n 张竖长页图（400×1200）的临时目录——每页远高于视口，列表
    /// 才有可滚动距离（默认 1×1 测试图放大后整列才几像素，滚不动）。
    /// 图片文件句柄在 widget 树卸载前不释放：清理放到 tearDownAll 之后
    /// 由测试框架收尾时进行会失败（PathAccessException）——这里注册的
    /// 清理先卸载 widget 再删目录。
    List<File> makeTallPages(WidgetTester tester, int n) {
      final tmp = Directory.systemTemp.createTempSync('sourceviewer');
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {
          // 句柄偶发未及时释放：留给系统临时目录清理，不让测试误报。
        }
      });
      final bytes = img.encodePng(img.Image(width: 400, height: 1200));
      return [
        for (var i = 1; i <= n; i++)
          File('${tmp.path}${Platform.pathSeparator}page-'
                  '${i.toString().padLeft(3, '0')}.png')
            ..writeAsBytesSync(bytes)
      ];
    }

    /// 切到竖看：点底栏的模式切换钮（多页才有底栏），并等页图解码完成。
    Future<void> toScrollMode(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.view_agenda_outlined));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.swap_horiz), findsOneWidget);
      await settleImages(tester);
    }

    /// 竖看列表项的实际渲染宽度（= 视口宽 × 比例）——竖看不走矩阵，
    /// 用真实尺寸断言"画面真的放大了"，而不是只看百分比数字。
    double itemWidth(WidgetTester tester) =>
        tester.getSize(find.byType(Image).first).width;

    double scrollPixels(WidgetTester tester) => tester
        .state<ScrollableState>(find.byType(Scrollable))
        .position
        .pixels;

    testWidgets('竖看滚动时右下角页号跟随当前页（2026-12-09：此前恒显示 1）',
        (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 4)));
      await settleImages(tester);
      await toScrollMode(tester);
      expect(find.text('1 / 4'), findsOneWidget, reason: '顶部：第 1 页');
      final state = tester.state<ScrollableState>(find.byType(Scrollable));
      // 每页的实际显示高度（图片按查看器宽度等比缩放）+ 6 的间距。
      final pageH = tester.getSize(find.byType(Image).first).height + 6;
      // 滚到 [target]（不超过滚动范围）。列表只构建视口附近的页，后面的
      // 页要先被构建、解码才有高度，滚动范围才会变长；一次跳太远会让
      // 未解码的页带着 0 高度被回收，滚动几何失真——按视口高逐屏滚，
      // 每屏等图片解码完成（贴近真实翻阅节奏）。
      Future<void> scrollTo(double target) async {
        var pos = state.position.pixels;
        final limit = target.isInfinite
            ? () => state.position.maxScrollExtent
            : () => target;
        for (var i = 0; i < 30; i++) {
          final goal = limit();
          if (pos >= goal - 0.5) break;
          pos = math.min(goal, pos + 600);
          state.position.jumpTo(pos.clamp(0.0, state.position.maxScrollExtent));
          await settleImages(tester);
        }
        await tester.pumpAndSettle();
      }

      // 滚到第 3 页的中部。
      await scrollTo(2 * pageH + pageH * 0.4);
      expect(find.text('3 / 4'), findsOneWidget);
      // 滚到底部：第 4 页。
      await scrollTo(double.infinity);
      expect(find.text('4 / 4'), findsOneWidget);
      // 滚回顶部。
      state.position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.text('1 / 4'), findsOneWidget);
    });

    testWidgets('单页：滚轮不翻页/不滚动（2026-12-15 用户定），缩放照常',
        (tester) async {
      // 单页没有底栏（竖看切换钮只在多页显示），默认页模式。
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 1)));
      await settleImages(tester);
      final before = _matrix(tester);
      for (var i = 0; i < 4; i++) {
        await _wheel(tester, const Offset(0, 120));
      }
      await tester.pumpAndSettle();
      final after = _matrix(tester);
      expect(after.getMaxScaleOnAxis(), closeTo(before.getMaxScaleOnAxis(), 0.001),
          reason: '单页滚轮不改比例');
      expect(after.getTranslation().y, closeTo(before.getTranslation().y, 0.5),
          reason: '单页滚轮不平移（不是竖看，没有纵向内容可滚）');
      // 缩放保留：Ctrl+滚轮放大。
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await tester.pumpAndSettle();
      expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.1, 0.001));
    });

    testWidgets('多页竖看：到底继续滚仍回顶（原有循环不受单页改动影响）',
        (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 3)));
      await settleImages(tester);
      await toScrollMode(tester);
      final state = tester.state<ScrollableState>(find.byType(Scrollable));
      state.position.jumpTo(state.position.maxScrollExtent);
      await tester.pumpAndSettle();
      // 三格累积 360px 越过回顶阈值（260px）；回顶后同一滚轮事件还会
      // 让列表从顶部继续往下滚一格左右。
      for (var i = 0; i < 3; i++) {
        await _wheel(tester, const Offset(0, 120));
      }
      await tester.pumpAndSettle();
      expect(state.position.pixels, lessThan(600), reason: '多页到底回顶');
    });

    testWidgets('多页竖看：触屏到底继续上滑回顶部（触屏循环）', (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 3)));
      await settleImages(tester);
      await toScrollMode(tester);
      final state = tester.state<ScrollableState>(find.byType(Scrollable));
      state.position.jumpTo(state.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(state.position.maxScrollExtent, greaterThan(600));
      final g = await tester.startGesture(
          tester.getCenter(find.byType(ListView)));
      await tester.pump();
      await g.moveBy(const Offset(0, -200));
      await tester.pump();
      await g.moveBy(const Offset(0, -200));
      await tester.pump();
      await g.up();
      await tester.pumpAndSettle();
      expect(state.position.pixels, lessThan(600), reason: '多页触屏到底回顶');
      expect(
          tester
              .widget<AnimatedOpacity>(find.ancestor(
                  of: find.text('已回到第一页'),
                  matching: find.byType(AnimatedOpacity)))
              .opacity,
          1,
          reason: '回顶显示轻提醒');
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('竖看 iOS 弹性物理：触屏到底继续上拉回顶部（真机多帧小步）',
        (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 3)),
          platform: TargetPlatform.iOS);
      await settleImages(tester);
      await toScrollMode(tester);
      final state = tester.state<ScrollableState>(find.byType(Scrollable));
      expect(state.position.physics, isA<BouncingScrollPhysics>());
      state.position.jumpTo(state.position.maxScrollExtent);
      await tester.pumpAndSettle();
      final g = await tester.startGesture(
          tester.getCenter(find.byType(ListView)));
      await tester.pump();
      // 真机触摸是几十个小步事件：弹性物理越界时 pixels 会越过 max，
      // 每个小步都会发 ScrollUpdateNotification（测试/桌面 Clamping 不越界
      // 不发），曾把累积每帧清零导致真机永不回顶。
      for (var i = 0; i < 40; i++) {
        await g.moveBy(const Offset(0, -9));
        await tester.pump(const Duration(milliseconds: 16));
        if (state.position.pixels < 600) break;
      }
      await g.up();
      await tester.pumpAndSettle();
      expect(state.position.pixels, lessThan(600), reason: '多页触屏到底回顶');
      expect(
          tester
              .widget<AnimatedOpacity>(find.ancestor(
                  of: find.text('已回到第一页'),
                  matching: find.byType(AnimatedOpacity)))
              .opacity,
          1,
          reason: '回顶显示轻提醒');
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('竖看 iOS 弹性物理：触屏顶部继续下拉跳到最后一页', (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 3)),
          platform: TargetPlatform.iOS);
      await settleImages(tester);
      await toScrollMode(tester);
      final state = tester.state<ScrollableState>(find.byType(Scrollable));
      final max = state.position.maxScrollExtent;
      expect(max, greaterThan(600));
      final g = await tester.startGesture(
          tester.getCenter(find.byType(ListView)));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await g.moveBy(const Offset(0, 9));
        await tester.pump(const Duration(milliseconds: 16));
        if (state.position.pixels > 600) break;
      }
      await g.up();
      await tester.pumpAndSettle();
      await settleImages(tester);
      expect(state.position.pixels, greaterThan(state.position.maxScrollExtent - 100),
          reason: '多页触屏顶部下拉到底');
      expect(
          tester
              .widget<AnimatedOpacity>(find.ancestor(
                  of: find.text('已到最后一页'),
                  matching: find.byType(AnimatedOpacity)))
              .opacity,
          1,
          reason: '回尾显示轻提醒');
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('竖看缩放态单指上滑是平移，不触发循环回顶', (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 3)));
      await settleImages(tester);
      await toScrollMode(tester);
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await settleImages(tester);
      final state = tester.state<ScrollableState>(find.byType(Scrollable));
      state.position.jumpTo(state.position.maxScrollExtent);
      await tester.pumpAndSettle();
      final g = await tester.startGesture(
          tester.getCenter(find.byType(ListView)));
      await tester.pump();
      await g.moveBy(const Offset(0, -200));
      await tester.pump();
      await g.moveBy(const Offset(0, -200));
      await tester.pump();
      await g.up();
      await tester.pumpAndSettle();
      expect(find.text('110%'), findsOneWidget);
    });

    testWidgets('Ctrl+滚轮：真的放大画面，且不带动纵向滚动', (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 6)));
      await settleImages(tester);
      await toScrollMode(tester);
      final w0 = itemWidth(tester);
      expect(w0, tester.getSize(find.byType(SourceViewer)).width);
      final scrollBefore = scrollPixels(tester);
      // Ctrl+上滚两格 → 120%。
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await settleImages(tester);
      expect(find.text('120%'), findsOneWidget);
      expect(itemWidth(tester), closeTo(w0 * 1.2, 1.0),
          reason: '列表项宽度须随比例变宽——画面真的放大');
      expect((scrollPixels(tester) - scrollBefore).abs(), lessThan(1.0),
          reason: 'Ctrl+滚轮是缩放，不该同时滚动图片');
    });

    testWidgets('放大后仍可纵向滚动看后面的内容（滚轮 + 手指拖动）',
        (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 6)));
      await settleImages(tester);
      await toScrollMode(tester);
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await settleImages(tester);
      final before = scrollPixels(tester);
      // 鼠标滚轮下滚（不走手势竞技场）。
      await _wheel(tester, const Offset(0, 120));
      await tester.pumpAndSettle();
      final afterWheel = scrollPixels(tester);
      // 回归守卫（2026-11-30 线上真 bug）：滚到中间后（两向都有空间）
      // Ctrl+滚轮必须仍是缩放——内层 Scrollable 抢先登记滚轮信号会让
      // 缩放失效、只滚动。此刻 110%：再放大一格 → 120%，滚动位置不变。
      final zBefore = itemWidth(tester);
      final sBefore = scrollPixels(tester);
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await settleImages(tester);
      expect(itemWidth(tester), closeTo(zBefore / 1.1 * 1.2, 1.0),
          reason: '列表中部 Ctrl+滚轮仍须缩放（不得被 ListView 抢走）');
      expect((scrollPixels(tester) - sBefore).abs(), lessThan(1.0),
          reason: 'Ctrl+滚轮不得带动滚动');
      // 触屏手指上滑（手势竞技场：ListView 的垂直拖动须赢过外层手势）。
      await tester.drag(find.byType(ListView), const Offset(0, -150));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      final afterDrag = scrollPixels(tester);
      expect(afterWheel, greaterThan(before),
          reason: '放大后滚轮应继续向下看（before=$before wheel=$afterWheel drag=$afterDrag）');
      expect(afterDrag, greaterThan(afterWheel),
          reason: '放大后手指上滑应继续向下看');
      // 第三滚（Ctrl）后比例 120%——列表中部 Ctrl+滚轮仍须缩放（回归
      // 守卫断言过）+ 拖动不改变比例。
      expect(find.text('120%'), findsOneWidget, reason: '滚动不改变比例');
    });

    testWidgets('放大后鼠标拖动也纵向滚动（桌面鼠标不在 dragDevices）',
        (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 6)));
      await settleImages(tester);
      await toScrollMode(tester);
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await settleImages(tester);
      final before = scrollPixels(tester);
      // 鼠标拖动（kind: mouse）：Flutter 桌面默认鼠标拖不动 ListView
      //（dragDevices 不含 mouse）——纵向位移须由查看器自己驱动滚动。
      final g = await tester.startGesture(
          tester.getCenter(find.byType(ListView)),
          kind: PointerDeviceKind.mouse);
      await tester.pump();
      await g.moveBy(const Offset(0, -80));
      await tester.pump();
      await g.moveBy(const Offset(0, -40));
      await tester.pump();
      await g.up();
      await tester.pumpAndSettle();
      expect(scrollPixels(tester), greaterThan(before + 100),
          reason: '鼠标上滑拖动应向下滚动（无 ListView 识别器参与）');
      // 拖动不影响缩放比例。
      expect(find.text('110%'), findsOneWidget);
    });

    testWidgets('放大后双击复位（竖看手势树此前没接双击）', (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 3)));
      await settleImages(tester);
      await toScrollMode(tester);
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await settleImages(tester);
      expect(find.text('110%'), findsOneWidget);
      // 双击查看区 → 复位 100%（列表项宽回视口宽）。
      final w0 = itemWidth(tester);
      await tester.tap(find.byType(SourceViewer));
      await tester.pump(kDoubleTapMinTime);
      await tester.tap(find.byType(SourceViewer));
      await tester.pumpAndSettle();
      expect(itemWidth(tester), closeTo(w0 / 1.1, 0.5),
          reason: '双击应复位到 100%');
      expect(find.byIcon(Icons.restore), findsNothing);
    });

    testWidgets('滚轮落在右下角底栏上：Ctrl 仍缩放（命中即止的转发）',
        (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: _files(_makePages(2), 2)));
      // 底栏在右下角（12,12）——Stack 上层命中即止，须由底栏自身转发。
      final bar = tester.getTopLeft(find.byIcon(Icons.restore).evaluate().isNotEmpty
              ? find.byIcon(Icons.restore)
              : find.byIcon(Icons.view_agenda_outlined));
      final at = bar + const Offset(2, 2);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendEventToBinding(PointerScrollEvent(
          position: at, scrollDelta: const Offset(0, -120)));
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(_matrix(tester).getMaxScaleOnAxis(), closeTo(1.1, 0.001),
          reason: '底栏区域 Ctrl+滚轮也须缩放');
    });

    testWidgets('缩回 100% 时底栏指示消失，列表宽回视口宽', (tester) async {
      await _pumpViewer(tester, SourceViewer(pagePngs: makeTallPages(tester, 2)));
      await settleImages(tester);
      await toScrollMode(tester);
      final w0 = itemWidth(tester);
      await _wheel(tester, const Offset(0, -120), ctrl: true);
      await settleImages(tester);
      expect(find.text('110%'), findsOneWidget);
      expect(itemWidth(tester), closeTo(w0 * 1.1, 1.0));
      // 分两次 Ctrl+下滚（110 → 100 → 90 被钳 100）：观察每步后的比例。
      await _wheel(tester, const Offset(0, 120), ctrl: true);
      await settleImages(tester);
      expect(find.byIcon(Icons.restore), findsNothing);
      expect(itemWidth(tester), closeTo(w0, 0.5), reason: '列表宽回到原宽');
    });
  });

  group('深色模式曲谱护眼滤色', () {
    Future<void> pumpDark(WidgetTester tester, Widget viewer) async {
      await tester.pumpWidget(MaterialApp(
          theme: GuitarBarTheme.dark(), home: Scaffold(body: viewer)));
      await tester.pumpAndSettle();
    }

    Finder toneToggle() =>
        find.byKey(const ValueKey('viewer-dark-tone-toggle'));
    Finder softTuneBtn() =>
        find.byKey(const ValueKey('viewer-soft-brightness-btn'));
    Finder filteredImages() => find.descendant(
        of: find.byType(SourceViewer), matching: find.byType(ColorFiltered));

    testWidgets('浅色模式、关闭单曲调节或文本模式不渲染护眼切换钮',
        (tester) async {
      final dir = _makePages(1);
      // 浅色模式即使允许单曲调节也不显示。
      await _pumpViewer(
          tester,
          SourceViewer(
              pagePngs: _files(dir, 1), allowToneControl: true));
      expect(toneToggle(), findsNothing);
      expect(filteredImages(), findsNothing, reason: '浅色不套滤镜');

      // 深色 + 全局开关关闭：入口隐藏。
      await pumpDark(
          tester,
          SourceViewer(
              pagePngs: _files(dir, 1), allowToneControl: false));
      expect(toneToggle(), findsNothing);

      // 深色 + 允许，但文本模式：入口也隐藏。
      await pumpDark(
          tester,
          SourceViewer(
              pagePngs: const [],
              gpxSourceText: '<GPIF>text</GPIF>',
              allowToneControl: true));
      expect(toneToggle(), findsNothing);
    });

    testWidgets('深色 + 允许：反色→柔光→原色循环更新 ColorFiltered；柔光条无遮罩可恢复全局',
        (tester) async {
      final dir = _makePages(1);
      var tone = DarkScoreTone.invert;
      var brightness = darkSoftBrightnessDefault;
      var resets = 0;
      late StateSetter setHost;
      await tester.pumpWidget(MaterialApp(
        theme: GuitarBarTheme.dark(),
        home: Scaffold(
          body: StatefulBuilder(builder: (ctx, setState) {
            setHost = setState;
            return SourceViewer(
              pagePngs: _files(dir, 1),
              darkTone: tone,
              darkSoftBrightness: brightness,
              allowToneControl: true,
              onDarkToneChanged: (t) => setHost(() => tone = t),
              onDarkSoftBrightnessChanged: (v) =>
                  setHost(() => brightness = v),
              onResetDarkTone: () => setHost(() {
                resets++;
                tone = DarkScoreTone.invert;
                brightness = darkSoftBrightnessDefault;
              }),
            );
          }),
        ),
      ));
      await tester.pumpAndSettle();

      expect(toneToggle(), findsOneWidget);
      expect(find.text('反色'), findsOneWidget);
      expect(softTuneBtn(), findsNothing);
      expect(filteredImages(), findsOneWidget);
      expect(tester.widget<ColorFiltered>(filteredImages()).colorFilter,
          ColorFilter.matrix(darkInvertColorMatrix));

      // 反色 → 柔光：滤镜切到柔光暗纸，出现亮度微调入口。
      await tester.tap(toneToggle());
      await tester.pumpAndSettle();
      expect(tone, DarkScoreTone.soft);
      expect(find.text('柔光'), findsOneWidget);
      expect(softTuneBtn(), findsOneWidget);
      expect(tester.widget<ColorFiltered>(filteredImages()).colorFilter,
          ColorFilter.matrix(darkSoftPaperColorMatrix(0.68)));

      // 展开柔光条：无全局遮罩，拖滑条实时更新滤镜亮度。
      final barriersBefore = find.byType(ModalBarrier).evaluate().length;
      await tester.tap(softTuneBtn());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('viewer-tone-reset')), findsOneWidget);
      expect(find.byType(ModalBarrier).evaluate().length, barriersBefore,
          reason: '浮动条不新增全局遮罩');
      expect(find.byKey(const ValueKey('viewer-soft-brightness-slider')),
          findsOneWidget);
      await tester.drag(
          find.byKey(const ValueKey('viewer-soft-brightness-slider')),
          const Offset(-50, 0));
      await tester.pumpAndSettle();
      expect(brightness, lessThan(darkSoftBrightnessDefault));
      expect(tester.widget<ColorFiltered>(filteredImages()).colorFilter,
          ColorFilter.matrix(darkSoftPaperColorMatrix(brightness)));

      // 恢复全局：回调触发并收起浮动条。
      await tester.tap(find.byKey(const ValueKey('viewer-tone-reset')));
      await tester.pumpAndSettle();
      expect(resets, 1);
      expect(find.byKey(const ValueKey('viewer-tone-reset')), findsNothing);
      expect(tone, DarkScoreTone.invert);
      expect(tester.widget<ColorFiltered>(filteredImages()).colorFilter,
          ColorFilter.matrix(darkInvertColorMatrix));

      // 柔光 → 原色：不套滤镜，亮度按钮隐藏。
      await tester.tap(toneToggle());
      await tester.pumpAndSettle();
      expect(softTuneBtn(), findsOneWidget);
      await tester.tap(toneToggle());
      await tester.pumpAndSettle();
      expect(tone, DarkScoreTone.raw);
      expect(find.text('原色'), findsOneWidget);
      expect(softTuneBtn(), findsNothing);
      expect(filteredImages(), findsNothing);

      // 原色 → 反色（循环回到起点）。
      await tester.tap(toneToggle());
      await tester.pumpAndSettle();
      expect(tone, DarkScoreTone.invert);
      expect(find.text('反色'), findsOneWidget);
    });

    testWidgets('点击谱面收起柔光亮度浮动条', (tester) async {
      final dir = _makePages(1);
      var tone = DarkScoreTone.soft;
      var brightness = darkSoftBrightnessDefault;
      await tester.pumpWidget(MaterialApp(
        theme: GuitarBarTheme.dark(),
        home: Scaffold(
          body: StatefulBuilder(builder: (ctx, setState) {
            return SourceViewer(
              pagePngs: _files(dir, 1),
              darkTone: tone,
              darkSoftBrightness: brightness,
              allowToneControl: true,
              onDarkToneChanged: (t) => setState(() => tone = t),
              onDarkSoftBrightnessChanged: (v) =>
                  setState(() => brightness = v),
            );
          }),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(softTuneBtn());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('viewer-tone-reset')), findsOneWidget);
      await tester.tapAt(tester.getCenter(find.byType(SourceViewer)));
      await tester.pump();
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('viewer-tone-reset')), findsNothing);
    });
  });
}
