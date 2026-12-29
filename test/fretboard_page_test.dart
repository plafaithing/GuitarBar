// 指板音阶页测试（规格 2.5 / 第四部分 4.1 第 4 条页面项）：
// 窄屏不溢出、把位筛选生效与淡化、点击亮环出现与消失；
// 清单 1.2：上行试听遵循把位范围、同音唯一走法格、可取消步进调度
// （停止 / 离页 / 切把位均干净止音）；
// 清单第三轮 2.1/2.2/2.3：双栏卡片布局、顺阶和弦胶囊点选联动、
// 试听三档、音符胶囊点听脉冲。
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/guitar_audition.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_tuning.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/toolbox/chord_voicing_card.dart' show chordVoicings;
import 'package:guitarbar/ui/toolbox/fretboard_page.dart';
import 'package:guitarbar/ui/toolbox/neck_colors.dart';
import 'package:provider/provider.dart';

import 'audition_fake.dart';

Future<void> _pumpPage(WidgetTester tester, Size size,
    {bool dark = false, GuitarAudition? audition}) async {
  await tester.binding.setSurfaceSize(size);
  final db = AppDatabase(NativeDatabase.memory());
  await tester.pumpWidget(MultiProvider(
    providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
    ],
    child: MaterialApp(
      theme: dark ? GuitarBarTheme.dark() : GuitarBarTheme.light(),
      home: FretboardPage(audition: audition),
    ),
  ));
  await tester.pumpAndSettle();
}

FretboardPainter _painter(WidgetTester tester) => tester
    .widget<CustomPaint>(find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is FretboardPainter))
    .painter as FretboardPainter;

/// 点击指板上的某个（tuning 弦索引, 品）。
Future<void> _tapCell(WidgetTester tester, int s, int f) async {
  final paint = find.byWidgetPredicate(
      (w) => w is CustomPaint && w.painter is FretboardPainter);
  final rect = tester.getRect(paint);
  final p = _painter(tester);
  await tester.tapAt(rect.topLeft +
      Offset(
          FretboardPainter.cellX(f, p.frets, p.width, startFret: p.startFret),
          FretboardPainter.stringY(5 - s, p.height)));
}

/// 等一段尾部收尾（停声淡出 40ms + 余振 1400ms 等）。
Future<void> _settleAudio(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 60));
}

