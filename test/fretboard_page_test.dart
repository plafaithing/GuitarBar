// 指板音阶页测试（规格 2.5 / 第四部分 4.1 第 4 条页面项）：
// 窄屏不溢出、把位筛选生效与淡化、点击亮环出现与消失；
// 清单 1.2：上行试听遵循把位范围、同音唯一走法格、可取消步进调度
// （停止 / 离页 / 切把位均干净止音）；
// 清单第三轮 2.1/2.2/2.3：双栏卡片布局、顺阶和弦胶囊点选联动、
// 试听三档、音符胶囊点听脉冲。
import 'dart:async';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_soloud/flutter_soloud.dart'
    show AudioSource, SoundHandle, SoundHash;
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/sound_engine.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:guitarbar/ui/toolbox/fretboard_page.dart';
import 'package:guitarbar/ui/toolbox/neck_colors.dart';
import 'package:provider/provider.dart';

Future<void> _pumpPage(WidgetTester tester, Size size,
    {bool dark = false, SoundEngine? player}) async {
  await tester.binding.setSurfaceSize(size);
  final db = AppDatabase(NativeDatabase.memory());
  await tester.pumpWidget(MultiProvider(
    providers: [
      Provider<AppDatabase>.value(value: db),
      ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
    ],
    child: MaterialApp(
      theme: dark ? GuitarBarTheme.dark() : GuitarBarTheme.light(),
      home: FretboardPage(player: player),
    ),
  ));
  await tester.pumpAndSettle();
}

FretboardPainter _painter(WidgetTester tester) => tester
    .widget<CustomPaint>(find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is FretboardPainter))
    .painter as FretboardPainter;

/// 假 SoundEngine（结构参考 metronome_test.dart 的 FakeEngine）：init
/// 直接成功，loadPcm 造唯一音源记录，play/stop/disposeSource 全量计数，
/// 让试听调度测试不依赖真音频设备。
class _FakeSoundEngine implements SoundEngine {
  /// 依次装载的音源（下标 = 走法步序）。
  final List<AudioSource> loaded = [];

  /// 依次发声的音源。
  final List<AudioSource> played = [];
  int stopCount = 0;
  int disposeCount = 0;

  /// 装载闸门：非空时装载挂起直到 complete（测装载途中的停止/重启）。
  Completer<void>? loadGate;

  /// 该下标的装载抛 StateError（测装载出错收尾）。
  int failLoadAt = -1;

  @override
  Future<void> init() async {}

  @override
  Future<AudioSource> loadPcm(Int16List samples) async {
    if (loadGate != null) await loadGate!.future;
    if (loaded.length == failLoadAt) throw StateError('装载失败');
    // AudioSource/SoundHash 构造为 @internal：测试替身必须构造，局部
    // ignore（仅本文件，先例见 metronome_test）。
    // ignore: invalid_use_of_internal_member
    final src = AudioSource(SoundHash(loaded.length + 1));
    loaded.add(src);
    return src;
  }

  @override
  SoundHandle play(AudioSource src, {bool loop = false}) {
    played.add(src);
    // ignore: invalid_use_of_internal_member
    return const SoundHandle(1);
  }

  @override
  Future<void> stop(SoundHandle h) async => stopCount++;

  @override
  Future<void> disposeSource(AudioSource src) async => disposeCount++;

  // —— 页面用不到的成员，置空 ——
  @override
  Duration engineNow() => Duration.zero;
  @override
  Duration position(SoundHandle h) => Duration.zero;
  @override
  Future<void> shutdown() async {}
  @override
  bool getIsValidVoiceHandle(SoundHandle h) => false;
  @override
  void setPause(SoundHandle h, bool paused) {}
  @override
  void setDeviceKeepAlive(bool on) {}
  @override
  Future<void> startDevice() async {}
  @override
  void setMaxActiveVoiceCount(int count) {}
  @override
  void seek(SoundHandle h, Duration time) {}
  @override
  void setVoiceSpeed(SoundHandle h, double speed) {}
  @override
  void setVoiceVolume(SoundHandle h, double v) {}
  @override
  void activatePitchShift(AudioSource src) {}
  @override
  void setPitchShift(AudioSource src, SoundHandle h, double v) {}
  @override
  SoundHandle scheduleAt(AudioSource src,
      {required Duration atTime,
      double scale = 1,
      Duration? duration,
      double volume = 1}) {
    // ignore: invalid_use_of_internal_member
    return const SoundHandle(0);
  }

