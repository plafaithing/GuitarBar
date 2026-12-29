import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/guitar_audition.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_tuning.dart';
import 'package:guitarbar/core/music/builtin_tunings.dart';
import 'package:guitarbar/core/music/fingering.dart' show ChordVoicing;
import 'package:guitarbar/core/music/tuning.dart' as music;
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/toolbox/chord_page.dart';
import 'package:guitarbar/ui/toolbox/chord_voicing_card.dart'
    show ChordDiagramPainter, ChordVoicingCard, chordBarreSpan;
import 'package:provider/provider.dart';

import 'audition_fake.dart';
import 'font_setup.dart';

void main() {
  Future<void> pumpPage(WidgetTester tester, Size size,
      {GuitarAudition? audition, AppDatabase? db, TuningState? tuning}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final database = db ?? AppDatabase(NativeDatabase.memory());
    if (db == null) addTearDown(database.close);
    final t = tuning ?? TuningState(database);
    // 预设加载完成再挂页面（对齐 chord_browse_test 的先例）。
    if (tuning == null) await t.load();
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: database),
        ChangeNotifierProvider<TuningState>.value(value: t),
      ],
      child: MaterialApp(
          theme: GuitarBarTheme.light(),
          home: ChordPage(audition: audition)),
    ));
    await tester.pumpAndSettle();
  }

  /// 挂一张指法卡（A05：直接验证复用指法卡的单弦/四种试听）。
  Future<GuitarAudition> pumpCard(
      WidgetTester tester, FakeAuditionPlayer fake, ChordVoicing voicing) async {
    tester.view.physicalSize = const Size(800, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final tuning = TuningState(db);
    await tuning.load();
    final audition = fakeAudition(fake);
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TuningState>.value(value: tuning),
      ],
      child: MaterialApp(
        theme: GuitarBarTheme.light(),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 360,
              height: 344,
              child: ChordVoicingCard(
                voicing: voicing,
                index: 0,
                displayName: 'C',
                typeName: '大三',
                rootPc: 0,
                audition: audition,
                source: 'chord',
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    return audition;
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

  testWidgets('反查：清空随时可用，试听走共享试听（引擎失败可重试）', (tester) async {
    final fake = FakeAuditionPlayer()..engineDown = true;
    final audition = fakeAudition(fake);
    await pumpPage(tester, const Size(800, 600), audition: audition);
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    expect(find.text('清空'), findsOneWidget);
    expect(find.text('试听'), findsOneWidget);
    final clear =
        tester.widget<FilledButton>(find.byKey(const Key('rev-clear')));
    expect(clear.onPressed, isNotNull);
    expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('rev-play')))
            .onPressed,
        isNotNull,
        reason: '试听不再因初始化失败永久禁用，点击后报错并可重试');

    await tester.tap(find.byKey(const Key('rev-f1-3')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：x3xxxx'), findsOneWidget);
    // 引擎不可用：安全结束并给出提示。
    await tester.tap(find.byKey(const Key('rev-play')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays, isEmpty);
    expect(find.textContaining('音频输出设备启动失败'), findsOneWidget);
    // 引擎恢复后同一次试听可走真实采样。
    fake.engineDown = false;
    await tester.tap(find.byKey(const Key('rev-play')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays, isNotEmpty);
    expect(fake.plays.every((p) => p.sample.startsWith('ogg:')), isTrue);
    audition.stop('chord');
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(seconds: 3)); // SnackBar 自动收起
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const Key('rev-clear')));
    await tester.pumpAndSettle();
    expect(find.text('当前按法：xxxxxx'), findsOneWidget);
  });

  testWidgets('反查试听：按当前点选下扫，闷弦不发声（A05）', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await pumpPage(tester, const Size(800, 600), audition: audition);
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    // 示例胶囊填入 x32010（6 弦闷弦、3/1 弦空弦、5/4/2 弦按品）。
    await tester.tap(find.text('试试：开放 C 和弦'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('rev-play')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, 5, reason: '闷弦不发声');
    expect([for (final p in fake.plays) p.delay],
        [for (var i = 0; i < 5; i++) Duration(milliseconds: 25 * i)]);
    const midis = [48, 52, 55, 60, 64];
    const strings = [5, 4, 3, 2, 1];
    for (var i = 0; i < 5; i++) {
      expect(soundingMidiOf(fake.plays[i], 440), closeTo(midis[i], 1e-6));
      expect(sampleStringOf(fake.plays[i].sample), strings[i]);
    }
    expect(fake.pcmLoads, 0);
    audition.stop('chord');
    await tester.pump(const Duration(milliseconds: 60));
    expect(tester.takeException(), isNull);
  });

  testWidgets('A01 指法卡 E 和弦空弦：第 6 弦 E2 与曲谱同一份采样', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition =
        await pumpCard(tester, fake, const ChordVoicing([0, 2, 2, 1, 0, 0], 0));
    await tester.tap(find.text('同时'));
    await tester.pump();
    expect(fake.plays.length, 6);
    final first = fake.plays.first;
    expect(first.sample,
        'ogg:${SteelSampleBank.resolve(string: 6, fret: 0, soundingMidi: 40)!.file}');
    expect(first.scale,
        closeTo(sampleSpeedCorrection(sampleFileOf(first.sample)!), 1e-9));
    expect(soundingMidiOf(first, 440), closeTo(40, 1e-6));
    expect(fake.pcmLoads, 0);
    audition.stop('chord');
    await tester.pump(const Duration(milliseconds: 60));
  });

  testWidgets('A05 指法卡：含空弦/按弦/闷弦；齐奏、琶音、下扫、上扫与单弦试听',
      (tester) async {
    final fake = FakeAuditionPlayer();
    // x32010：5 弦 3 品、4 弦 2 品、3 弦空弦、2 弦 1 品、1 弦空弦，6 弦闷弦。
    final audition = await pumpCard(
        tester, fake, const ChordVoicing([null, 3, 2, 0, 1, 0], 0));
    const targetMidis = [48, 52, 55, 60, 64];
    const stringNos = [5, 4, 3, 2, 1];
    Future<void> playMode(String label, List<int> delaysMs) async {
      fake.plays.clear();
      await tester.tap(find.text(label));
      await tester.pump();
      expect(fake.plays.length, 5, reason: '$label 只发有效弦（闷弦静音）');
      expect([for (final p in fake.plays) p.delay],
          [for (final ms in delaysMs) Duration(milliseconds: ms)]);
      expect(fake.pcmLoads, 0, reason: '$label 走真实采样');
      for (var i = 0; i < 5; i++) {
        expect(soundingMidiOf(fake.plays[i], 440),
            closeTo(targetMidis[i], 1e-6), reason: '$label 第 $i 弦音高');
        expect(sampleStringOf(fake.plays[i].sample), stringNos[i],
            reason: '$label 优先本弦采样');
      }
      await tester.pump(const Duration(milliseconds: 60)); // 上一轮淡出停声
    }

    await playMode('同时', [0, 0, 0, 0, 0]);
    await playMode('琶音', [0, 220, 440, 660, 880]);
    await playMode('下扫', [0, 25, 50, 75, 100]);
    await playMode('上扫', [100, 75, 50, 25, 0]);

    // 点指法图上的 5 弦（按 3 品）：单音走本弦采样。
    fake.plays.clear();
    final diagram = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is ChordDiagramPainter);
    final rect = tester.getRect(diagram);
    // 指法图几何：左 30，弦间距 (220-10-30)/5 = 36。
    await tester.tapAt(rect.topLeft + const Offset(30 + 36, 90));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, 1);
    expect(sampleStringOf(fake.plays.single.sample), 5);
    expect(soundingMidiOf(fake.plays.single, 440), closeTo(48, 1e-6));

    // 点闷弦（6 弦）：不发声。
    await tester.tapAt(rect.topLeft + const Offset(30, 90));
    await tester.pump();
    expect(fake.plays.length, 1, reason: '闷弦静音');

    // 点 3 弦空弦：发空弦音（55）。
    await tester.tapAt(rect.topLeft + const Offset(30 + 36 * 3, 90));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, 2);
    expect(sampleStringOf(fake.plays.last.sample), 3);
    expect(soundingMidiOf(fake.plays.last, 440), closeTo(55, 1e-6));

    audition.stop('chord');
    await tester.pump(const Duration(milliseconds: 60));
    expect(tester.takeException(), isNull);
  });

  testWidgets('A08 加载中退出页面：迟到请求不发声；再次进入可正常试听', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await pumpPage(tester, const Size(800, 600), audition: audition);
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('试试：开放 C 和弦'));
    await tester.pumpAndSettle();
    // 第一个发声弦（5 弦 3 品 = 48）的采样卡在装载闸门（反查试听是下扫，
    // 用下拨采样层）。
    final firstFile = SteelSampleBank.resolve(
        string: 5, fret: 0, soundingMidi: 48, downstroke: true)!.file;
    fake.gates[firstFile] = Completer<void>();
    await tester.tap(find.byKey(const Key('rev-play')));
    await tester.pump();
    expect(fake.plays, isEmpty, reason: '还在装载');
    // 加载中退出页面：撤销请求。
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    fake.gates.remove(firstFile)!.complete();
    await tester.pump();
    await tester.pump();
    expect(fake.plays, isEmpty, reason: '已退出页面的迟到请求不发声');

    // 再次进入同一试听实例：采样已缓存，可正常试听。
    await pumpPage(tester, const Size(800, 600), audition: audition);
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('试试：开放 C 和弦'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('rev-play')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, 5);
    audition.stop('chord');
    await tester.pump(const Duration(milliseconds: 60));
    expect(tester.takeException(), isNull);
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

  testWidgets('反查：点结果里的和弦弹出它的指法卡片，点弹窗外面关闭并停止试听',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await pumpPage(tester, const Size(900, 740), audition: audition);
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
    // 弹窗内试听走共享试听（独立来源 id）。
    await tester.tap(find.text('同时').first);
    await tester.pump();
    await tester.pump();
    expect(fake.plays, isNotEmpty);
    expect(fake.plays.every((p) => p.sample.startsWith('ogg:')), isTrue);
    final played = fake.plays.length;
    // 点弹窗外面的空白处关闭：本弹窗声音停止。
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.textContaining('指法 1'), findsNothing);
    await tester.pump(const Duration(milliseconds: 60));
    expect(fake.stopped.length, played, reason: '关闭弹窗停止本弹窗声音');
    expect(tester.takeException(), isNull);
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

  testWidgets('首次打开浏览即展示 C 大三和弦指法；记住选择，再次打开恢复', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpPage(tester, const Size(900, 1400), db: db);
    // 不用先选根音：默认 C 大三的指法卡直接出来。
    expect(find.byType(ChordVoicingCard), findsWidgets);
    expect(find.textContaining('C  大三'), findsWidgets);
    // 换到根音 F → 记住选择。
    await tester.tap(find.byKey(const Key('chord-root')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('根音 F').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('F  大三'), findsWidgets);
    final row = await (db.select(db.settings)
          ..where((t) => t.key.equals('chordBrowse')))
        .getSingle();
    expect(row.value, '三和弦||5');

    // 模拟重新进入页面：同一个库，恢复上次选的 F。
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpPage(tester, const Size(900, 1400), db: db);
    await tester.pumpAndSettle();
    expect(find.byType(ChordVoicingCard), findsWidgets);
    expect(find.textContaining('F  大三'), findsWidgets);
    expect(find.textContaining('C  大三'), findsNothing,
        reason: '记住的是上次选的根音 F');
  });

  testWidgets('切换调弦后浏览结果同步重算', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final tuning = TuningState(db);
    await tuning.load();
    await pumpPage(tester, const Size(900, 1400), db: db, tuning: tuning);
    expect(find.byType(ChordVoicingCard), findsWidgets);
    await tuning.select(builtinTunings.firstWhere((t) => t.name == 'Open D'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(ChordVoicingCard), findsWidgets,
        reason: '换调弦后按新调弦重算指法');
  });

  // ---- RC02：调弦变化按逐弦音高判断（同 ID 改音 / 只改名 / 换预设）----

  const raised = ['F2', 'A#2', 'D#3', 'G#3', 'C4', 'F4']; // 标准调弦升半音

  /// 一张指法卡在当前调弦下各弦的音级。
  Set<int> pitchClassesOf(ChordVoicingCard card, TuningState t) => {
        for (var i = 0; i < 6; i++)
          if (card.voicing.frets[i] != null)
            (t.current.strings[i].midi + card.voicing.frets[i]!) % 12
      };

  ChordVoicingCard firstCard(WidgetTester tester) => tester
      .widget<ChordVoicingCard>(find.byType(ChordVoicingCard).first);

  /// 自定义标准调弦 'one' 并选中，挂页面。
  Future<(AppDatabase, TuningState, music.TuningPreset)> pumpCustom(
      WidgetTester tester, FakeAuditionPlayer fake) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final tuning = TuningState(db);
    await tuning.load();
    final p = await tuning
        .addCustom('one', ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']);
    await tuning.select(p);
    await pumpPage(tester, const Size(1150, 900),
        db: db, tuning: tuning, audition: fakeAudition(fake));
    return (db, tuning, p);
  }

  testWidgets('RC02 浏览：同 ID 改音高 → 停旧试听并重算；只改名不动浏览位置',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final (_, tuning, p) = await pumpCustom(tester, fake);
    final before = firstCard(tester);
    expect(pitchClassesOf(before, tuning), {0, 4, 7});
    await tester.tap(find.text('同时').first);
    await tester.pump();
    await tester.pump();
    expect(fake.plays, isNotEmpty);

    // 同一 ID 下六弦全部升半音：旧试听停掉，指法按新调弦重算。
    await tuning.updateCustom(p, name: 'one', notes: raised);
    await tester.pumpAndSettle();
    expect(fake.stopped, isNotEmpty, reason: '旧试听被停掉');
    final changed = firstCard(tester);
    expect(identical(changed, before), isFalse, reason: '按新调弦重算');
    expect(pitchClassesOf(changed, tuning), {0, 4, 7},
        reason: 'C 大三在新调弦下只含 0、4、7');

    // 新试听事件的 MIDI 逐弦核对。
    fake.plays.clear();
    await tester.tap(find.text('同时').first);
    await tester.pump();
    await tester.pump();
    final expected = {
      for (var i = 0; i < 6; i++)
        if (changed.voicing.frets[i] != null)
          tuning.current.strings[i].midi + changed.voicing.frets[i]!
    };
    final sounded = {
      for (final pl in fake.plays)
        if (sampleFileOf(pl.sample) != null)
          soundingMidiOf(pl, 440).round()
    };
    expect(sounded, expected);
    expect({for (final m in sounded) m % 12}, {0, 4, 7});

    // 只改名：不重算，浏览位置不动。
    await tuning.updateCustom(tuning.current, name: 'renamed');
    await tester.pumpAndSettle();
    expect(identical(firstCard(tester).voicing, changed.voicing), isTrue);
    expect(find.text('renamed'), findsOneWidget);

    // 换预设：重算。
    await tuning.select(builtinTunings.firstWhere((t) => t.name == 'Open D'));
    await tester.pumpAndSettle();
    expect(pitchClassesOf(firstCard(tester), tuning), {0, 4, 7});
    expect(tester.takeException(), isNull);
  });

  testWidgets('RC02 输入：同 ID 改音高重算、只改名不重算、换预设重算', (tester) async {
    final fake = FakeAuditionPlayer();
    final (_, tuning, p) = await pumpCustom(tester, fake);
    await tester.tap(find.text('输入'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'C');
    await tester.tap(find.text('查询'));
    await tester.pumpAndSettle();
    expect(find.byType(ChordVoicingCard), findsWidgets);
    final before = firstCard(tester);
    expect(pitchClassesOf(before, tuning), {0, 4, 7});

    await tuning.updateCustom(p, name: 'one', notes: raised);
    await tester.pumpAndSettle();
    final changed = firstCard(tester);
    expect(identical(changed, before), isFalse);
    expect(pitchClassesOf(changed, tuning), {0, 4, 7});

    await tuning.updateCustom(tuning.current, name: 'renamed');
    await tester.pumpAndSettle();
    expect(identical(firstCard(tester).voicing, changed.voicing), isTrue);

    await tuning.select(builtinTunings.firstWhere((t) => t.name == 'Open D'));
    await tester.pumpAndSettle();
    expect(pitchClassesOf(firstCard(tester), tuning), {0, 4, 7});
    expect(tester.takeException(), isNull);
  });

  testWidgets('RC02 反查：同 ID 改音高后按新调弦重算并停旧试听；只改名不变',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final (_, tuning, p) = await pumpCustom(tester, fake);
    await tester.tap(find.text('反查'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('试试：开放 C 和弦'));
    await tester.pumpAndSettle();
    expect(find.text('C'), findsWidgets);
    await tester.tap(find.byKey(const Key('rev-play')));
    await tester.pump();
    await tester.pump();
    expect(fake.plays, isNotEmpty);

    // 同一按法 x32010 在升半音的调弦下是升 C。
    await tuning.updateCustom(p, name: 'one', notes: raised);
    await tester.pumpAndSettle();
    expect(fake.stopped, isNotEmpty, reason: '旧试听被停掉');
    expect(find.text('当前按法：x32010'), findsOneWidget);
    expect(find.text('C#'), findsOneWidget);
    expect(find.text('C'), findsNothing);

    await tuning.updateCustom(tuning.current, name: 'renamed');
    await tester.pumpAndSettle();
    expect(find.text('C#'), findsOneWidget, reason: '只改名不重置');
    expect(tester.takeException(), isNull);
  });

  testWidgets('RC02 输入：结果为空时换调弦也重算；生成不出时清空旧卡片',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final tuning = TuningState(db);
    await tuning.load();
    // 六弦同音：生成不出 C 大三（所需跨度超过 3 品）。
    final p = await tuning
        .addCustom('allE', ['E2', 'E2', 'E2', 'E2', 'E2', 'E2']);
    await tuning.select(p);
    await pumpPage(tester, const Size(1150, 900), db: db, tuning: tuning);
    await tester.tap(find.text('输入'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'C');
    await tester.tap(find.text('查询'));
    await tester.pumpAndSettle();
    expect(find.byType(ChordVoicingCard), findsNothing);

    // 切回标准调弦：按上次查询重算，指法出现。
    await tuning.select(builtinTunings.first);
    await tester.pumpAndSettle();
    expect(find.byType(ChordVoicingCard), findsWidgets);
    expect(pitchClassesOf(firstCard(tester), tuning), {0, 4, 7});

    // 再切回生成不出的调弦：旧卡片清空。
    await tuning.select(p);
    await tester.pumpAndSettle();
    expect(find.byType(ChordVoicingCard), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
