import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/toolbox/chord_page.dart';
import 'package:guitarbar/ui/toolbox/chord_voicing_card.dart' show chordBarreSpan;
import 'package:provider/provider.dart';

import 'font_setup.dart';

void main() {
  Future<void> pumpPage(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final tuning = TuningState(db);
    // 预设加载完成再挂页面（对齐 chord_browse_test 的先例）。
    await tuning.load();
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TuningState>.value(value: tuning),
      ],
      child: MaterialApp(
          theme: GuitarBarTheme.light(), home: const ChordPage()),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('三种模式可切换（输入/浏览/反查）', (tester) async {
    await pumpPage(tester, const Size(800, 600));
    // 反查：交互小指板出现。
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('reverse-board')), findsOneWidget);
    // 输入：输入框出现。
    await tester.tap(find.text('输入'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    // 浏览：级联下拉出现。
    await tester.tap(find.text('浏览'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('chord-cat')), findsOneWidget);
  });

  testWidgets('反查：点出 x32010 实时列出 C（精确匹配）', (tester) async {
    await pumpPage(tester, const Size(800, 600));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    // x32010：5 弦 3 品、4 弦 2 品、3 弦空、2 弦 1 品、1 弦空（低音弦不弹）。
    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.tap(find.byKey(const Key('rev-f2-2')));
    await tester.tap(find.byKey(const Key('rev-open-3')));
    await tester.tap(find.byKey(const Key('rev-f4-1')));
    await tester.tap(find.byKey(const Key('rev-open-5')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：x32010'), findsOneWidget);
    expect(find.text('C'), findsWidgets);
    expect(find.textContaining('精确匹配'), findsWidgets);
  });

  testWidgets('反查：再点一次取消按弦，回到空态', (tester) async {
    await pumpPage(tester, const Size(800, 600));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：x3xxxx'), findsOneWidget);
    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.pumpAndSettle();
    expect(find.textContaining('点选弦品'), findsOneWidget);
  });

  test('横按连杆：Bm x24432 跨越弦连到 1 弦，F 133211 全跨', () {
    // Bm：最低按指品位 2 出现在 5 弦（索引 1）与 1 弦（索引 5），
    // 两根不相邻也连杆，中间 4、4、3 品照常画点。
    final bm = chordBarreSpan([null, 2, 4, 4, 3, 2], 2);
    expect(bm, isNotNull);
    expect(bm!.$1, 1); // 起于 5 弦
    expect(bm.$2, 5); // 跨到 1 弦
    // F：最低品位 1 出现在 3 根弦（索引 0、4、5）→ 从 6 弦全跨到 1 弦。
    final f = chordBarreSpan([1, 3, 3, 2, 1, 1], 1);
    expect(f, isNotNull);
    expect(f!.$1, 0);
    expect(f.$2, 5);
    // 最低品位只有一根弦（C x32010）→ 不构成横按。
    expect(chordBarreSpan([null, 3, 2, 0, 1, 0], 1), isNull);
    // 中间夹空弦（x2x0x2）：杆会压住空弦 → 不画连杆，只画两个圆点；
    // 中间夹不弹的弦不影响（x2xx2 的 5–3 弦仍连杆）。
    expect(chordBarreSpan([null, 2, null, 0, null, 2], 2), isNull);
    expect(chordBarreSpan([null, 2, null, null, null, 2], 2), (1, 5));
  });

  testWidgets('宽屏 900 指法卡多列（2–3 列）', (tester) async {
    await pumpPage(tester, const Size(900, 1400));
    await tester.tap(find.byKey(const Key('chord-root')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('根音 F').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(Card), findsWidgets);
    // 852 可用宽 / 420 列宽上限 → 3 列：单卡宽落在 200–450 之间即多列。
    final w = tester.getSize(find.byType(Card).first).width;
    expect(w, lessThan(450));
    expect(w, greaterThan(200));
  });

  testWidgets('窄屏 360 单列且无溢出', (tester) async {
    await pumpPage(tester, const Size(360, 740));
    await tester.tap(find.byKey(const Key('chord-root')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('根音 F').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 312 可用宽 < 420 上限 → 单列：卡宽即整幅。
    expect(tester.getSize(find.byType(Card).first).width, greaterThan(300));
  });

  testWidgets('窄屏 360 反查模式无溢出', (tester) async {
    await pumpPage(tester, const Size(360, 740));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('当前按法：x3xxxx'), findsOneWidget);
  });

  testWidgets('反查：高把位 799777 实时匹配出 Bm（精确）', (tester) async {
    await pumpPage(tester, const Size(800, 600));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    // E 型小调指型上移到 7 品：6 弦 7 品 = B，整按 7 9 9 7 7 7 = B D F#。
    for (final (s, f) in [(0, 7), (1, 9), (2, 9), (3, 7), (4, 7), (5, 7)]) {
      await tester.tap(find.byKey(Key('rev-f$s-$f')));
    }
    await tester.pumpAndSettle();
    expect(find.text('当前按法：799777'), findsOneWidget);
    expect(find.text('Bm'), findsOneWidget);
    expect(find.textContaining('精确匹配'), findsWidgets);
  });

  testWidgets('反查：左侧 ×/0 切换（空弦↔不弹，按品点行取消）', (tester) async {
    await pumpPage(tester, const Size(800, 600));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('rev-open-0')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：0xxxxx'), findsOneWidget);
    await tester.tap(find.byKey(const Key('rev-open-0')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：xxxxxx'), findsOneWidget);
    // 已按品的弦：点左侧整行取消为不弹。
    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.tap(find.byKey(const Key('rev-open-1')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：xxxxxx'), findsOneWidget);
  });

  testWidgets('反查：清空随时可用，试听在引擎未就绪时禁用', (tester) async {
    await pumpPage(tester, const Size(800, 600));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    expect(find.text('清空'), findsOneWidget);
    expect(find.text('试听'), findsOneWidget);
    // 清空只是改界面上的选点，不依赖音频：引擎没就绪也能点。
    final clear =
        tester.widget<FilledButton>(find.byKey(const Key('rev-clear')));
    expect(clear.onPressed, isNotNull);
    // 测试环境没有音频设备，引擎初始化失败 → _ready false → 试听禁用。
    expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('rev-play')))
            .onPressed,
        isNull);

    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：x3xxxx'), findsOneWidget);
    await tester.tap(find.byKey(const Key('rev-clear')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：xxxxxx'), findsOneWidget);
  });

  testWidgets('窄屏 360：反查指板横向滚动，左列固定可见', (tester) async {
    await pumpPage(tester, const Size(360, 740));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 指板包在横向滚动容器里（结果区是 ListView，不混淆）。
    final scrolls = find.byType(SingleChildScrollView);
    expect(scrolls, findsOneWidget);
    expect(tester.widget<SingleChildScrollView>(scrolls.first).scrollDirection,
        Axis.horizontal);
    expect(tester.getRect(find.byKey(const Key('rev-open-0'))).right,
        lessThan(360));
    // 横滚后 15 品格进入屏内，左列仍在屏内（不随滚动移出）。
    await tester.drag(find.byKey(const Key('reverse-board')),
        const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(
        tester.getRect(find.byKey(const Key('rev-f5-15'))).left, lessThan(360));
    expect(tester.getRect(find.byKey(const Key('rev-open-0'))).right,
        lessThan(360));
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽屏 1150：反查模式无溢出，可点 12 品', (tester) async {
    await pumpPage(tester, const Size(1150, 780));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    // 宽屏铺满：不出现横向滚动容器。
    expect(find.byType(SingleChildScrollView), findsNothing);
    await tester.tap(find.byKey(const Key('rev-f0-12')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：12xxxxx'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('矮窗口（高 480）：反查指板等比缩小，不溢出，结果区还在、格子仍可点',
      (tester) async {
    // 用真实字体量高度。
    await loadScoreFonts();
    await pumpPage(tester, const Size(900, 480));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '窗口矮时反查面板不应溢出');
    // 指板整块比正常高度矮（等比缩小过），并且都在窗口之内。
    final board = tester.getRect(find.byKey(const Key('reverse-board')));
    expect(board.height, lessThan(240));
    expect(board.bottom, lessThanOrEqualTo(480));
    // 缩小后的格子点得到；结果区仍有能显示一条结果的高度。
    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：x3xxxx'), findsOneWidget);
    expect(tester.getSize(find.byType(ListView)).height,
        greaterThanOrEqualTo(60));
  });

  testWidgets('反查：点结果里的和弦弹出它的指法卡片，点弹窗外面关闭', (tester) async {
    await pumpPage(tester, const Size(900, 740));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.tap(find.byKey(const Key('rev-f2-2')));
    await tester.tap(find.byKey(const Key('rev-open-3')));
    await tester.tap(find.byKey(const Key('rev-f4-1')));
    await tester.tap(find.byKey(const Key('rev-open-5')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('C'));
    await tester.pumpAndSettle();
    // 弹窗里是这个和弦的指法卡片（与浏览页同款），带试听按钮。
    expect(find.textContaining('指法 1'), findsWidgets);
    expect(find.text('同时'), findsWidgets);
    expect(tester.takeException(), isNull, reason: '弹窗不应溢出');
    // 点弹窗外面的空白处关闭。
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.textContaining('指法 1'), findsNothing);
  });

  testWidgets('反查空态：示例胶囊一键填入按法并识别（开放 C / 高把位 G9）', (tester) async {
    await pumpPage(tester, const Size(800, 600));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    expect(find.text('试试：开放 C 和弦'), findsOneWidget);
    expect(find.text('试试：10 品高把位 G9'), findsOneWidget);

    // 点第一枚示例：指板按法 x32010，识别出 C（精确匹配）。
    await tester.tap(find.text('试试：开放 C 和弦'));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：x32010'), findsOneWidget);
    expect(find.text('C'), findsWidgets);
    expect(find.textContaining('精确匹配'), findsWidgets);

    // 清空回空态后点第二枚示例：x 10 9 10 10 10，识别出 G9（精确匹配）。
    await tester.tap(find.byKey(const Key('rev-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('试试：10 品高把位 G9'));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：x109101010'), findsOneWidget);
    expect(find.text('G9'), findsWidgets);
    expect(find.textContaining('精确匹配'), findsWidgets);
  });

  testWidgets('反查结果行显示组成音（如 C · E · G）', (tester) async {
    await pumpPage(tester, const Size(800, 600));
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    // x32010 → C 大三：结果行"类型 · 组成音"。
    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.tap(find.byKey(const Key('rev-f2-2')));
    await tester.tap(find.byKey(const Key('rev-open-3')));
    await tester.tap(find.byKey(const Key('rev-f4-1')));
    await tester.tap(find.byKey(const Key('rev-open-5')));
    await tester.pumpAndSettle();
    expect(find.textContaining('C · E · G'), findsWidgets);
  });
}