void main() {
  testWidgets('宽 360 窄屏控件折行不溢出', (tester) async {
    await _pumpPage(tester, const Size(360, 700));
    expect(tester.takeException(), isNull);
    expect(find.byType(FretboardPage), findsOneWidget);
  });

  testWidgets('控件区：调弦预设在第一行，其余控件在第二行', (tester) async {
    await _pumpPage(tester, const Size(1150, 800));
    final tune = tester.getRect(find.widgetWithIcon(IconButton, Icons.tune));
    final play = tester.getRect(find.byTooltip('音阶上行试听'));
    final speed = tester.getRect(find.text('中'));
    // 调弦入口在最上面一行，靠左；试听按钮和速度切换都在它下面一行。
    expect(tune.left, 24);
    expect(play.top, greaterThanOrEqualTo(tune.bottom));
    expect(speed.top, greaterThanOrEqualTo(tune.bottom));
    expect(play.top, lessThan(tune.bottom + 20), reason: '两行之间不留大空隙');
  });

  testWidgets('把位筛选：选中中把位后范围外音淡化', (tester) async {
    await _pumpPage(tester, const Size(900, 1400), dark: true);
    // 打开把位下拉并选中"中把位 4–8"。
    await tester.tap(find.text('全部 0–15'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('中把位 4–8').last);
    await tester.pumpAndSettle();

    final painter = _painter(tester);
    expect(painter.posLo, 4);
    expect(painter.posHi, 8);

    // 淡化口径（2026-12 第二轮）：把位外的徽章改用不透明的灰调——底、
    // 描边、字都不带透明度，并且与把位内的颜色不同。
    final ctx = tester.element(find.byType(FretboardPage));
    final palette = ctx.palette;
    final neck = NeckColors(palette);
    final (inBg, _, _) =
        FretboardPainter.badgeColors(neck, isRoot: false, inRange: true);
    final (outBg, outBorder, outInk) =
        FretboardPainter.badgeColors(neck, isRoot: false, inRange: false);
    expect([outBg.a, outBorder.a, outInk.a], [1, 1, 1]);
    expect(outBg, isNot(inBg));
    // 根音底色走 palette.dataHue。
    expect(FretboardPainter.badgeColors(neck, isRoot: true, inRange: true).$1,
        palette.dataHue);
  });

  test('点击命中与圆徽章同心：整格算这一品，琴枕左侧算空弦', () {
    const frets = 15, width = 900.0, height = 186.0;
    (int, int)? hit(double dx) =>
        FretboardPainter.hitCell(Offset(dx, 100), frets, width, height);
    // 第 5 品格是 [fretX(4), fretX(5)]：格内靠左、靠右都算第 5 品。
    final x4 = FretboardPainter.fretX(4, frets, width);
    final x5 = FretboardPainter.fretX(5, frets, width);
    expect(hit(x4 + 1)?.$2, 5);
    expect(hit(x5 - 1)?.$2, 5);
    // 徽章和品号落在品格正中。
    expect(FretboardPainter.cellX(5, frets, width), closeTo((x4 + x5) / 2, 1e-9));
    // 琴枕左侧 = 空弦（0 品）；指板右端之外 = 没点中。
    expect(hit(FretboardPainter.fretX(0, frets, width) - 17)?.$2, 0);
    expect(hit(FretboardPainter.fretX(frets, frets, width) + 1), isNull);
  });

  testWidgets('点击品位出现亮环并在 350ms 后消失', (tester) async {
    await _pumpPage(tester, const Size(900, 1400), dark: true);
    final fretPaint = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is FretboardPainter);
    expect(_painter(tester).ringCell, isNull);

    // 点击指板中心（hitCell 反查与 painter 同款几何）。
    await tester.tap(fretPaint);
    await tester.pump(const Duration(milliseconds: 60));
    expect(_painter(tester).ringCell, isNotNull);

    // 350ms 动画播完：状态监听清空亮环。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(_painter(tester).ringCell, isNull);
  });

  test('上行走法：同音取品位小者；品位相同取更细弦；把位外不取', () {
    List<List<int?>> gridOf(Map<int, Map<int, int>> cells) => [
          for (var s = 0; s < 6; s++)
            [for (var f = 0; f <= 12; f++) cells[s]?[f]]
        ];
    final grid = gridOf({
      0: {8: 60},
      1: {3: 60, 8: 72},
      2: {8: 72},
    });
    // midi 60 双格：(0,8) 与 (1,3) → 品位小者 (1,3)；midi 72 同品位双格
    //：(1,8) 与 (2,8) → 更细弦 (2,8)。按 midi 从低到高排。
    expect(scaleWalkCells(grid, 0, 12), [(1, 3), (2, 8)]);
    // 8 品出界 → 只剩 3 品那格；全出界 → 空走法。
    expect(scaleWalkCells(grid, 0, 6), [(1, 3)]);
    expect(scaleWalkCells(grid, 9, 12), isEmpty);
  });

  testWidgets('开放把位试听：只播 0–4 品、同音只亮唯一格（C 大调 B3 选 B 弦空弦）',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(900, 1400), audition: audition);
    // 选"开放把位 0–4"（根音 C、大调、标准调弦均为页面默认）。
    await tester.tap(find.text('全部 0–15'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开放把位 0–4').last);
    await tester.pumpAndSettle();

    final expected = scaleWalkCells(_painter(tester).grid, 0, 4);
    // 数据锚点：C 大调标准调弦开放把位 17 个音；B3(59) 在 (3,4) 与 (4,0)
    // 双格出现 → 品位小者优先，唯一走法格 = 2 弦（B 弦）空弦 (4,0)。
    expect(expected.length, 17);
    expect(expected, contains((4, 0)));
    expect(expected, isNot(contains((3, 4))));
    // 只含 0–4 品的格，按音高从低到高。
    expect(expected.every((c) => c.$2 <= 4), isTrue);
    final midis = [for (final (s, f) in expected) _painter(tester).grid[s][f]!];
    expect(midis, orderedEquals([...midis]..sort()));

    // 启动试听：一次排好整段采样序列，380ms 一步，首音起播即高亮首格。
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    expect(find.byTooltip('停止试听'), findsOneWidget);
    expect(fake.plays.length, expected.length, reason: '整段音阶一次调度');
    expect(fake.pcmLoads, 0, reason: '正常资源下全走真实采样');
    for (var i = 0; i < expected.length; i++) {
      final p = fake.plays[i];
      expect(p.delay, Duration(milliseconds: 380 * i), reason: '第 $i 音间隔');
      expect(soundingMidiOf(p, 440), closeTo(midis[i], 1e-6),
          reason: '第 $i 音音高');
      expect(sampleStringOf(p.sample), 6 - expected[i].$1,
          reason: '第 $i 音弦号');
    }
    expect(_painter(tester).scaleHiCell, expected[0]);
    for (var i = 1; i < expected.length; i++) {
      await tester.pump(const Duration(milliseconds: 380));
      expect(_painter(tester).scaleHiCell, expected[i], reason: '第 $i 步高亮格');
    }

    // 走完留余振后自动收尾：清高亮、按钮复位、声部全停。
    await tester.pump(const Duration(milliseconds: 1400));
    await _settleAudio(tester);
    expect(_painter(tester).scaleHiCell, isNull);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);
    expect(fake.stopped.length, expected.length);
    expect(tester.takeException(), isNull);
  });

  testWidgets('试听中点停止：未起播音符一并撤销，无新声、高亮清掉', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(900, 1400), audition: audition);
    final expected = scaleWalkCells(_painter(tester).grid, 0, 15);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, expected.length);
    await tester.pump(const Duration(milliseconds: 800)); // 已走到第 3 步
    expect(_painter(tester).scaleHiCell, expected[2]);

    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    await _settleAudio(tester);
    // 本轮声部（含尚未起播的调度音）全部停掉。
    expect(fake.stopped.length, expected.length);
    expect(_painter(tester).scaleHiCell, isNull);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);
    expect(audition.isSounding, isFalse);

    // 定时器已取消：再走 2.5s 不再有新声音、无异常。
    await tester.pump(const Duration(milliseconds: 2500));
    expect(fake.plays.length, expected.length);
    expect(tester.takeException(), isNull);
  });

  testWidgets('试听中销毁页面：干净止音不抛异常、无残留定时器', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(900, 1400), audition: audition);
    final expected = scaleWalkCells(_painter(tester).grid, 0, 15);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, expected.length);

    // 卸载页面 → dispose：立即停播。残留定时器会让测试结尾的
    // "A Timer is still pending" 检查失败。
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(milliseconds: 60)); // 微任务：淡出后停声
    expect(fake.stopped.length, expected.length);
    // 再走 3s：无新声、无异常（有活定时器时步进会打上已卸载的 State）。
    await tester.pump(const Duration(milliseconds: 3000));
    expect(fake.plays.length, expected.length);
    expect(tester.takeException(), isNull);
  });

  testWidgets('试听中切换把位范围：立即停止', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(900, 1400), audition: audition);
    final expected = scaleWalkCells(_painter(tester).grid, 0, 15);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, expected.length);
    // 试听进行中不能用 pumpAndSettle（步进定时器每 380ms 调度新帧，
    // 永不收敛），全程用固定 pump。
    await tester.tap(find.text('全部 0–15'));
    await tester.pump(const Duration(milliseconds: 350)); // 下拉菜单开
    await tester.tap(find.text('中把位 4–8').last);
    await tester.pump();
    await tester.pump();
    await _settleAudio(tester);
    expect(_painter(tester).posLo, 4);
    expect(fake.stopped.length, expected.length); // 本轮声部全停
    expect(_painter(tester).scaleHiCell, isNull);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2500));
    expect(fake.plays.length, expected.length); // 无残留声音
    expect(tester.takeException(), isNull);
  });

  testWidgets('装载途中停止后立刻重新开始：第 2 轮不受第 1 轮影响', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(900, 1400), audition: audition);
    final expected = scaleWalkCells(_painter(tester).grid, 0, 15);
    final firstCell = expected.first;
    final firstMidi = _painter(tester).grid[firstCell.$1][firstCell.$2]!;
    final firstFile = SteelSampleBank.resolve(
        string: 6 - firstCell.$1, fret: 0, soundingMidi: firstMidi)!.file;
    // 第 1 轮卡在首音的采样装载闸门上。
    fake.gates[firstFile] = Completer<void>();
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    expect(fake.plays, isEmpty, reason: '第 1 轮还在闸门等待');

    // 停止第 1 轮 → 立刻开第 2 轮 → 放行装载（此时新一轮已在跑）。
    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    fake.gates.remove(firstFile)!.complete();
    await tester.pump();
    await tester.pump();

    // 第 1 轮装载完成后只能静默退场：不得把第 2 轮按钮打回"开始试听"。
    expect(find.byTooltip('停止试听'), findsOneWidget, reason: '第 2 轮进行中');
    expect(_painter(tester).scaleHiCell, isNotNull);
    expect(fake.plays.length, expected.length, reason: '只有第 2 轮发声');

    // 第 2 轮正常停止，无残留定时器。
    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    await _settleAudio(tester);
    expect(fake.stopped.length, expected.length);
    expect(_painter(tester).scaleHiCell, isNull);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('采样解码失败：音阶整组降级合成并正常播放', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(900, 1400), audition: audition);
    final expected = scaleWalkCells(_painter(tester).grid, 0, 15);
    final firstCell = expected.first;
    final firstMidi = _painter(tester).grid[firstCell.$1][firstCell.$2]!;
    final firstFile = SteelSampleBank.resolve(
        string: 6 - firstCell.$1, fret: 0, soundingMidi: firstMidi)!.file;
    fake.failFiles.add(firstFile);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    expect(fake.pcmLoads, expected.length, reason: '整组降级合成');
    expect(fake.plays.length, expected.length);
    expect(fake.plays.every((p) => p.sample.startsWith('pcm:')), isTrue,
        reason: '不混用两套音源');
    expect([for (final p in fake.plays) p.delay],
        [for (var i = 0; i < expected.length; i++) Duration(milliseconds: 380 * i)]);
    // 停止收尾；合成音源 1.5s 后由试听释放。
    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    await _settleAudio(tester);
    expect(fake.stopped.length, expected.length);
    await tester.pump(const Duration(milliseconds: 1600));
    expect(fake.disposed.length, expected.length);
    expect(tester.takeException(), isNull);
  });

  testWidgets('引擎不可用：安全结束并提示，恢复后可重新试听', (tester) async {
    final fake = FakeAuditionPlayer()..engineDown = true;
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(900, 1400), audition: audition);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    expect(fake.plays, isEmpty);
    expect(find.textContaining('音频输出设备启动失败'), findsOneWidget);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget, reason: '失败后按钮复位');
    expect(_painter(tester).scaleHiCell, isNull);
    // 恢复资源后可重新用真实采样。
    fake.engineDown = false;
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    final expected = scaleWalkCells(_painter(tester).grid, 0, 15);
    expect(fake.plays.length, expected.length);
    expect(fake.plays.every((p) => p.sample.startsWith('ogg:')), isTrue);
    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    await _settleAudio(tester);
    await tester.pump(const Duration(seconds: 3)); // SnackBar 自动收起
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽 1150：两张卡片左右 1:1 并排等高', (tester) async {
    await _pumpPage(tester, const Size(1150, 800));
    expect(tester.takeException(), isNull);
    final left = tester.getRect(find.byKey(const ValueKey('scale-card')));
    final right = tester.getRect(find.byKey(const ValueKey('chord-card')));
    expect(left.right <= right.left, isTrue, reason: '左卡在右卡左侧');
    expect(left.top, right.top, reason: '两卡同顶');
    expect(left.bottom, right.bottom, reason: '两卡等高（stretch）');
  });

  testWidgets('744×1133 平板竖屏：卡片上下堆叠且无溢出', (tester) async {
    await _pumpPage(tester, const Size(744, 1133));
    expect(tester.takeException(), isNull);
    final top = tester.getRect(find.byKey(const ValueKey('scale-card')));
    final bottom = tester.getRect(find.byKey(const ValueKey('chord-card')));
    expect(bottom.top >= top.bottom, isTrue, reason: '右卡在左卡下方');
  });

  testWidgets('顺阶和弦胶囊：点选发声联动指板，再点取消，换根音清除', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(1150, 800), audition: audition);
    // C 大调默认：点 IV F。
    await tester.tap(find.text('IV'));
    await tester.pump();
    await tester.pump();
    final voicing = chordVoicings(
        tester.element(find.byType(FretboardPage)).read<TuningState>().current.strings,
        5,
        '');
    final frets = voicing.first.frets;
    final sounding = <int>[
      for (var i = 0; i < 6; i++)
        if (frets[i] != null)
          tester
                  .element(find.byType(FretboardPage))
                  .read<TuningState>()
                  .current
                  .strings[i]
                  .midi +
              frets[i]!
    ];
    expect(fake.plays.length, sounding.length, reason: '扫弦发一组音');
    expect(fake.pcmLoads, 0, reason: '走真实采样');
    expect([for (final p in fake.plays) p.delay],
        [for (var i = 0; i < sounding.length; i++) Duration(milliseconds: 25 * i)]);
    for (var i = 0; i < sounding.length; i++) {
      expect(soundingMidiOf(fake.plays[i], 440), closeTo(sounding[i], 1e-6));
    }
    expect(_painter(tester).chordTones, {5, 9, 0}, reason: 'F 和弦组成音 F·A·C');
    expect(_painter(tester).chordRootPc, 5);

    // 再点一次取消：不再发声、指板联动清掉。
    await tester.tap(find.text('IV'));
    await tester.pump();
    expect(_painter(tester).chordTones, isNull);
    expect(fake.plays.length, sounding.length);

    // 重新选中后换根音：选中被自动清除。
    await tester.tap(find.text('IV'));
    await tester.pump();
    await tester.pump();
    expect(_painter(tester).chordTones, isNotNull);
    await tester.tap(find.text('C').first); // 打开根音下拉
    await tester.pumpAndSettle();
    await tester.tap(find.text('D').last);
    await tester.pumpAndSettle();
    expect(_painter(tester).chordTones, isNull, reason: '换根音清除选中');
    expect(fake.plays.length, sounding.length * 2, reason: '取消与换根音不发声');
    audition.stop('fretboard');
    await _settleAudio(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('试听三档：切到"快"后步进间隔 250ms', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(900, 1400), audition: audition);
    await tester.tap(find.text('快'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    final expected = scaleWalkCells(_painter(tester).grid, 0, 15);
    expect(fake.plays.length, expected.length);
    // 快档 250ms 一步。
    for (var i = 0; i < expected.length; i++) {
      expect(fake.plays[i].delay, Duration(milliseconds: 250 * i));
    }
    await tester.pump(const Duration(milliseconds: 250));
    expect(_painter(tester).scaleHiCell, expected[1]);
    // 停止收尾：不留待发定时器。
    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    await _settleAudio(tester);
    expect(fake.stopped.length, expected.length);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点品位：按本弦真实采样发声；空弦/按品八度正确（A01）', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(1150, 800), audition: audition);
    final grid = _painter(tester).grid;
    // 6 弦 3 品（G2 = 43）。
    expect(grid[0][3], 43);
    await _tapCell(tester, 0, 3);
    await tester.pump();
    expect(fake.plays.length, 1);
    final p = fake.plays.single;
    expect(sampleStringOf(p.sample), 6);
    expect(soundingMidiOf(p, 440), closeTo(43, 1e-6));
    expect(fake.pcmLoads, 0);

    // 6 弦空弦 E2：与曲谱普通拨弦同一份采样；移调倍率 1，再乘实测音准校正。
    await _tapCell(tester, 0, 0);
    await tester.pump();
    final open = fake.plays.last;
    expect(open.sample,
        'ogg:${SteelSampleBank.resolve(string: 6, fret: 0, soundingMidi: 40)!.file}');
    expect(open.scale,
        closeTo(sampleSpeedCorrection(sampleFileOf(open.sample)!), 1e-9));
    expect(soundingMidiOf(open, 440), closeTo(40, 1e-6));
    audition.stop('fretboard');
    await _settleAudio(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('A4=442：指板试听立即跟随用户设置（A02）', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(1150, 800), audition: audition);
    final tuning = tester
        .element(find.byType(FretboardPage))
        .read<TuningState>();
    await tuning.setA4(442);
    await tester.pump();
    // 点 5 弦空弦 A2（tuning 索引 1，grid 45）。
    await _tapCell(tester, 1, 0);
    await tester.pump();
    final p = fake.plays.single;
    expect(p.scale,
        closeTo(442 / 440 * sampleSpeedCorrection(sampleFileOf(p.sample)!), 1e-9));
    expect(soundingHzOf(p, 442), closeTo(110.5, 1e-6));
    audition.stop('fretboard');
    await _settleAudio(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('音符胶囊：点按拨响单音并在指板出现 350ms 脉冲（A06）', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(1150, 800), audition: audition);
    expect(_painter(tester).pulsePc, isNull);
    await tester.tap(find.text('1 C'));
    await tester.pump();
    expect(fake.plays.length, 1, reason: '拨响第 4 八度的 C（midi 60）');
    // 只有音名、没有弦号：保留原入口的第 4 八度，正常拨弦采样里取最近的。
    expect(soundingMidiOf(fake.plays.single, 440), closeTo(60, 1e-6));
    expect(sampleMidiOf(fake.plays.single.sample), 59,
        reason: 'MIDI 60 最近的是 2 弦空弦 B3');
    expect(fake.pcmLoads, 0);
    expect(_painter(tester).pulsePc, 0);
    // 350ms 淡出播完：脉冲清掉。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(_painter(tester).pulsePc, isNull);
    audition.stop('fretboard');
    await _settleAudio(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('构成音与顺阶和弦胶囊是可点击的 InkWell（V1.4 精修 1）', (tester) async {
    await _pumpPage(tester, const Size(1150, 800));
    // 两张卡里的胶囊都包 Material+InkWell：悬停手型光标、水波纹载体，
    // onTap 保持原有行为。
    final toneInk = tester.widget<InkWell>(find.ancestor(
        of: find.text('1 C'), matching: find.byType(InkWell)));
    expect(toneInk.onTap, isNotNull);
    expect(toneInk.mouseCursor, SystemMouseCursors.click);
    // 选中 / 悬停过渡走 150ms AnimatedContainer。
    expect(
        find.ancestor(
            of: find.text('IV'), matching: find.byType(AnimatedContainer)),
        findsOneWidget);
    final chordInk = tester.widget<InkWell>(find.ancestor(
        of: find.text('IV'), matching: find.byType(InkWell)));
    expect(chordInk.onTap, isNotNull);
    expect(chordInk.mouseCursor, SystemMouseCursors.click);
  });

  test('局部窗口命中与几何：窗口内各品同心、窗口外不命中、品距放大', () {
    const width = 360.0, height = 186.0;
    const start = 4, end = 8;
    final left =
        FretboardPainter.fretX(start - 1, end, width, startFret: start);
    final right = FretboardPainter.fretX(end, end, width, startFret: start);
    expect(FretboardPainter.hitCell(Offset(left - 1, 100), end, width, height,
        startFret: start), isNull);
    expect(FretboardPainter.hitCell(Offset(right + 1, 100), end, width, height,
        startFret: start), isNull);
    for (var f = start; f <= end; f++) {
      final cx = FretboardPainter.cellX(f, end, width, startFret: start);
      expect(
          FretboardPainter.hitCell(Offset(cx, 100), end, width, height,
              startFret: start)?.$2,
          f,
          reason: '$f 品格中心命中 $f');
    }
    final localStep =
        FretboardPainter.cellX(8, end, width, startFret: start) -
            FretboardPainter.cellX(7, end, width, startFret: start);
    final fullStep = FretboardPainter.cellX(15, 15, width) -
        FretboardPainter.cellX(14, 15, width);
    expect(localStep, greaterThan(fullStep * 2), reason: '局部品距明显更大');
  });

  testWidgets('窄屏默认局部把位：切换可见、窗口随把位变化、切回完整恢复', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(360, 900), audition: audition);
    expect(find.text('局部把位'), findsOneWidget);
    expect(find.text('完整'), findsOneWidget);
    // 默认局部：全部 0–15 按开放 0–4 窗口显示，标签说明当前窗口。
    var p = _painter(tester);
    expect(p.startFret, 0);
    expect(p.frets, 4);
    expect(find.byKey(const ValueKey('fretboard-window-label')), findsOneWidget);
    expect(find.text('0–4 品'), findsOneWidget);

    // 局部视图的试听走法只在可见窗口 0–4 内取格（与高亮一致，不播窗口外）。
    final expected = scaleWalkCells(p.grid, 0, 4);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    await tester.pump();
    expect(fake.plays.length, expected.length, reason: '试听走法按可见窗口 0–4');
    expect(fake.plays.length, lessThan(scaleWalkCells(p.grid, 0, 15).length));
    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    await _settleAudio(tester);
    expect(tester.takeException(), isNull);

    // 选“中把位 4–8”：局部窗口 4–8。
    await tester.tap(find.text('全部 0–15'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('中把位 4–8').last);
    await tester.pumpAndSettle();
    p = _painter(tester);
    expect(p.startFret, 4);
    expect(p.frets, 8);
    expect(p.posLo, 4);
    expect(p.posHi, 8);
    expect(find.text('4–8 品'), findsOneWidget);

    // 切回完整：显示 0–15，把位淡化仍按 4–8。
    await tester.tap(find.text('完整'));
    await tester.pumpAndSettle();
    p = _painter(tester);
    expect(p.startFret, 0);
    expect(p.frets, 15);
    expect(p.posLo, 4);
    expect(p.posHi, 8);
    expect(find.byKey(const ValueKey('fretboard-window-label')), findsNothing);
    audition.stop('fretboard');
    await _settleAudio(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏完整视图：连续点 12–15 品各自命中，不误触相邻品', (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(360, 900), audition: audition);
    await tester.tap(find.text('完整'));
    await tester.pumpAndSettle();
    for (final f in [12, 13, 14, 15]) {
      fake.plays.clear();
      final paint = find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is FretboardPainter);
      final rect = tester.getRect(paint);
      final cur = _painter(tester);
      expect(cur.startFret, 0);
      expect(cur.frets, 15);
      await tester.tapAt(rect.topLeft +
          Offset(
              FretboardPainter.cellX(f, cur.frets, cur.width,
                  startFret: cur.startFret),
              FretboardPainter.stringY(5 - 0, cur.height)));
      await tester.pump();
      expect(fake.plays.length, 1);
      expect(soundingMidiOf(fake.plays.single, 440), closeTo(40 + f, 1e-6),
          reason: '点 $f 品发出 6 弦 $f 品音高');
      expect(_painter(tester).ringCell, (0, f));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
    }
    audition.stop('fretboard');
    await _settleAudio(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽屏不显示视图切换；旋转保留根音/音阶/把位/视图模式/选中和弦',
      (tester) async {
    final fake = FakeAuditionPlayer();
    final audition = fakeAudition(fake);
    await _pumpPage(tester, const Size(360, 1400), audition: audition);
    // 窄屏改根音 D、音阶自然小调、把位 4–8、选 IV 和弦。
    await tester.tap(find.text('C').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('D').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('大调'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自然小调').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部 0–15'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('中把位 4–8').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('iv'));
    await tester.pump();
    await tester.pump();
    var p = _painter(tester);
    expect(p.rootPc, 2);
    expect(p.startFret, 4);
    expect(p.frets, 8);
    expect(p.chordTones, isNotNull);

    // 旋转到宽屏：始终完整、不显示切换，其余状态保留。
    await tester.binding.setSurfaceSize(const Size(900, 1000));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('fretboard-view-toggle')), findsNothing);
    p = _painter(tester);
    expect(p.rootPc, 2);
    expect(p.startFret, 0);
    expect(p.frets, 15);
    expect(p.posLo, 4);
    expect(p.posHi, 8);
    expect(p.chordTones, isNotNull, reason: '旋转保留选中和弦');

    // 转回窄屏：恢复局部视图与选中态。
    await tester.binding.setSurfaceSize(const Size(360, 1400));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('fretboard-view-toggle')), findsOneWidget);
    p = _painter(tester);
    expect(p.rootPc, 2);
    expect(p.startFret, 4);
    expect(p.frets, 8);
    expect(p.posLo, 4);
    expect(p.posHi, 8);
    expect(p.chordTones, isNotNull);
    expect(find.text('局部把位'), findsOneWidget);
    audition.stop('fretboard');
    await _settleAudio(tester);
    expect(tester.takeException(), isNull);
  });
}