  @override
  Future<AudioSource> loadOgg(String key, Uint8List bytes) async {
    // ignore: invalid_use_of_internal_member
    return AudioSource(const SoundHash(99));
  }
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
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(900, 1400), player: fake);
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

    // 启动试听：逐音装载后步进发声，每步高亮走法当前格。
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    expect(find.byTooltip('停止试听'), findsOneWidget);
    for (var i = 0; i < expected.length; i++) {
      if (i > 0) await tester.pump(const Duration(milliseconds: 380));
      expect(fake.played.length, i + 1, reason: '第 $i 步发声数');
      expect(_painter(tester).scaleHiCell, expected[i], reason: '第 $i 步高亮格');
    }
    expect(fake.loaded.length, expected.length);
    expect(fake.disposeCount, 0); // 播放中不提前释放

    // 走完自动收尾：清高亮、按钮复位。
    await tester.pump(const Duration(milliseconds: 1400));
    expect(_painter(tester).scaleHiCell, isNull);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);
  });

  testWidgets('试听中点停止：定时器取消、无新声、高亮清掉', (tester) async {
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(900, 1400), player: fake);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump(const Duration(milliseconds: 800)); // 已走两步
    expect(fake.played.length, greaterThanOrEqualTo(2));
    final playedAtStop = fake.played.length;

    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump(); // 微任务：停声 + 释放音源
    // 本轮起过的声部全部停掉；已装载音源全部释放。
    expect(fake.stopCount, playedAtStop);
    expect(fake.disposeCount, fake.loaded.length);
    expect(_painter(tester).scaleHiCell, isNull);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);

    // 定时器已取消：再走 2.5s 不再有新声音、无异常。
    await tester.pump(const Duration(milliseconds: 2500));
    expect(fake.played.length, playedAtStop);
    expect(tester.takeException(), isNull);
  });

  testWidgets('试听中销毁页面：干净止音不抛异常、无残留定时器', (tester) async {
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(900, 1400), player: fake);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump(const Duration(milliseconds: 800));
    expect(fake.played.length, greaterThanOrEqualTo(2));
    final playedAtUnmount = fake.played.length;

    // 卸载页面 → dispose：立即停播。残留定时器会让测试结尾的
    // "A Timer is still pending" 检查失败。
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
    await tester.pump(); // 微任务：停声 + 释放
    expect(fake.stopCount, playedAtUnmount);
    expect(fake.disposeCount, fake.loaded.length);
    // 再走 3s：无新声、无异常（有活定时器时步进会打上已卸载的 State）。
    await tester.pump(const Duration(milliseconds: 3000));
    expect(fake.played.length, playedAtUnmount);
    expect(tester.takeException(), isNull);
  });

  testWidgets('试听中切换把位范围：立即停止', (tester) async {
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(900, 1400), player: fake);
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump(const Duration(milliseconds: 800));
    expect(fake.played.length, greaterThanOrEqualTo(2));
    // 试听进行中不能用 pumpAndSettle（步进定时器每 380ms 调度新帧，
    // 永不收敛），全程用固定 pump。打开下拉菜单的 pump 会推进播放，
    // 故停止口径取"停止后再无新声"：用停止后的发声数作基准。
    await tester.tap(find.text('全部 0–15'));
    await tester.pump(const Duration(milliseconds: 350)); // 下拉菜单开
    await tester.tap(find.text('中把位 4–8').last);
    await tester.pump();
    await tester.pump();
    final playedAtSwitch = fake.played.length;
    expect(_painter(tester).posLo, 4);
    expect(fake.stopCount, playedAtSwitch); // 本轮声部全停
    expect(fake.disposeCount, fake.loaded.length);
    expect(_painter(tester).scaleHiCell, isNull);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2500));
    expect(fake.played.length, playedAtSwitch); // 无残留声音
    expect(tester.takeException(), isNull);
  });

  testWidgets('装载途中停止后立刻重新开始：第 2 轮不受第 1 轮影响', (tester) async {
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(900, 1400), player: fake);
    // 第 1 轮卡在装载闸门上。
    fake.loadGate = Completer<void>();
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    expect(fake.loaded, isEmpty, reason: '第 1 轮还在闸门等待');

    // 复现独立走查时序：停止第 1 轮 → 立刻开第 2 轮 → 再放行第 1 轮
    // 装载（此时新一轮已在跑）。
    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    fake.loadGate!.complete();
    fake.loadGate = null;

    // 第 1 轮装载完成后只能静默退场：不得把第 2 轮按钮打回"开始试听"
    //（打回后再点会叠开一轮）。
    final expected = scaleWalkCells(_painter(tester).grid, 0, 15);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byTooltip('停止试听'), findsOneWidget, reason: '第 2 轮进行中');
    expect(_painter(tester).scaleHiCell, isNotNull);
    expect(fake.played.length, greaterThanOrEqualTo(1));

    // 第 2 轮正常走完。
    for (var i = 1; i < expected.length; i++) {
      await tester.pump(const Duration(milliseconds: 380));
    }
    expect(fake.played.length, expected.length, reason: '只有第 2 轮发声');
    await tester.pump(const Duration(milliseconds: 1400)); // 自然收尾
    expect(_painter(tester).scaleHiCell, isNull);
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);
    // 无残留：第 2 轮声部全停，两轮音源全部释放（第 1 轮在取消分支）。
    expect(fake.stopCount, expected.length);
    expect(fake.disposeCount, fake.loaded.length);
    final playedAtEnd = fake.played.length;
    await tester.pump(const Duration(milliseconds: 3000));
    expect(fake.played.length, playedAtEnd);
    expect(tester.takeException(), isNull);
  });

  testWidgets('装载音源出错：按停止流程收尾，异常上报不吞', (tester) async {
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(900, 1400), player: fake);
    fake.failLoadAt = 1; // 第 2 个音装载抛错（第 1 个已装载、未登记）
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump();
    // 异常交给上层后经 FlutterError 上报，不吞掉。
    expect(tester.takeException(), isA<StateError>());
    // 按停止流程收尾：按钮回"开始试听"、高亮清掉、已装载音源释放。
    expect(find.byTooltip('音阶上行试听'), findsOneWidget);
    expect(_painter(tester).scaleHiCell, isNull);
    expect(fake.disposeCount, fake.loaded.length, reason: '已装载的音源全释放');
    expect(fake.stopCount, 0, reason: '尚未发声');
    // 无残留定时器：再走 3s 无新声、无异常。
    await tester.pump(const Duration(milliseconds: 3000));
    expect(fake.played, isEmpty);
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
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(1150, 800), player: fake);
    // C 大调默认：点 IV F。
    await tester.tap(find.text('IV'));
    await tester.pump(); // 微任务：取指法 + 扫弦发声
    expect(fake.played.length, 1, reason: '扫弦发一声');
    expect(_painter(tester).chordTones, {5, 9, 0}, reason: 'F 和弦组成音 F·A·C');
    expect(_painter(tester).chordRootPc, 5);

    // 再点一次取消：不再发声、指板联动清掉。
    await tester.tap(find.text('IV'));
    await tester.pump();
    expect(_painter(tester).chordTones, isNull);
    expect(fake.played.length, 1);

    // 重新选中后换根音：选中被自动清除。
    await tester.tap(find.text('IV'));
    await tester.pump();
    expect(_painter(tester).chordTones, isNotNull);
    await tester.tap(find.text('C').first); // 打开根音下拉
    await tester.pumpAndSettle();
    await tester.tap(find.text('D').last);
    await tester.pumpAndSettle();
    expect(_painter(tester).chordTones, isNull, reason: '换根音清除选中');
    // 扫弦音源的延时释放（约 2.5s）走完，避免遗留待发 Timer。
    await tester.pump(const Duration(milliseconds: 3000));
    expect(fake.played.length, 2, reason: '取消与换根音不发声：两次选中各一声');
    expect(tester.takeException(), isNull);
  });

  testWidgets('试听三档：切到"快"后步进间隔 250ms', (tester) async {
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(900, 1400), player: fake);
    await tester.tap(find.text('快'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('音阶上行试听'));
    await tester.pump(); // 第一步立即发声
    expect(fake.played.length, 1);
    // 快档 250ms 一步。
    await tester.pump(const Duration(milliseconds: 250));
    expect(fake.played.length, 2);
    await tester.pump(const Duration(milliseconds: 250));
    expect(fake.played.length, 3);
    // 停止收尾：不留待发定时器、音源全释放。
    await tester.tap(find.byTooltip('停止试听'));
    await tester.pump();
    expect(fake.disposeCount, fake.loaded.length);
    expect(tester.takeException(), isNull);
  });

  testWidgets('音符胶囊：点按拨响单音并在指板出现 350ms 脉冲', (tester) async {
    final fake = _FakeSoundEngine();
    await _pumpPage(tester, const Size(1150, 800), player: fake);
    expect(_painter(tester).pulsePc, isNull);
    await tester.tap(find.text('1 C'));
    await tester.pump();
    expect(fake.played.length, 1, reason: '拨响第 4 八度的 C（midi 60）');
    expect(_painter(tester).pulsePc, 0);
    // 350ms 淡出播完：脉冲清掉。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(_painter(tester).pulsePc, isNull);
    // 点听音源的 2s 延时释放走完，避免遗留待发 Timer。
    await tester.pump(const Duration(milliseconds: 2000));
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
}
