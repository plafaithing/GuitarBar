import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_player.dart';
import 'package:guitarbar/audio/play_metronome.dart';
import 'package:guitarbar/audio/score_player.dart';
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_ir.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/tuning_jump.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:provider/provider.dart';
import 'package:guitarbar/ui/scores/score_detail_page.dart';
import 'package:guitarbar/ui/scores/source_viewer.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:path/path.dart' as p;

import 'score_player_test.dart' show FakeEngine;

/// 记录"自动重新解析"被调用次数的仓库（测试用）。
class _SpyRepo extends ScoreRepository {
  _SpyRepo(super.db, super.files);

  var reparseCalls = 0;

  @override
  Future<ScoreIr?> reparseGtp(int id) {
    reparseCalls++;
    return super.reparseGtp(id);
  }
}

void main() {
  testWidgets('坏 IR 按未识谱降级：页面不崩，AppBar 显示曲名', (tester) async {
    // 内存库 + 临时曲谱目录，repoFactory 注入（不走 path_provider）。
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '坏IR',
        sourceType: 'image',
        sourcePath: '',
        irJson: const Value('not json')));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    // 1x1 合法 PNG：坏图会让 Image.file 解码报错，干扰"不崩"断言。
    File(p.join(tmp.path, '$id', 'page-001.png')).writeAsBytesSync(base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
      theme: GuitarBarTheme.light(),
      home: ScoreDetailPage(
          scoreId: id,
          repoFactory: () => ScoreRepository(db, ScoreFiles(tmp))),
    )));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('坏IR'), findsOneWidget);
  });

  testWidgets('图片谱沉浸态：单击查看器隐藏标题栏并独占；再单击恢复',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '图片谱',
        sourceType: 'image',
        sourcePath: '',
        irJson: const Value('not json')));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    File(p.join(tmp.path, '$id', 'page-001.png')).writeAsBytesSync(base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
      theme: GuitarBarTheme.light(),
      home: ScoreDetailPage(
          scoreId: id,
          repoFactory: () => ScoreRepository(db, ScoreFiles(tmp))),
    )));
    await tester.pumpAndSettle();
    // 普通态：有标题栏（曲名）。
    expect(find.text('图片谱'), findsOneWidget);
    // 单击查看区 → 沉浸（单击与双击共存，须等双击超时窗口放行）。
    await tester.tap(find.byType(SourceViewer));
    await tester.pump();
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(find.text('图片谱'), findsNothing, reason: '标题栏应隐藏');
    // 再单击 → 恢复。
    await tester.tap(find.byType(SourceViewer));
    await tester.pump();
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(find.text('图片谱'), findsOneWidget);
  });

  testWidgets('自定义调弦预设匹配：信息条显示自定义预设名', (tester) async {
    // 2026-12-01 用户实测 bug：保存自定义调弦后导入同调弦曲谱不匹配
    //（_tuningLabel 此前只查内置 20 组，未查 TuningState.custom）。
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    // 自定义预设：与 IR 同调弦（D 调弦 D2-A2-D3-G3-B3-E4，低→高）。
    await db.into(db.tuningPresets).insert(TuningPresetsCompanion.insert(
        name: '我的高音B', notes: 'E2,A2,D3,G3,B3,B4'));
    final ir = ScoreIr(
        version: 1,
        title: 'T',
        tempo: 90,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'B4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            const MeasureIr(index: 0, confidence: 0.9, failed: false, notes: [
              NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
                  technique: null, confidence: null),
            ]),
          ]),
        ]);
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '自定调弦',
        sourceType: 'gtp',
        sourcePath: '',
        irJson: Value(jsonEncode(ir.toJson()))));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    File(p.join(tmp.path, '$id', 'page-001.png')).writeAsBytesSync(base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
      theme: GuitarBarTheme.light(),
      home: ScoreDetailPage(
          scoreId: id,
          repoFactory: () => ScoreRepository(db, ScoreFiles(tmp))),
    )));
    await tester.pumpAndSettle();
    // 命中自定义预设 → 显示自定义名（而非音名列表）。
    expect(find.textContaining('我的高音B'), findsOneWidget);
    expect(find.textContaining('D2 - A2'), findsNothing,
        reason: '未命中音名兜底文案');
  });

  testWidgets('已识谱：谱面顶部信息条显示调弦/Capo/曲速', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final ir = ScoreIr(
        version: 1,
        title: 'T',
        tempo: 90,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 3,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            const MeasureIr(index: 0, confidence: 0.9, failed: false, notes: [
              NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
                  technique: null, confidence: null),
            ]),
          ]),
        ]);
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '有IR',
        sourceType: 'image',
        sourcePath: '',
        irJson: Value(jsonEncode(ir.toJson()))));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    File(p.join(tmp.path, '$id', 'page-001.png')).writeAsBytesSync(base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
        ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
      ],
      child: MaterialApp(
      theme: GuitarBarTheme.light(),
      home: ScoreDetailPage(
          scoreId: id,
          repoFactory: () => ScoreRepository(db, ScoreFiles(tmp))),
    )));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 标准调弦命中内置预设名 Standard（_tuningLabel 预设匹配）。
    // Capo 标注已移到谱面 capo:N 文字（信息条去重，2026-11-08）。
    expect(find.text('调弦 Standard · 90 BPM'), findsOneWidget);
  });

  testWidgets('停止态设置 AB（2026-12-03）：A 点落在插针位置，且记在实际起播的播放器上',
      (tester) async {
    // 用户 2026-12-02 实测：曲谱停止时点 A/B，按钮亮了但不生效——两点
    // 被记在备用播放器上，且停止态取到的播放位置恒为 0。
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final ir = ScoreIr(
        version: 1,
        title: 'AB谱',
        tempo: 60, // 1 拍 = 1s：谱面秒 = 拍序号
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            for (var m = 0; m < 4; m++)
              MeasureIr(
                  index: m,
                  confidence: 0.9,
                  failed: false,
                  notes: [
                    for (var b = 0; b < 4; b++)
                      NoteIr(beat: b.toDouble(), duration: 1, string: 1,
                          fret: 0, technique: null, confidence: null),
                  ]),
          ]),
        ]);
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: 'AB谱',
        sourceType: 'gtp',
        sourcePath: '',
        irJson: Value(jsonEncode(ir.toJson()))));
    // 注入假引擎驱动的两个播放器（采样 + 合成音色），与页面默认构造同型。
    final sampleEngine = FakeEngine();
    final ksEngine = FakeEngine();
    final sampleBank =
        SteelSampleBank(sampleEngine, assetLoader: (_) async => ByteData(4));
    final samplePlayer = SampleScorePlayer(sampleEngine, sampleBank)
      ..tickMode = TickMode.off;
    final ksPlayer = ScorePlayer(ksEngine);
    await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
          ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
        ],
        child: MaterialApp(
            theme: GuitarBarTheme.light(),
            home: ScoreDetailPage(
                scoreId: id,
                repoFactory: () => ScoreRepository(db, ScoreFiles(tmp)),
                players: (sample: samplePlayer, ks: ksPlayer)))));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 停止态没有插针时点 A：A 点 = 曲谱开头；两个播放器拿到同一份。
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(samplePlayer.loopA, 0.0,
        reason: '停止态无插针：A 点 = 曲谱开头，记在实际起播的采样播放器上');
    expect(ksPlayer.loopA, 0.0, reason: '两个播放器拿到同一份 A 点');

    // 停止态把插针放到谱面 8s（点音符 = 只插针不播），再点 B：B 点落在
    // 插针位置，而不是 0。
    await samplePlayer.seekToSecond(8);
    await ksPlayer.seekToSecond(8);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    expect(samplePlayer.loopB, 8.0, reason: 'B 点应落在插针位置');
    expect(ksPlayer.loopB, 8.0);

    // 为了让"从 A 起播"可区分：把 A 点改设在谱面 4s（先点一下清除旧 A，
    // 插针放到 4s 后再点 A）。这样 A=4、插针稍后挪到 12、曲首=0，三者
    // 各不相同。
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(samplePlayer.loopA, isNull, reason: '再点同钮清除 A');
    await samplePlayer.seekToSecond(4);
    await ksPlayer.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(samplePlayer.loopA, 4.0, reason: 'A 点落在插针位置 4s');

    // 核心：设好 A、B 后点播放，从 A 点开始——插针停在别处也不影响。
    await samplePlayer.seekToSecond(12);
    await ksPlayer.seekToSecond(12);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // 起播 = 采样播放器；起播点 = A 点 4s（测试里打点已关，无预备拍）。
    expect(samplePlayer.playing, isTrue, reason: '应走采样播放器起播');
    sampleEngine.engineTimeValue = const Duration(milliseconds: 50);
    samplePlayer.onTick();
    expect(samplePlayer.positionSeconds.value, closeTo(4.05, 1e-5),
        reason: '有 AB 段时从 A 点 4s 起播，而不是插针所在的 12s 或曲首 0');
  });

  testWidgets('没有 AB 段：从插针位置起播（2026-12-03 规则的另一分支）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final ir = ScoreIr(
        version: 1,
        title: '无AB',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            for (var m = 0; m < 4; m++)
              MeasureIr(
                  index: m,
                  confidence: 0.9,
                  failed: false,
                  notes: [
                    for (var b = 0; b < 4; b++)
                      NoteIr(beat: b.toDouble(), duration: 1, string: 1,
                          fret: 0, technique: null, confidence: null),
                  ]),
          ]),
        ]);
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '无AB',
        sourceType: 'gtp',
        sourcePath: '',
        irJson: Value(jsonEncode(ir.toJson()))));
    final sampleEngine = FakeEngine();
    final samplePlayer = SampleScorePlayer(
        sampleEngine,
        SteelSampleBank(sampleEngine, assetLoader: (_) async => ByteData(4)))
      ..tickMode = TickMode.off;
    final ksPlayer = ScorePlayer(FakeEngine());
    await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
          ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
        ],
        child: MaterialApp(
            theme: GuitarBarTheme.light(),
            home: ScoreDetailPage(
                scoreId: id,
                repoFactory: () => ScoreRepository(db, ScoreFiles(tmp)),
                players: (sample: samplePlayer, ks: ksPlayer)))));
    await tester.pumpAndSettle();

    // 只设 A、没设 B：不算 AB 段 → 按插针位置（12s）起播。
    await samplePlayer.seekToSecond(12);
    await ksPlayer.seekToSecond(12);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(samplePlayer.loopA, 12.0);
    await samplePlayer.seekToSecond(6);
    await ksPlayer.seekToSecond(6);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    sampleEngine.engineTimeValue = const Duration(milliseconds: 50);
    samplePlayer.onTick();
    expect(samplePlayer.positionSeconds.value, closeTo(6.05, 1e-5),
        reason: '没有成段的 AB 时，按插针位置 6s 起播');
  });

  /// AB/起播规则页面测试的公共搭建：4 小节四分音符谱（tempo 60，谱面
  /// 秒 = 拍序号）+ 注入假引擎驱动的两个播放器（打点关闭）。
  Future<
      ({
        FakeEngine sampleEngine,
        SampleScorePlayer sample,
        FakeEngine ksEngine,
        ScorePlayer ks,
      })> pumpLoopPage(WidgetTester tester,
      {Future<ByteData> Function(String)? sampleLoader,
      AppDatabase? db,
      Completer<void>? startDeviceGate,
      Completer<void>? ksLoadGate})
      async {
    final dbUsed = db ?? AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      dbUsed.close();
    });
    final ir = ScoreIr(
        version: 1,
        title: 'AB谱',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            for (var m = 0; m < 4; m++)
              MeasureIr(
                  index: m,
                  confidence: 0.9,
                  failed: false,
                  notes: [
                    for (var b = 0; b < 4; b++)
                      NoteIr(beat: b.toDouble(), duration: 1, string: 1,
                          fret: 0, technique: null, confidence: null),
                  ]),
          ]),
        ]);
    final id = await dbUsed.into(dbUsed.scores).insert(ScoresCompanion.insert(
        title: 'AB谱',
        sourceType: 'gtp',
        sourcePath: '',
        irJson: Value(jsonEncode(ir.toJson()))));
    final sampleEngine = FakeEngine()..startDeviceGate = startDeviceGate;
    final samplePlayer = SampleScorePlayer(
        sampleEngine,
        SteelSampleBank(sampleEngine,
            assetLoader: sampleLoader ?? (_) async => ByteData(4)))
      ..tickMode = TickMode.off;
    final ksEngine = FakeEngine()..loadPcmGate = ksLoadGate;
    final ksPlayer = ScorePlayer(ksEngine);
    // 页面通过 Provider 取数据库读播放设置（打点模式、预备拍、音量）。
    // 此前测试壳没有提供数据库，页面读设置时异常被吞、设置从未生效
    // （12-07 补上）。未外部传入数据库时，预先存入"打点关"——与这些
    // 用例原先的实际行为（打点关、无预备拍）保持一致。
    if (db == null) {
      await dbUsed.into(dbUsed.settings).insertOnConflictUpdate(
          SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    }
    // 曲谱页从 ThemeSettingsState 取曲谱播放音量（个人中心把它读进内存）。
    final theme = ThemeSettingsState(dbUsed);
    await theme.load();
    await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<AppDatabase>.value(value: dbUsed),
          ChangeNotifierProvider(
              create: (_) => TuningState(dbUsed)..load()),
          ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
        ],
        child: MaterialApp(
            theme: GuitarBarTheme.light(),
            home: ScoreDetailPage(
                scoreId: id,
                repoFactory: () =>
                    ScoreRepository(dbUsed, ScoreFiles(tmp)),
                players: (sample: samplePlayer, ks: ksPlayer)))));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    return (
      sampleEngine: sampleEngine,
      sample: samplePlayer,
      ksEngine: ksEngine,
      ks: ksPlayer,
    );
  }

  testWidgets('起播等待输出设备时关闭曲谱页：不降级到合成音色出声', (tester) async {
    // 2026-12-09 独立测试发现：起播的预载 / 等待设备期间页面被关闭时，
    // 采样播放器以 false 返回，页面此前一律当成"采样不可用"去降级——
    // 结果在已经退出的页面上用合成音色重新出声。
    final gate = Completer<void>();
    final p = await pumpLoopPage(tester, startDeviceGate: gate);
    await tester.tap(find.byIcon(Icons.play_arrow));
    // 等起播走到"正在等设备启动"这一步。
    while (p.sampleEngine.startDeviceCalls == 0) {
      await tester.pump();
    }
    // 关闭页面（dispose 会停掉采样播放器），之后设备才启动完成。
    await tester.pumpWidget(const SizedBox());
    gate.complete();
    await tester.pump();
    expect(p.ksEngine.loadCount, 0, reason: '不应降级到合成音色');
    expect(p.ksEngine.playCount, 0, reason: '已退出的页面不应出声');
    expect(tester.takeException(), isNull);
  });

  testWidgets('合成音色装载期间关闭曲谱页：不出声，并释放已装载的音色', (tester) async {
    // 2026-12-09 独立测试发现：采样不可用降级到合成音色后，装载期间
    // 页面被关闭——此前的"页面已关闭就不出声"会让刚装载的音色没人释放。
    final gate = Completer<void>();
    final p = await pumpLoopPage(tester,
        sampleLoader: (_) async => throw Exception('missing'), ksLoadGate: gate);
    await tester.tap(find.byIcon(Icons.play_arrow));
    // 等降级走到"正在装载合成音色"这一步。
    while (p.ksEngine.loadCount == 0) {
      await tester.pump();
    }
    // 关闭页面，之后装载才完成。
    await tester.pumpWidget(const SizedBox());
    gate.complete();
    await tester.pump();
    expect(p.ksEngine.playCount, 0, reason: '已退出的页面不应出声');
    expect(p.ksEngine.disposeCount, 1, reason: '已装载的合成音色被释放');
    expect(tester.takeException(), isNull);
  });

  testWidgets('播放并停止后没有新插针：再点播放从曲首开始，设 A 也取曲首（不残留上次起播点）',
      (tester) async {
    // 12-03 复核探针实锤：起播点被预先写进备用播放器后无人清除 → 停止
    // 后没有新插针时，下一次起播仍从旧位置开始、设 A 也取到旧位置。
    final p = await pumpLoopPage(tester);
    // 停止态点音符：插针落在谱面 6s（记在将要起播的采样播放器上）。
    await p.sample.seekToSecond(6);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    await tester.tap(find.byIcon(Icons.stop));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isFalse);

    // 不再插针，直接再点播放：从曲首开始。
    p.sampleEngine.engineTimeValue = const Duration(seconds: 1);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 1050);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(0.05, 1e-5),
        reason: '停止后没有新插针，应从曲首起播，而不是上次的 6s');

    // 此时点 A：A = 曲首（不残留上次的插针）。
    await tester.tap(find.byIcon(Icons.stop));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, 0.0);
    expect(p.ks.loopA, 0.0);
  });

  testWidgets('合成音色降级路径：播放并停止后没有新插针，再点播放同样从曲首开始',
      (tester) async {
    // 采样预载失败 → 走合成音色播放器（页面把起播点显式传给它）。
    final p = await pumpLoopPage(tester,
        sampleLoader: (_) async => throw Exception('采样缺失'));
    await p.sample.seekToSecond(6);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.ks.playing, isTrue, reason: '采样失败应降级到合成音色');
    expect(p.ksEngine.lastSeek, const Duration(seconds: 6));
    // 降级提示条会在播放条上方停留 3 秒并挡住按钮——等它消失再操作。
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.stop));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.ks.playing, isTrue);
    expect(p.ksEngine.lastSeek, Duration.zero,
        reason: '没有新插针：从曲首起播，不残留上次的 6s');
  });
  testWidgets('停止态没有插针时连点 A、B：两点相同成不了循环，第二次点按不生效',
      (tester) async {
    // 复核低项：A=B=0 时两个按钮都亮，却不循环（"两钮同亮 = 循环中"的
    // 语义不符）。
    final p = await pumpLoopPage(tester);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, 0.0);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    expect(p.sample.loopB, isNull, reason: '与 A 相同的 B 点不应被记下');
    expect(p.sample.loopA, 0.0, reason: 'A 保持不变');
  });

  testWidgets('打点按钮三选循环：声音+视觉 → 仅视觉 → 关 → 声音+视觉，选择被记住',
      (tester) async {
    // 2026-12-07 用户需求：改造现有按钮为三选，不新增控件。
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final p = await pumpLoopPage(tester, db: db);
    Future<String?> stored() async =>
        (await (db.select(db.settings)
                  ..where((t) => t.key.equals('playMetronome')))
            .getSingleOrNull())
            ?.value;
    // 打开曲谱页：缺省 = 声音+视觉（沿用旧默认）。
    expect(p.sample.tickMode, TickMode.full);
    // 循环顺序（用户定）：关 → 仅视觉 → 声音+视觉 → 关。
    // 声音+视觉 → 关。
    await tester.tap(find.byIcon(Icons.av_timer));
    await tester.pumpAndSettle();
    expect(p.sample.tickMode, TickMode.off);
    expect(await stored(), '0');
    // 关 → 仅视觉。
    await tester.tap(find.byIcon(Icons.av_timer_outlined));
    await tester.pumpAndSettle();
    expect(p.sample.tickMode, TickMode.visual);
    expect(await stored(), 'visual');
    // 仅视觉 → 声音+视觉。
    await tester.tap(find.byIcon(Icons.visibility_outlined));
    await tester.pumpAndSettle();
    expect(p.sample.tickMode, TickMode.full);
    expect(await stored(), '1');
  });

  testWidgets('手动编辑过的曲谱：解析器版本升级后不自动重新解析（编辑结果优先）',
      (tester) async {
    // 2026-12-08 审查修正：缓存里的解析结果版本号落后时，打开曲谱会自动
    // 重新解析。手动编辑保存的结果版本号不变，重新解析会把编辑冲掉——
    // 有手动改过的小节（confidence == 1）就不重新解析。
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    ScoreIr cached(double confidence) => ScoreIr(
        version: irParserVersion - 1,
        title: 'T',
        tempo: 90,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: 'T', measures: [
            MeasureIr(index: 0, confidence: confidence, failed: false, notes: [
              NoteIr(beat: 0, duration: 1, string: 1, fret: 0),
            ]),
          ]),
        ]);
    Future<int> add(String title, ScoreIr ir) =>
        db.into(db.scores).insert(ScoresCompanion.insert(
            title: title,
            sourceType: 'gtp',
            sourcePath: 'scores/0/source.gp5',
            irJson: Value(jsonEncode(ir.toJson()))));
    final editedId = await add('改过', cached(1));
    final plainId = await add('没改过', cached(0.9));
    final repo = _SpyRepo(db, ScoreFiles(tmp));
    Future<void> open(int id) async {
      await tester.pumpWidget(MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
          ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
          ],
          child: MaterialApp(
              theme: GuitarBarTheme.light(),
              home: ScoreDetailPage(
                  key: UniqueKey(), scoreId: id, repoFactory: () => repo))));
      await tester.pumpAndSettle();
    }

    await open(editedId);
    expect(repo.reparseCalls, 0, reason: '手动编辑过的谱不重新解析');
    // 对照：没有手动编辑的谱照常重新解析。
    await open(plainId);
    expect(repo.reparseCalls, 1);
  });

  testWidgets('曲谱播放音量在播放条上：打开时读已存的音量，点按钮在它上方弹出竖向滑杆，调整即时生效并保存',
      (tester) async {
    // 2026-12-08 用户需求：音量要在曲谱页里随时可调，不放设置页；点音量
    // 按钮后变成一条向上的拖动条（常见视频播放器的做法），不占播放条位置。
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'scoreVolume', value: '0.300'));
    final p = await pumpLoopPage(tester, db: db);
    expect(p.sample.volume, closeTo(0.3, 1e-9));
    expect(p.ks.volume, closeTo(0.3, 1e-9), reason: '合成音色兜底路径同样生效');
    // 页面上另有别的滑杆，这里只找竖向音量滑杆（旋转过的那一个）。
    final volumeSlider = find.ancestor(
        of: find.byType(Slider), matching: find.byType(RotatedBox));
    expect(volumeSlider, findsNothing, reason: '滑杆平时不显示');

    // 点音量按钮（已存 0.3，图标是"低音量"）→ 按钮上方出现竖向滑杆。
    await tester.tap(find.byIcon(Icons.volume_down));
    await tester.pumpAndSettle();
    expect(volumeSlider, findsOneWidget);
    // 滑杆在按钮上方、与按钮左右对齐。
    final button = tester.getRect(find.byIcon(Icons.volume_down));
    final slider = tester.getRect(volumeSlider);
    expect(slider.bottom, lessThanOrEqualTo(button.top));
    expect((slider.center.dx - button.center.dx).abs(), lessThan(2));
    // 点在滑杆从下往上约 70% 的高度处。滑杆整体缩到 80%、两端有滑块的
    // 留白，落点比 0.7 略高（实测约 0.83）；只断言它确实被调高了。
    await tester.tapAt(Offset(slider.center.dx, slider.bottom - slider.height * 0.7));
    await tester.pumpAndSettle();
    expect(volumeSlider, findsOneWidget, reason: '调整后滑杆保持显示');
    expect(p.sample.volume, inInclusiveRange(0.6, 0.95));
    expect(p.ks.volume, p.sample.volume);
    final saved = await (db.select(db.settings)
          ..where((t) => t.key.equals('scoreVolume')))
        .getSingleOrNull();
    // 保存时保留三位小数。
    expect(double.parse(saved!.value), closeTo(p.sample.volume, 0.001),
        reason: '音量要保存，下次打开仍在');
    // 点别处关闭滑杆。
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(volumeSlider, findsNothing);
  });

  testWidgets('停止态设好 AB 后开启渐进提速，再点播放：渐进保持开启，从 A 点按 0.75x 起播',
      (tester) async {
    // 12-03 用户实测：未播放时设置 AB、打开渐进、点播放 → 渐进被关闭了
    // （渐进状态被记在了备用的合成音色播放器上，而起播走采样播放器）。
    final p = await pumpLoopPage(tester);
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    // 开启渐进（关闭态的图标是速度表）。
    await tester.tap(find.byIcon(Icons.speed));
    await tester.pumpAndSettle();
    expect(p.sample.progressiveOn, isTrue,
        reason: '渐进状态应设在将要起播的采样播放器上');
    expect(p.sample.rate, 0.75);
    expect(p.ks.progressiveOn, isTrue, reason: '合成音色兜底路径保持一致');
    expect(p.ks.rate, 0.75);
    expect(find.text('0.75'), findsOneWidget, reason: '开启态图标位显示当前速度');

    // 开启提示条会在播放条上方停留 2 秒并挡住按钮——等它消失再点播放。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    expect(p.sample.progressiveOn, isTrue, reason: '起播后渐进不应被关闭');
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 50);
    p.sample.onTick();
    // 位置 = A 点 + 流逝时间 × 速度（4 + 0.05 × 0.75）。
    expect(p.sample.positionSeconds.value, closeTo(4 + 0.05 * 0.75, 1e-5),
        reason: '从 A 点（4s）按 0.75x 起播');

    // 播放中关闭再开启：再开启时回到 A 点重新开始循环。先播到谱面 8s
    //（流逝 4/0.75 秒）。
    p.sampleEngine.engineTimeValue =
        Duration(microseconds: ((4 / 0.75) * 1e6).round());
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(8, 1e-4));
    await tester.tap(find.text('0.75')); // 开启态图标位是速度数字
    await tester.pumpAndSettle();
    expect(p.sample.progressiveOn, isFalse);
    await tester.tap(find.byIcon(Icons.speed));
    await tester.pumpAndSettle();
    expect(p.sample.progressiveOn, isTrue);
    expect(p.sample.positionSeconds.value, closeTo(4, 1e-5),
        reason: '播放中再次开启渐进：回到 A 点');
  });

  testWidgets('暂停时设好 AB 再点播放：先打一小节预备拍，再从 A 点开始（12-03 用户确认）',
      (tester) async {
    // 用户场景：播放中暂停、设好 AB（"循环间预备拍"开关关闭）→ 点播放，
    // 此前只是从暂停位置直接继续，没有预备拍。
    final p = await pumpLoopPage(tester);
    p.sample.tickMode = TickMode.full; // 本用例要听预备拍
    p.sample.countInOnLoops = false;
    // 起播（起播预备拍 4 声，音乐从 4s 时刻起）。
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 4500);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(0.5, 1e-5));
    // 暂停。
    await tester.tap(find.byIcon(Icons.pause));
    await tester.pumpAndSettle();
    expect(p.sample.paused, isTrue);
    // 暂停中先设 B（暂停点移到谱面 12s）、再设 A（暂停点移到 4s）——
    // 暂停点最后停在 A 点，恢复时不会"恰好"经过 B 点触发回 A。
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, 4.0);
    expect(p.sample.loopB, 12.0);

    // 点播放（恢复）：应打一小节预备拍，再从 A 点开始。
    p.sampleEngine.engineTimeValue = const Duration(seconds: 5);
    final mark = p.sampleEngine.scheduleLog.length;
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.sample.paused, isFalse, reason: '应已恢复播放');
    expect(p.sample.positionSeconds.value, 4.0,
        reason: '预备拍期间播放头停在 A 点');
    // 这一步只排入一小节 4 声预备拍（5~8s），没有先按暂停位置排入的音。
    final added = addedAts(p.sampleEngine, mark);
    expect(added, [5, 6, 7, 8].map((t) => closeTo(t, 1e-5)).toList(),
        reason: 'added=$added');
    // 预备拍结束后音乐从 A 点（4s）起：时刻 5 + 4 = 9s。
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 8600);
    p.sample.onTick();
    final atA = addedAts(p.sampleEngine, mark + added.length);
    expect(atA.where((t) => (t - 9).abs() < 1e-5).length,
        greaterThanOrEqualTo(2), reason: 'A 点的打点与音符同刻 atA=$atA');
  });

  testWidgets('普通暂停后恢复（没有改动 AB）：从暂停位置直接继续，不打预备拍',
      (tester) async {
    final p = await pumpLoopPage(tester);
    p.sample.tickMode = TickMode.full;
    // 先设好 AB（停止态），起播后音乐从 A 点（4s）起。
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    // 起播预备拍 4 声之后，音乐从 A 起；播到谱面 6s。
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 6000);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(6, 1e-5));
    // 暂停（停在 6s）→ 恢复：从 6s 直接继续，没有新的预备拍。
    await tester.tap(find.byIcon(Icons.pause));
    await tester.pumpAndSettle();
    final mark = p.sampleEngine.scheduleLog.length;
    p.sampleEngine.engineTimeValue = const Duration(seconds: 7);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.sample.paused, isFalse);
    expect(p.sample.positionSeconds.value, closeTo(6, 1e-5),
        reason: '普通恢复应停在暂停位置 6s，不回到 A 点');
    final added = addedAts(p.sampleEngine, mark);
    expect(added.where((t) => (t - 7).abs() < 1e-5).length, greaterThanOrEqualTo(2),
        reason: '恢复时刻（7s）即有 A..B 段内 6s 处的打点与音符 added=$added');
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 7100);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(6.1, 1e-5),
        reason: '从暂停位置继续推进');
  });

  testWidgets('渐进提速开启时清除 AB 段：渐进一并关闭，倍速恢复可调（12-03 用户实测）',
      (tester) async {
    // 用户报告：AB 段和渐进提速同时开启后关闭 AB 段，渐进按钮因 AB 不全
    // 而变灰不能点，倍速下拉又被渐进锁住——既关不掉渐进也调不了倍速。
    final p = await pumpLoopPage(tester);
    // 停止态设好 AB 并开启渐进，点播放。
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.speed));
    await tester.pumpAndSettle();
    expect(p.sample.progressiveOn, isTrue);
    // 开启提示条会在播放条上方停留 2 秒并挡住按钮——等它消失。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    expect(find.byType(DropdownButton<double>), findsNothing,
        reason: '渐进开启期间倍速下拉锁定');

    // 清除 AB 段（再点一下 A 清掉 A 点）：渐进应一并关闭，倍速恢复可调。
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, isNull);
    expect(p.sample.progressiveOn, isFalse, reason: 'AB 不成段时渐进应关闭');
    expect(p.ks.progressiveOn, isFalse);
    expect(find.byType(DropdownButton<double>), findsOneWidget,
        reason: '倍速下拉恢复');
    // 速度保持在关闭时的数值，不跳变。
    expect(p.sample.rate, 0.75);
  });

  // GTP 全屏（13.4）：谱面直接占满，无右侧查看器/TabBar/识谱按钮。
  ScoreIr gtpIr() => ScoreIr(
      version: 1,
      title: 'T',
      tempo: 90,
      timeSignature: '4/4',
      tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
      capo: 0,
      tracks: [
        TrackIr(name: '主旋律', measures: [
          const MeasureIr(index: 0, confidence: 0, failed: false, notes: [
            NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
                technique: null, confidence: null),
          ]),
        ]),
      ]);

  Future<int> insertGtp(AppDatabase db) => db.into(db.scores).insert(
      ScoresCompanion.insert(
          title: 'GTP谱',
          sourceType: 'gtp',
          sourcePath: '',
          irJson: Value(jsonEncode(gtpIr().toJson()))));

  Future<void> pumpDetail(WidgetTester tester, AppDatabase db, Directory tmp,
          int id,
          {TuningState? tuning, TuningJump? jump}) =>
      tester.pumpWidget(MultiProvider(
        providers: [
          if (tuning != null)
            ChangeNotifierProvider<TuningState>.value(value: tuning)
          else
            ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
          ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
          if (jump != null)
            ChangeNotifierProvider<TuningJump>.value(value: jump)
          else
            ChangeNotifierProvider(create: (_) => TuningJump()),
        ],
        child: MaterialApp(
          theme: GuitarBarTheme.light(),
          home: ScoreDetailPage(
              scoreId: id,
              repoFactory: () => ScoreRepository(db, ScoreFiles(tmp))),
        ),
      ));

  testWidgets('调弦直达闭环：点左上角调弦跳转；暂存不当预设名；保存后显示新名',
      (tester) async {
    // 2026-12-01：左上角调弦可点 → TuningJump 会话 + 当前调弦=曲谱调弦。
    // 内置 20 组都没有的调弦。
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    final tuning = TuningState(db);
    await tuning.load();
    final jump = TuningJump();
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    const odd = ['E2', 'A2', 'D3', 'G3', 'B3', 'F#4'];
    final ir = ScoreIr(
        version: 1,
        title: '我的曲子',
        tempo: 90,
        timeSignature: '4/4',
        tuning: odd,
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            const MeasureIr(index: 0, confidence: 0, failed: false, notes: [
              NoteIr(beat: 0, duration: 1, string: 1, fret: 0,
                  technique: null, confidence: null),
            ]),
          ]),
        ]);
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: '我的曲子',
        sourceType: 'gtp',
        sourcePath: '',
        irJson: Value(jsonEncode(ir.toJson()))));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    await pumpDetail(tester, db, tmp, id, tuning: tuning, jump: jump);
    await tester.pumpAndSettle();

    // 未匹配预设：左上角显示音名（不是"曲名-暂存"）。
    expect(find.textContaining('E2 - A2 - D3 - G3 - B3 - F#4'), findsOneWidget);
    expect(find.textContaining('我的曲子-暂存'), findsNothing,
        reason: '暂存只是调音器页的临时调弦，不当成曲谱的预设名');

    // 点左上角调弦 → 发起跳转（详情页 pop；测试壳无上级路由可 pop 则留在原地）。
    await tester.tap(find.textContaining('E2 - A2 - D3'));
    await tester.pumpAndSettle();
    expect(jump.scoreId, id, reason: '会话记下曲谱 id');
    expect(tuning.current.name, '我的曲子-暂存', reason: '当前调弦=曲谱调弦');

    // 用户保存后（改名转正）→ 页面重建时左上角显示新名（watch TuningState）。
    await tuning.updateCustom(tuning.staging!, name: '我的专属调弦', notes: null);
    await tester.pumpAndSettle();
    expect(find.textContaining('我的专属调弦'), findsOneWidget,
        reason: '左上角随 TuningState 刷新为保存的调弦名');
  });

  testWidgets('GTP 全屏：窄屏无查看器与 TabBar，识谱按钮已移除', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertGtp(db);
    await pumpDetail(tester, db, tmp, id);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(SourceViewer), findsNothing);
    expect(find.byType(TabBar), findsNothing);
    expect(find.byIcon(Icons.document_scanner_outlined), findsNothing);
    // 谱面信息条直接显示（capo 0 不出 Capo 段）
    expect(find.text('调弦 Standard · 90 BPM'), findsOneWidget);
  });

  testWidgets('GTP 全屏：宽屏同样不显示右侧查看器', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertGtp(db);
    await pumpDetail(tester, db, tmp, id);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(SourceViewer), findsNothing);
    expect(find.text('调弦 Standard · 90 BPM'), findsOneWidget);
  });
}

/// 第 [from] 条之后新增的调度（引擎时刻秒，升序）——"这一步排了什么"。
List<double> addedAts(FakeEngine e, int from) => [
      for (final (at, _) in e.scheduleLog.sublist(from))
        at.inMicroseconds / 1e6
    ]..sort();
