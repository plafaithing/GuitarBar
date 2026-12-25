import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_soloud/flutter_soloud.dart' show AudioSource;
import 'package:guitarbar/audio/ab_recorder.dart';
import 'package:guitarbar/audio/metronome_engine.dart';
import 'package:guitarbar/audio/sample_bank.dart';
import 'package:guitarbar/audio/sample_player.dart';
import 'package:guitarbar/audio/play_metronome.dart';
import 'package:guitarbar/audio/score_player.dart';
import 'package:guitarbar/audio/sound_engine.dart';
import 'package:guitarbar/core/score/practice_state.dart';
import 'package:guitarbar/core/score/score_files.dart';
import 'package:guitarbar/core/score/score_ir.dart';
import 'package:guitarbar/core/score/score_repository.dart';
import 'package:guitarbar/data/database.dart';
import 'package:guitarbar/state/theme_settings.dart';
import 'package:guitarbar/state/shortcut_settings.dart';
import 'package:guitarbar/state/tuning_jump.dart';
import 'package:guitarbar/state/tuning_state.dart';
import 'package:provider/provider.dart';
import 'package:record/record.dart' show RecordConfig;
import 'package:guitarbar/ui/scores/score_detail_page.dart';
import 'package:guitarbar/ui/scores/source_viewer.dart';
import 'package:guitarbar/ui/scores/tab_view.dart';
import 'package:guitarbar/ui/theme.dart';
import 'package:image/image.dart' as img;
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

/// 记录"打开 PDF 曲谱时的识别预填"调用次数的仓库（测试用）：write =
/// true 时模拟识别成功，写回调弦（DADGAD）与速度 96。
class _PrefillRepo extends ScoreRepository {
  _PrefillRepo(super.db, super.files);

  var calls = 0;
  bool write = false;

  @override
  Future<bool> tryPrefillSheetMeta(int id) async {
    calls++;
    if (!write) return false;
    await updateTuning(id, 'D2,A2,D3,G3,A3,D4');
    await updateBpm(id, 96);
    return true;
  }
}

/// AB 干录（V1.4 3.1）的录音器替身：纯同步落盘（testWidgets 的假异步区
/// 里真实异步文件 IO 不会推进），文件写成合法 WAV 头以便对照列表。
class _StubRecorder implements AbRecorder {
  final errCtrl = StreamController<Object>.broadcast();
  final endCtrl = StreamController<AbRecording?>.broadcast();

  bool started = false;
  int stops = 0;
  String? startedDir;
  final Map<String, int> durations = {}; // 文件名 → 时长毫秒
  AbRecording? nextStop;

  AbRecording? get file => _file;
  AbRecording? _file;

  @override
  Future<File> start(String directory, {String? deviceId}) async {
    started = true;
    startedDir = directory;
    // 真录音器会在目录不存在时自建，替身保持同契约。
    Directory(directory).createSync(recursive: true);
    final f = File(
        '$directory${Platform.pathSeparator}ab_20261214_120000_000.wav');
    f.writeAsBytesSync(_stubWav());
    durations[f.path.split(Platform.pathSeparator).last] = 11000;
    _file = AbRecording(f, 11000, 48000);
    return f;
  }

  @override
  Future<AbRecording?> stop() async {
    if (!started) return null;
    started = false;
    stops++;
    return nextStop ?? _file;
  }

  @override
  Future<({Int16List samples, int sampleRate})> readForPlayback(
      String path) async {
    if (!File(path).existsSync()) throw StateError('文件不存在');
    return (samples: Int16List(441), sampleRate: 44100);
  }

  @override
  Future<List<AbRecording>> listRecordings(String directory) async {
    final dir = Directory(directory);
    if (!dir.existsSync()) return const [];
    final out = <AbRecording>[];
    for (final f in dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.wav'))
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path))) {
      final name = f.path.split(Platform.pathSeparator).last;
      out.add(AbRecording(f, durations[name] ?? 0, 48000));
    }
    return out;
  }

  @override
  Future<void> pruneOld(String directory, {int keep = 3}) async {
    final list = await listRecordings(directory);
    for (final r in list.skip(keep)) {
      try {
        r.file.deleteSync();
        durations.remove(r.file.path.split(Platform.pathSeparator).last);
      } catch (_) {}
    }
  }

  @override
  Future<void> deleteRecording(String path) async {
    final f = File(path);
    if (f.existsSync()) f.deleteSync();
  }

  /// 在录音目录里预置一条旧名字草稿（配额用例用），并登记时长供对照。
  void seed(Directory recDir, String name, {int durationMs = 9000}) {
    Directory(recDir.path).createSync(recursive: true);
    File(p.join(recDir.path, name)).writeAsBytesSync(_stubWav());
    durations[name] = durationMs;
  }

  @override
  Stream<Object> get errors => errCtrl.stream;

  @override
  Stream<AbRecording?> get deviceEnded => endCtrl.stream;

  @override
  Future<Stream<Uint8List>> Function(RecordConfig config)?
      get recordStreamForTest => null;

  @override
  set recordStreamForTest(
      Future<Stream<Uint8List>> Function(RecordConfig config)? value) {}
}

/// 44 字节 WAV 头 + 少量 data 的最小合法文件（对照列表只认头）。
Uint8List _stubWav() {
  final out = Uint8List(44 + 16);
  final bd = out.buffer.asByteData();
  void ascii(int off, String s) {
    for (var i = 0; i < s.length; i++) {
      out[off + i] = s.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  bd.setUint32(4, 36 + 16, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little);
  bd.setUint16(22, 1, Endian.little);
  bd.setUint32(24, 48000, Endian.little);
  bd.setUint32(28, 96000, Endian.little);
  bd.setUint16(32, 2, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bd.setUint32(40, 16, Endian.little);
  return out;
}

/// loadPcm 逐次闸门的引擎替身：第 n 次（0 基）装载等 [pcmGates] 里
/// 第 n 个放行，未登记的直接放行——"装载期间停止/离开"类用例用它把
/// 时序停在装载中途。
class _GateRecEngine extends FakeEngine {
  final List<Completer<void>> pcmGates = [];

  @override
  Future<AudioSource> loadPcm(Int16List samples) async {
    final i = loadCount; // 本次调用是第几次装载（super 里才自增）
    final src = await super.loadPcm(samples);
    if (i < pcmGates.length) await pcmGates[i].future;
    return src;
  }
}

/// 1x1 合法 PNG（页图占位；坏图会让 Image.file 解码报错干扰断言）。
const _pagePngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

class _TreeHost extends StatelessWidget {
  const _TreeHost({required this.detail});
  final Widget detail;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Builder(
        builder: (ctx) => Center(
          child: ElevatedButton(
            onPressed: () => Navigator.of(ctx).push(
                MaterialPageRoute(builder: (_) => detail)),
            child: const Text('打开曲谱'),
          ),
        ),
      ),
    );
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
    await openTools(tester);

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
    await openTools(tester);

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
        int id,
        Directory tmp,
      })> pumpLoopPage(WidgetTester tester,
      {Future<ByteData> Function(String)? sampleLoader,
      AppDatabase? db,
      Completer<void>? startDeviceGate,
      Completer<void>? ksLoadGate,
      // 非曲谱文件来源（图片）同时带有谱面数据：页面会并排显示查看器。
      String sourceType = 'gtp',
      bool withPageImage = false,
      // 预置的本曲练琴状态 JSON（现场记忆恢复用例直接注入）。
      String? practiceStateJson,
      // 覆盖默认 4 小节四分音符谱（无可演奏音符等特殊谱面的用例）。
      ScoreIr? irOverride,
      // 本曲节拍器（BPM 胶囊用例注入假引擎）。
      MetronomeEngine? metronome,
      // AB 干录（V1.4 3.1）：录音器与回听引擎替身注入。
      AbRecorder? recorder,
      SoundEngine? recSound})
      async {
    final dbUsed = db ?? AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      dbUsed.close();
    });
    final ir = irOverride ??
        ScoreIr(
            // 图片来源的谱没有原文件可重新解析：版本写成当前版本，页面就不会
            // 触发重新解析。
            version: sourceType == 'gtp' ? 1 : irParserVersion,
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
    // 复用同一 db 再开页时沿用已插入的曲谱行（模拟"重开同一首曲谱"）。
    final existing = await (dbUsed.select(dbUsed.scores)
          ..where((s) => s.title.equals('AB谱')))
        .getSingleOrNull();
    final id = existing?.id ??
        await dbUsed.into(dbUsed.scores).insert(ScoresCompanion.insert(
            title: 'AB谱',
            sourceType: sourceType,
            sourcePath: '',
            irJson: Value(jsonEncode(ir.toJson()))));
    if (practiceStateJson != null && existing == null) {
      await (dbUsed.update(dbUsed.scores)..where((s) => s.id.equals(id)))
          .write(ScoresCompanion(
              practiceStateJson: Value(practiceStateJson)));
    }
    if (withPageImage) {
      Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
      File(p.join(tmp.path, '$id', 'page-001.png')).writeAsBytesSync(base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    }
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
          ChangeNotifierProvider(
              create: (_) => ShortcutSettings(dbUsed)..load()),
        ],
        child: MaterialApp(
            theme: GuitarBarTheme.light(),
            home: ScoreDetailPage(
                scoreId: id,
                repoFactory: () =>
                    ScoreRepository(dbUsed, ScoreFiles(tmp)),
                players: (sample: samplePlayer, ks: ksPlayer),
                metronome: metronome,
                recorder: recorder,
                recSound: recSound))));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    return (
      sampleEngine: sampleEngine,
      sample: samplePlayer,
      ksEngine: ksEngine,
      ks: ksPlayer,
      id: id,
      tmp: tmp,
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
    await openTools(tester);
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
    await openTools(tester);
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
    await openTools(tester);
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

  testWidgets('曲谱播放音量在工具翼里：打开时读已存的音量，滑杆调整即时生效并保存',
      (tester) async {
    // 2026-12-08 用户需求：音量要在曲谱页里随时可调，不放设置页。12-10
    // 播放条重设计后：音量是工具翼里的横向滑杆，展开工具翼即可调。
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'scoreVolume', value: '0.300'));
    final p = await pumpLoopPage(tester, db: db);
    expect(p.sample.volume, closeTo(0.3, 1e-9));
    expect(p.ks.volume, closeTo(0.3, 1e-9), reason: '合成音色兜底路径同样生效');
    final volumeSlider = find.byKey(const Key('playbar-volume'));
    // 工具翼默认收起（占位仍在树里，但透明且不响应点击）。
    expect(drawerOpacity(tester), 0.0);
    final slider0 = tester.getRect(volumeSlider);
    await tester.tapAt(slider0.center);
    await tester.pumpAndSettle();
    expect(p.sample.volume, closeTo(0.3, 1e-9),
        reason: '工具翼收起时点滑杆所在位置不调音量');
    await openTools(tester);

    // 已存 30%：工具翼显示百分比，滑杆可调。
    expect(volumeSlider, findsOneWidget);
    expect(find.text('30%'), findsOneWidget);
    final slider = tester.getRect(volumeSlider);
    // 点在滑杆靠右（约 90%）处：音量变大，百分比随之更新，两个播放器都
    // 跟随，并保存下来。
    await tester.tapAt(Offset(slider.left + slider.width * 0.9, slider.center.dy));
    await tester.pumpAndSettle();
    expect(volumeSlider, findsOneWidget, reason: '调整后工具翼保持展开');
    expect(p.sample.volume, inInclusiveRange(0.6, 1.0));
    expect(p.ks.volume, p.sample.volume);
    expect(find.text('30%'), findsNothing);
    final saved = await (db.select(db.settings)
          ..where((t) => t.key.equals('scoreVolume')))
        .getSingleOrNull();
    // 保存时保留三位小数。
    expect(double.parse(saved!.value), closeTo(p.sample.volume, 0.001),
        reason: '音量要保存，下次打开仍在');
  });

  testWidgets('停止态设好 AB 后开启渐进提速，再点播放：渐进保持开启，从 A 点按 0.75x 起播',
      (tester) async {
    // 12-03 用户实测：未播放时设置 AB、打开渐进、点播放 → 渐进被关闭了
    // （渐进状态被记在了备用的合成音色播放器上，而起播走采样播放器）。
    final p = await pumpLoopPage(tester);
    await openTools(tester);
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    // 开启渐进（工具翼里的"渐进"切换钮）。
    await tester.tap(find.byKey(const Key('playbar-progressive')));
    await tester.pumpAndSettle();
    expect(p.sample.progressiveOn, isTrue,
        reason: '渐进状态应设在将要起播的采样播放器上');
    expect(p.sample.rate, 0.75);
    expect(p.ks.progressiveOn, isTrue, reason: '合成音色兜底路径保持一致');
    expect(p.ks.rate, 0.75);
    // 岛上的工具翼入口显示实际速度，并带闪电标记。
    expect(find.descendant(of: find.byTooltip('练琴工具'), matching: find.text('0.75x')), findsOneWidget, reason: '开启态工具翼入口显示当前速度',
    );
    expect(find.byIcon(Icons.bolt), findsNWidgets(2), reason: '岛上与工具翼各一个闪电');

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
    await tester.tap(find.byKey(const Key('playbar-progressive')));
    await tester.pumpAndSettle();
    expect(p.sample.progressiveOn, isFalse);
    await tester.tap(find.byKey(const Key('playbar-progressive')));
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
    await openTools(tester);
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
    await openTools(tester);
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
    // 而变灰不能点，速度步进器又被渐进锁住——既关不掉渐进也调不了倍速。
    final p = await pumpLoopPage(tester);
    await openTools(tester);
    // 停止态设好 AB 并开启渐进，点播放。
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('playbar-progressive')));
    await tester.pumpAndSettle();
    expect(p.sample.progressiveOn, isTrue);
    // 开启提示条会在播放条上方停留 2 秒并挡住按钮——等它消失。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    expect(find.text('渐进接管中'), findsOneWidget,
        reason: '渐进开启期间速度步进器锁定');

    // 清除 AB 段（再点一下 A 清掉 A 点）：渐进应一并关闭，倍速恢复可调。
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, isNull);
    expect(p.sample.progressiveOn, isFalse, reason: 'AB 不成段时渐进应关闭');
    expect(p.ks.progressiveOn, isFalse);
    expect(find.text('渐进接管中'), findsNothing,
        reason: '速度步进器恢复可调');
    // 速度保持在关闭时的数值，不跳变。
    expect(p.sample.rate, 0.75);
  });

  // —— 灵动岛播放条（2026-12-10 重设计）与页面的联调 ——

  testWidgets('工具翼展开时点音符：只插针，工具翼不收起', (tester) async {
    final p = await pumpLoopPage(tester);
    await openTools(tester);
    // 第 0 小节 beat 2 的音（谱面 2s）的**实际渲染位置**（lastFlow，与
    // paint 同源）。谱面未滚动，加上谱面左上角即屏幕坐标。
    final f = TabViewDebug.lastFlow.firstWhere(
      (e) => e.mIdx == 0 && e.note.beat == 2,
    );
    final origin = tester.getTopLeft(find.byType(TabView));
    await tester.tapAt(origin + Offset(f.x, f.y));
    await tester.pumpAndSettle();
    expect(
      p.sample.pendingSeek,
      closeTo(2, 1e-6),
      reason: '停止态点音符 = 只插针，落在该音的位置',
    );
    expect(drawerOpacity(tester), 1.0, reason: '点音符不收起工具翼');
    expect(p.sample.playing, isFalse, reason: '停止态点音符不起播');
  });

  testWidgets('工具翼展开时点谱面空白 / 谱面外的空白：收起工具翼，不插针', (tester) async {
    final p = await pumpLoopPage(tester);
    await openTools(tester);
    // 谱面右缘的页边距空白（不在任何小节的横向范围内）。
    final score = tester.getRect(find.byType(TabView));
    await tester.tapAt(Offset(score.right - 4, score.top + 60));
    await tester.pumpAndSettle();
    expect(drawerOpacity(tester), 0.0, reason: '点谱面空白收起工具翼');
    expect(p.sample.pendingSeek, isNull, reason: '点空白不插针');

    // 谱面之外：调弦信息条右侧的空白（不在 TabView 里）。
    await openTools(tester);
    expect(drawerOpacity(tester), 1.0);
    await tester.tapAt(Offset(score.right - 4, score.top - 12));
    await tester.pumpAndSettle();
    expect(drawerOpacity(tester), 0.0, reason: '点谱面之外的空白也收起');

    // 标题栏空白（左侧没有返回键的位置）。
    await openTools(tester);
    final bar = tester.getRect(find.byType(AppBar));
    await tester.tapAt(Offset(bar.left + 30, bar.center.dy));
    await tester.pumpAndSettle();
    expect(drawerOpacity(tester), 0.0, reason: '点标题栏空白也收起');
  });

  testWidgets('工具翼展开时单击查看器：先收起工具翼，不进入沉浸态', (tester) async {
    // 宽屏下谱面和查看器并排，查看器可以直接点到。
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await pumpLoopPage(tester, sourceType: 'image', withPageImage: true);
    expect(find.byType(SourceViewer), findsOneWidget);

    await openTools(tester);
    expect(drawerOpacity(tester), 1.0);
    // 单击查看器（单击与双击共存，须等双击超时窗口放行）。
    await tester.tap(find.byType(SourceViewer));
    await tester.pump();
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(drawerOpacity(tester), 0.0, reason: '这一次单击只收起工具翼');
    expect(find.byType(AppBar), findsOneWidget, reason: '不进入沉浸态：标题栏还在');

    // 工具翼已经收起：再单击才进入沉浸态。
    await tester.tap(find.byType(SourceViewer));
    await tester.pump();
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsNothing, reason: '第二次单击进入沉浸态');
  });

  testWidgets('回 A 点钮：停止态从 A 起播，播放中回到 A 重新开始循环', (tester) async {
    final p = await pumpLoopPage(tester);
    await openTools(tester);
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();

    // 停止态：等同 AB 优先的起播规则，直接从 A 起播（测试里打点关，无预备拍）。
    await tester.tap(find.byIcon(Icons.replay));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 50);
    p.sample.onTick();
    expect(
      p.sample.positionSeconds.value,
      closeTo(4.05, 1e-5),
      reason: '从 A 点 4s 起播',
    );

    // 播到 8s 后回 A：位置回到 A 点并继续推进。
    p.sampleEngine.engineTimeValue = const Duration(seconds: 4);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(8, 1e-4));
    await tester.tap(find.byIcon(Icons.replay));
    await tester.pumpAndSettle();
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 4050);
    p.sample.onTick();
    expect(
      p.sample.positionSeconds.value,
      closeTo(4.05, 1e-4),
      reason: '播放中回 A 点：回到 4s 重新开始循环',
    );
  });

  testWidgets('暂停中回 A 点后，再暂停、点播放：从暂停位置继续，不再从 A 打预备拍',
      (tester) async {
    final p = await pumpLoopPage(tester);
    p.sample.tickMode = TickMode.full;
    p.sample.countInOnLoops = false;
    // 起播（预备拍 4 秒后音乐从 0s 起），播到谱面 6s。
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    p.sampleEngine.engineTimeValue = const Duration(seconds: 10);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(6, 1e-5));
    await tester.tap(find.byIcon(Icons.pause));
    await tester.pumpAndSettle();

    // 暂停中设好 AB，点回 A：打一小节预备拍后从 A（4s）起。
    await openTools(tester);
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.replay));
    await tester.pumpAndSettle();
    p.sampleEngine.engineTimeValue = const Duration(seconds: 14);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(4, 1e-5),
        reason: '回 A：预备拍期间播放头停在 A 点');
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 14500);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(4.5, 1e-4));

    // 再暂停、点播放：回 A 已经用掉了"AB 改过"的标记，这次是普通恢复，
    // 从暂停位置（4.5s）直接继续，不再打预备拍。
    await tester.tap(find.byIcon(Icons.pause));
    await tester.pumpAndSettle();
    p.sampleEngine.engineTimeValue = const Duration(seconds: 15);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 15100);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(4.6, 1e-4),
        reason: '应从暂停位置 4.5s 继续推进，而不是停回 A 点打预备拍');
  });

  testWidgets('停止态：点音符后岛上的时间跟着插针走；播放过一次后进度线也能定位',
      (tester) async {
    final p = await pumpLoopPage(tester);
    // 点第 0 小节 beat 2 的音（谱面 2s）：只插针，不起播。
    final f = TabViewDebug.lastFlow
        .firstWhere((e) => e.mIdx == 0 && e.note.beat == 2);
    final origin = tester.getTopLeft(find.byType(TabView));
    await tester.tapAt(origin + Offset(f.x, f.y));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isFalse);
    expect(find.text('0:02'), findsOneWidget,
        reason: '停止态点音符后，岛上的时间跟着插针走');

    // 播放一次再停止（这之后曲谱时长才可知），进度线就能定位：点中点 =
    // 从一半处起播。时长 = 16 拍（tempo 60）+ 1.2s 尾音；测试里打点关，
    // 没有预备拍。
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.stop));
    await tester.pumpAndSettle();
    expect(find.text('0:00'), findsOneWidget, reason: '停止后回到开头');
    await tester.tapAt(const Offset(400, 595));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue, reason: '停止态点进度线即从该处起播');
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 50);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(17.2 / 2 + 0.05, 0.2));
  });

  testWidgets('没设 AB 段时，回放钮 = 整曲从头重播（停止态 / 播放中 / 暂停中）',
      (tester) async {
    final p = await pumpLoopPage(tester);
    p.sample.tickMode = TickMode.full; // 起播 / 重播都先打一小节预备拍（4 秒）
    // 停止态：插针在谱面 8s 也不管，从曲首起播。
    await p.sample.seekToSecond(8);
    await tester.tap(find.byIcon(Icons.replay));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 4050);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(0.05, 1e-5),
        reason: '预备拍之后从曲首起，而不是从插针所在的 8s');

    // 播到谱面 6s 后点回放：先打一小节预备拍（播放头停在曲首），再从头起。
    p.sampleEngine.engineTimeValue = const Duration(seconds: 10);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(6, 1e-5));
    await tester.tap(find.byIcon(Icons.replay));
    await tester.pumpAndSettle();
    p.sampleEngine.engineTimeValue = const Duration(seconds: 12);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, 0, reason: '预备拍期间播放头停在曲首');
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 14500);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(0.5, 1e-4),
        reason: '预备拍结束后从曲首重新开始');

    // 暂停中点回放：恢复播放，同样先打一小节预备拍再从曲首起。
    await tester.tap(find.byIcon(Icons.pause));
    await tester.pumpAndSettle();
    expect(p.sample.paused, isTrue);
    final mark = p.sampleEngine.scheduleLog.length;
    p.sampleEngine.engineTimeValue = const Duration(seconds: 16);
    await tester.tap(find.byIcon(Icons.replay));
    await tester.pumpAndSettle();
    expect(p.sample.paused, isFalse, reason: '应已恢复播放');
    p.sampleEngine.engineTimeValue = const Duration(seconds: 17);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, 0, reason: '预备拍期间播放头停在曲首');
    // 预备拍 4 声排在 16~19s，曲首的打点与音符在 20s 同刻。
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 18600);
    p.sample.onTick();
    final added = addedAts(p.sampleEngine, mark);
    expect(added.where((t) => (t - 20).abs() < 1e-5).length,
        greaterThanOrEqualTo(2),
        reason: '预备拍结束后从曲首开始 added=$added');
    p.sampleEngine.engineTimeValue = const Duration(milliseconds: 20500);
    p.sample.onTick();
    expect(p.sample.positionSeconds.value, closeTo(0.5, 1e-4),
        reason: '从曲首继续推进');
  });

  testWidgets('工具翼的清除钮：A、B 一起清掉，渐进随之关闭', (tester) async {
    final p = await pumpLoopPage(tester);
    await openTools(tester);
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('playbar-progressive')));
    await tester.pumpAndSettle();
    expect(p.sample.progressiveOn, isTrue);

    await tester.tap(find.byKey(const Key('playbar-clear-loop')));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, isNull);
    expect(p.sample.loopB, isNull);
    expect(p.ks.loopA, isNull, reason: '两个播放器同步清除');
    expect(p.sample.progressiveOn, isFalse, reason: '渐进依赖 AB 循环，一并关闭');
  });

  testWidgets('拖动灵动岛到左下角：立即换边并记住，重开曲谱仍停在左侧', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db);
    final island = find.byKey(const Key('playbar-island'));
    final before = tester.getRect(island);
    expect(800 - before.right, closeTo(16, 0.5), reason: '默认停在右下角');
    final travel = 800 - before.width - 32;
    await tester.drag(island, Offset(-travel * 0.5, 0));
    await tester.pumpAndSettle();
    expect(tester.getRect(island).left, closeTo(16, 0.5), reason: '吸到左下角');
    final saved = await (db.select(db.settings)
          ..where((t) => t.key.equals('playBarCorner')))
        .getSingleOrNull();
    expect(saved?.value, 'left', reason: '停靠角写进设置表');

    // 关掉页面再打开（新建页面状态）：从设置表读回停靠角。
    await tester.pumpWidget(const SizedBox());
    await pumpLoopPage(tester, db: db);
    expect(tester.getRect(island).left, closeTo(16, 0.5), reason: '重开曲谱仍停在左下角');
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

  /// 建 PDF 曲谱行 + 页图（无 IR：查看器独占），返回 id。
  Future<int> insertPdfRow(AppDatabase db, Directory tmp,
      {String? tuning, int? capo, int? bpm, int pages = 1}) async {
    final id = await db.into(db.scores).insert(ScoresCompanion.insert(
        title: 'PDF谱',
        sourceType: 'pdf',
        sourcePath: '',
        tuning: Value(tuning),
        capo: Value(capo),
        bpm: Value(bpm)));
    Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
    for (var i = 1; i <= pages; i++) {
      File(p.join(tmp.path, '$id', 'page-00$i.png'))
          .writeAsBytesSync(base64Decode(_pagePngBase64));
    }
    return id;
  }

  /// 胶囊里小圆点的当前颜色（节拍变色断言用）。
  Color bpmDotColor(WidgetTester t) =>
      (t.widget<Container>(find.byKey(const Key('bpm-dot'))).decoration
              as BoxDecoration)
          .color!;

  Future<void> pumpDetail(WidgetTester tester, AppDatabase db, Directory tmp,
          int id,
          {TuningState? tuning,
          TuningJump? jump,
          MetronomeEngine? metronome,
          ScoreRepository Function()? repoFactory,
          ThemeSettingsState? themeState,
          ThemeData? appTheme}) =>
      tester.pumpWidget(MultiProvider(
        providers: [
          if (tuning != null)
            ChangeNotifierProvider<TuningState>.value(value: tuning)
          else
            ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
          if (themeState != null)
            ChangeNotifierProvider<ThemeSettingsState>.value(value: themeState)
          else
            ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
          ChangeNotifierProvider(create: (_) => ShortcutSettings(db)..load()),
          if (jump != null)
            ChangeNotifierProvider<TuningJump>.value(value: jump)
          else
            ChangeNotifierProvider(create: (_) => TuningJump()),
        ],
        child: MaterialApp(
          theme: appTheme ?? GuitarBarTheme.light(),
          home: ScoreDetailPage(
              // 同 id 才复用页面状态；换曲谱重开必须重建（否则胶囊/预填
              // 读的还是上一首的行）。
              key: ValueKey(id),
              scoreId: id,
              repoFactory: repoFactory ?? () => ScoreRepository(db, ScoreFiles(tmp)),
              metronome: metronome),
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

  // —— 练琴现场记忆与第 3 行分段书签（V1.4 2.2）——

  /// 预置好现场状态的书签用例页：倍速 0.95、A=4、B=12（tempo 60，
  /// 谱面秒 = 拍序号；段落标签 = m2–3）。
  Future<
      ({
        FakeEngine sampleEngine,
        SampleScorePlayer sample,
        FakeEngine ksEngine,
        ScorePlayer ks,
        int id,
        Directory tmp,
      })> pumpWithAb(WidgetTester tester, {AppDatabase? db}) async {
    final p = await pumpLoopPage(tester, db: db);
    await openTools(tester);
    await tester.tap(find.descendant(
        of: find.byKey(const Key('playbar-drawer')),
        matching: find.byIcon(Icons.remove)));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    return p;
  }

  Future<void> saveNamedBookmark(WidgetTester tester, String name) async {
    await tester.tap(find.byKey(const Key('bookmark-add')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), name);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
  }

  testWidgets('练琴现场记忆：改倍速与 AB、挪插针后离开页面，重开全部恢复',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final p = await pumpLoopPage(tester, db: db);
    await openTools(tester);
    final minus = find.descendant(
        of: find.byKey(const Key('playbar-drawer')),
        matching: find.byIcon(Icons.remove));
    for (var i = 0; i < 5; i++) {
      await tester.tap(minus);
      await tester.pumpAndSettle();
    }
    expect(p.sample.rate, 0.75);
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(6);
    // 离开详情页：立即写一次现场记忆（不等防抖）。
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    final saved = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(saved.lastRate, 0.75);
    expect(saved.lastLoopA, 4.0);
    expect(saved.lastLoopB, 12.0);
    expect(saved.lastPosSeconds, 6.0);

    // 重开同一首：倍速、AB、插针位置全部恢复。
    final p2 = await pumpLoopPage(tester, db: db);
    expect(p2.sample.rate, 0.75);
    expect(p2.sample.loopA, 4.0);
    expect(p2.sample.loopB, 12.0);
    expect(p2.sample.pendingSeek, 6.0, reason: '插针恢复到上次位置');
  });

  testWidgets('没设 AB 段：不记以往位置，重开从头播（2026-12-16 用户定）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final p = await pumpLoopPage(tester, db: db);
    // 挪插针到 6s 但不起 AB：离开后位置不应被记录。
    await p.sample.seekToSecond(6);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    final saved = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(saved.lastPosSeconds, isNull, reason: '无 AB 不记位置');
    // 重开：插针不恢复（从头）。
    final p2 = await pumpLoopPage(tester, db: db);
    expect(p2.sample.pendingSeek, isNull, reason: '重开从头播');
  });

  testWidgets('快捷键绑定可改：改 play 键后旧键失效、新键生效（2026-12-16）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final p = await pumpLoopPage(tester, db: db);
    final sc =
        tester.element(find.byType(ScoreDetailPage)).read<ShortcutSettings>();
    await sc.rebind(ScoreShortcut.play, LogicalKeyboardKey.keyP);
    await tester.pumpAndSettle();
    // 旧键空格不再触发播放。
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(p.sample.playing, isFalse, reason: '空格已解绑');
    // 新键 P 触发播放。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue, reason: '新绑定生效');
  });

  testWidgets('现场记忆合理性检查：位置 / B 点超出总时长则丢弃，其余恢复',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    // 直接预置一份超长的现场记忆（模拟曲谱被重新解析变短）。
    final p = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: jsonEncode({
          'lastRate': 0.8,
          'lastLoopA': 4,
          'lastLoopB': 100,
          'lastPosSeconds': 999,
        }));
    // 总时长 = 16 拍（tempo 60）+ 1.2s 尾音 = 17.2s。
    expect(p.sample.rate, 0.8, reason: '倍速正常恢复');
    expect(p.sample.loopA, 4.0, reason: '范围内的 A 点恢复');
    expect(p.sample.loopB, isNull, reason: '超总时长的 B 点丢弃');
    expect(p.sample.pendingSeek, isNull, reason: '超总时长的位置丢弃');
  });

  testWidgets('分段书签：保存（默认名 = 小节范围）、点击立即应用 AB 与倍速并定位 A 点',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final p = await pumpWithAb(tester, db: db);
    expect(find.byKey(const Key('bookmark-add')), findsOneWidget);
    await tester.tap(find.byKey(const Key('bookmark-add')));
    await tester.pumpAndSettle();
    // 默认名 = 段落小节范围（B 点落在 m4 开头不算入段 → m2–3）。
    final field = find.byType(TextField);
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, 'm2–3');
    await tester.enterText(field, '前奏');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('前奏'), findsOneWidget);
    expect(find.textContaining('m2–3 · 0.95x'), findsOneWidget,
        reason: '胶囊小字 = 小节范围 + 倍速');

    // 改倍速与 AB 后点书签：AB、倍速立即变回书签的值，插针到 A 点。
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, isNull, reason: '再点 A 先清除');
    await p.sample.seekToSecond(0);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, 0.0);
    await tester.tap(find.descendant(
        of: find.byKey(const Key('playbar-drawer')),
        matching: find.byIcon(Icons.add)));
    await tester.pumpAndSettle();
    expect(p.sample.rate, 1.0);
    await tester.tap(find.byKey(const Key('bookmark-pill-前奏')));
    await tester.pumpAndSettle();
    expect(p.sample.loopA, 4.0);
    expect(p.sample.loopB, 12.0);
    expect(p.sample.rate, 0.95, reason: '倍速立即变成书签快照');
    expect(p.sample.pendingSeek, 4.0, reason: '插针定位到 A 点');
  });

  testWidgets('分段书签最多 4 个：第 5 个加不进去', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpWithAb(tester, db: db);
    for (var i = 1; i <= 4; i++) {
      expect(find.byKey(const Key('bookmark-add')), findsOneWidget,
          reason: '存第 $i 个时还能加');
      await saveNamedBookmark(tester, '段落$i');
    }
    expect(find.byKey(const Key('bookmark-add')), findsNothing,
        reason: '已存满 4 个，入口隐藏');
    expect(find.byKey(const Key('bookmark-pill-段落1')), findsOneWidget);
    expect(find.byKey(const Key('bookmark-pill-段落4')), findsOneWidget);
  });

  testWidgets('分段书签删除与重命名：× 删除生效；长按重命名生效', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpWithAb(tester, db: db);
    await saveNamedBookmark(tester, '前奏');
    expect(find.byKey(const Key('bookmark-pill-前奏')), findsOneWidget);

    // 长按 → 重命名。
    await tester.longPress(find.byKey(const Key('bookmark-pill-前奏')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '间奏');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bookmark-pill-间奏')), findsOneWidget);
    expect(find.byKey(const Key('bookmark-pill-前奏')), findsNothing);

    // 点 × → 删除。
    await tester.tap(find.byKey(const Key('bookmark-del-间奏')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bookmark-pill-间奏')), findsNothing);
  });

  testWidgets('书签与倍速 / AB 互不覆盖：重开后书签、倍速、插针都在', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final p = await pumpWithAb(tester, db: db);
    await saveNamedBookmark(tester, '前奏');
    // 书签存好后再改倍速与 AB：写回同一份练琴状态，不能互相冲掉。
    await tester.tap(find.descendant(
        of: find.byKey(const Key('playbar-drawer')),
        matching: find.byIcon(Icons.add)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(0);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    final p2 = await pumpLoopPage(tester, db: db);
    expect(find.byKey(const Key('bookmark-pill-前奏')), findsOneWidget,
        reason: '书签没有被现场记忆写回冲掉');
    expect(p2.sample.rate, 1.0, reason: '倍速恢复为离开时的值');
    expect(p2.sample.loopA, 0.0);
    expect(p2.sample.loopB, 12.0);
  });

  testWidgets('快捷键：空格 / R / S / [ ] / - = / M / F / Esc', (tester) async {
    final p = await pumpLoopPage(tester);
    // 空格播放、再按暂停。
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(p.sample.paused, isTrue);
    // R：回 A 重播（无 AB 段 = 从头）。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    // S：停止归零。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.pumpAndSettle();
    expect(p.sample.playing, isFalse);
    // [ ]：插针位置设 A / B；[ 再按一次清除。
    await p.sample.seekToSecond(4);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
    await tester.pumpAndSettle();
    expect(p.sample.loopA, 4.0);
    await p.sample.seekToSecond(12);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await tester.pumpAndSettle();
    expect(p.sample.loopB, 12.0);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
    await tester.pumpAndSettle();
    expect(p.sample.loopA, isNull, reason: '再按 [ 清除 A 点');
    // = / -：倍速 ±0.05。
    await tester.sendKeyEvent(LogicalKeyboardKey.equal);
    await tester.pumpAndSettle();
    expect(p.sample.rate, 1.05);
    await tester.sendKeyEvent(LogicalKeyboardKey.minus);
    await tester.pumpAndSettle();
    expect(p.sample.rate, 1.0);
    // M：打点三档（默认关 → 仅视觉）。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
    await tester.pumpAndSettle();
    expect(p.sample.tickMode, TickMode.visual);
    // F：沉浸切换（GTP 标题栏消失 / 恢复）。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
    // Esc：优先收起工具翼。
    await openTools(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(drawerOpacity(tester), 0.0);
    expect(find.byType(AppBar), findsOneWidget);
    // Esc：沉浸态下先退出沉浸。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
  });

  testWidgets('输入框获得焦点时快捷键不抢按键：空格只输入字符不播放', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final p = await pumpWithAb(tester, db: db);
    // 打开「+ 存当前 AB」命名框，焦点在 TextField 里。
    await tester.tap(find.byKey(const Key('bookmark-add')));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(p.sample.playing, isFalse, reason: '输入框焦点时空格不触发播放');
    expect(find.byType(TextField), findsOneWidget, reason: '对话框还在');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('GTP 沉浸模式：顶栏全屏图标进入；谱面空白点击或 F 键退出', (tester) async {
    await pumpLoopPage(tester);
    // 顶栏全屏入口已移除：用 F 键进入沉浸。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsNothing);
    // 沉浸态播放条默认收成小圆球（2026-12-15 用户需求）。
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
    expect(find.byKey(const Key('playbar-rec')), findsNothing);
    // 点球展开为正常播放条。
    await tester.tap(find.byKey(const Key('immersive-play-ball')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-rec')), findsOneWidget);
    expect(find.byKey(const Key('playbar-drawer-toggle')), findsOneWidget);
    // 向外推岛身过阈值 → 收起回圆球（最终规格无收起钮）。
    await tester.drag(find.byIcon(Icons.drag_indicator), const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
    // 沉浸态点谱面空白：退出沉浸。
    final score = tester.getRect(find.byType(TabView));
    await tester.tapAt(Offset(score.right - 4, score.top + 60));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
    // 工具翼收起时再点谱面空白：进入沉浸。
    await tester.tapAt(Offset(score.right - 4, score.top + 60));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsNothing);
    // F 键退出。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
  });

  // —— 沉浸态圆球 / 自动缩回 / 分级唤醒（2026-12-16 规格）——

  testWidgets('沉浸展开 5 秒无操作自动缩回；开翼期间不缩回，收翼后再计 5 秒',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
    await tester.tap(find.byKey(const Key('immersive-play-ball')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-drawer-toggle')), findsOneWidget);
    // 开工具翼：6 秒也不缩回。
    await openTools(tester);
    await tester.pump(const Duration(seconds: 6));
    expect(find.byKey(const Key('playbar-drawer-toggle')), findsOneWidget);
    // 收翼后重新计 5 秒 → 缩回圆球。
    await openTools(tester);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
    // 再展开：工具翼不带残留（默认关闭）。
    await tester.tap(find.byKey(const Key('immersive-play-ball')));
    await tester.pumpAndSettle();
    expect(drawerOpacity(tester), 0.0);
  });

  testWidgets('圆球态调参键唤醒展开并 5 秒缩回；走带 / 翻页键保持圆球',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    // 调参键 − 唤醒展开。
    await tester.sendKeyEvent(LogicalKeyboardKey.minus);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-drawer-toggle')), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
    // 走带 / 翻页键不展开（播放中用固定 pump，避免 pumpAndSettle 不收敛）。
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
  });

  testWidgets('沉浸圆球：只在底部横向拖，向内过 22% 行程换到对侧角，否则弹回；拖动不展开、轻点展开',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    final ball = find.byKey(const Key('immersive-play-ball'));
    final r0 = tester.getRect(ball);
    expect(r0.right, closeTo(800 - 16, 0.5));
    expect(r0.bottom, closeTo(600 - 16, 0.5));

    // 触摸拖动：竖直方向不动；横向没拖够（< 22% 行程）弹回原角，不展开。
    final g = await tester.startGesture(r0.center);
    await g.moveBy(const Offset(-60, -150));
    await tester.pump();
    final mid = tester.getRect(ball);
    expect(mid.center.dx, closeTo(r0.center.dx - 60, 1.0));
    expect(mid.center.dy, closeTo(r0.center.dy, 1.0), reason: '只横向移动');
    await g.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-rec')), findsNothing,
        reason: '拖动不误触展开');
    expect(tester.getRect(ball).right, closeTo(800 - 16, 0.5));

    // 向内拖过 22% 行程 → 换到左下角。
    final g2 = await tester.startGesture(tester.getCenter(ball));
    await g2.moveBy(const Offset(-200, 0));
    await tester.pump();
    await g2.up();
    await tester.pumpAndSettle();
    final r2 = tester.getRect(ball);
    expect(r2.left, closeTo(16, 0.5));
    expect(r2.bottom, closeTo(600 - 16, 0.5));

    // 轻点仍展开；展开后播放条停在新的角（左下）。
    await tester.tap(ball);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-rec')), findsOneWidget);
    expect(
      tester.getRect(find.byKey(const Key('playbar-island'))).left,
      closeTo(16, 0.5),
    );

    // 外推收起：圆球回到左下角。
    await tester.drag(find.byIcon(Icons.drag_indicator), const Offset(-80, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
    final r3 = tester.getRect(ball);
    expect(r3.left, closeTo(16, 0.5));
    expect(r3.bottom, closeTo(600 - 16, 0.5));
  });

  testWidgets('沉浸圆球：鼠标拖动同样横向换角且不展开；鼠标轻点仍展开',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    final ball = find.byKey(const Key('immersive-play-ball'));
    await tester.drag(ball, const Offset(-200, -100),
        kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-rec')), findsNothing,
        reason: '鼠标拖动不误触展开');
    final r1 = tester.getRect(ball);
    expect(r1.left, closeTo(16, 0.5));
    expect(r1.bottom, closeTo(600 - 16, 0.5));
    // 鼠标按下微抖 4px 仍算点击。
    final click = await tester.startGesture(tester.getCenter(ball),
        kind: PointerDeviceKind.mouse);
    await click.moveBy(const Offset(4, 0));
    await click.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-rec')), findsOneWidget);
  });

  testWidgets('沉浸展开后销毁页面：自动缩回 Timer 不残留、不抛异常',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('immersive-play-ball')));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('用户滚谱立即缩回；Ctrl+滚轮缩放与播放跟页不缩回（2026-12-16）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('immersive-play-ball')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('playbar-drawer-toggle')), findsOneWidget);
    final at = tester.getCenter(find.byType(TabView));
    // Ctrl+滚轮 = 缩放，不缩回。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendEventToBinding(
        PointerScrollEvent(position: at, scrollDelta: const Offset(0, 120)));
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(find.byKey(const Key('playbar-drawer-toggle')), findsOneWidget);
    // 播放中播放头自动跟页（程序动画）不缩回。
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const Key('playbar-drawer-toggle')), findsOneWidget);
    // 用户普通滚轮滚谱 → 立即缩回圆球。
    await tester.sendEventToBinding(
        PointerScrollEvent(position: at, scrollDelta: const Offset(0, 120)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('immersive-play-ball')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('改绑 next 到 PageUp 后 PgUp 真翻页（默认别名不覆盖改绑）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp, pages: 2);
    await pumpDetail(tester, db, tmp, id);
    await tester.pumpAndSettle();
    final sc =
        tester.element(find.byType(ScoreDetailPage)).read<ShortcutSettings>();
    await sc.rebind(ScoreShortcut.next, LogicalKeyboardKey.pageUp);
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
  });

  // —— PDF/图片谱顶栏胶囊与参数卡（V1.4 3.3）——

  testWidgets('PDF 曲谱顶栏胶囊：已设调弦/Capo/BPM 的文案正确', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp,
        tuning: 'D2,A2,D3,G3,A3,D4', capo: 2, bpm: 96);
    await pumpDetail(tester, db, tmp, id);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('DADGAD · Capo 2 ›'), findsOneWidget);
    expect(find.text('96 BPM'), findsOneWidget);
    expect(find.text('设置调弦'), findsNothing);
    expect(find.text('设 BPM'), findsNothing);
  });

  testWidgets('PDF 曲谱未设调弦/速度：灰色提示文案；GTP 谱不显示胶囊', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp);
    await pumpDetail(tester, db, tmp, id);
    await tester.pumpAndSettle();
    expect(find.text('设置调弦'), findsOneWidget);
    expect(find.text('设 BPM'), findsOneWidget);
    expect(find.byKey(const Key('pill-tuning')), findsOneWidget);
    expect(find.byKey(const Key('pill-bpm')), findsOneWidget);

    // GTP 谱保持原样：两个胶囊都不出现。
    final gid = await insertGtp(db);
    await pumpDetail(tester, db, tmp, gid);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pill-tuning')), findsNothing);
    expect(find.byKey(const Key('pill-bpm')), findsNothing);
  });

  testWidgets('参数卡修改调弦/变调夹/速度：写库并刷新胶囊', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp);
    await pumpDetail(tester, db, tmp, id);
    await tester.pumpAndSettle();
    // 点调弦胶囊打开参数卡。
    await tester.tap(find.byKey(const Key('pill-tuning')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('meta-card')), findsOneWidget);
    // 变调夹选 3 品。
    await tester.tap(find.byKey(const Key('meta-capo-dd')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('3 品').last);
    await tester.pumpAndSettle();
    // 调弦选 Standard。
    await tester.tap(find.byKey(const Key('meta-tuning-dd')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Standard').last);
    await tester.pumpAndSettle();
    // 速度输入 108：防抖落库（停手 600ms 后提交）。
    await tester.enterText(find.byType(TextField), '108');
    await tester.pump(const Duration(milliseconds: 700));
    // 三个字段都写进了库。
    final row =
        await (db.select(db.scores)..where((s) => s.id.equals(id))).getSingle();
    expect(row.capo, 3);
    expect(row.bpm, 108);
    expect(row.tuning, 'E2,A2,D3,G3,B3,E4');
    // 胶囊文案随之变化。
    expect(find.textContaining('Standard · Capo 3 ›'), findsOneWidget);
    expect(find.text('108 BPM'), findsOneWidget);
  });

  testWidgets('参数卡调弦面板：默认展开曲谱调弦所在组', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    final tuning = TuningState(db);
    await tuning.load();
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    // DADGAD 属「特殊」组；调音器当前调弦是 Standard（「标准/降调」）。
    final id = await insertPdfRow(db, tmp, tuning: 'D2,A2,D3,G3,A3,D4');
    await pumpDetail(tester, db, tmp, id, tuning: tuning);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pill-tuning')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('meta-tuning-dd')));
    await tester.pumpAndSettle();
    // 特殊组已展开：滚动后必然能滚到 DADGAD 行；若组是折叠的，
    // scrollUntilVisible 滚满次数也找不到、抛错。
    final inList = find.descendant(
        of: find.byType(ListView), matching: find.text('DADGAD'));
    await tester.scrollUntilVisible(inList, 200,
        scrollable: find.byType(Scrollable).first);
    expect(inList, findsOneWidget);
  });

  testWidgets('参数卡调弦面板：新建自定义调弦，保存后写入曲谱', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    final tuning = TuningState(db);
    await tuning.load();
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp);
    await pumpDetail(tester, db, tmp, id, tuning: tuning);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pill-tuning')));
    await tester.pumpAndSettle();
    // 点开分组面板（调音器同款），自定义组头点「新建」。
    await tester.tap(find.byKey(const Key('meta-tuning-dd')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    // 编辑器：命名；默认音高与 Standard 相同会被查重拦下，
    // 新建时默认选中 6 弦，点音名键盘 F 把 E2 改成 F2。
    // .last：参数卡里还有一个 BPM 输入框，编辑器叠在最上层。
    await tester.enterText(find.byType(TextField).last, '我的调弦');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('piano-F')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    // 曲谱写入六音串（音名序列，与预设无关）；面板关闭，参数卡显示新名。
    final row =
        await (db.select(db.scores)..where((s) => s.id.equals(id))).getSingle();
    expect(row.tuning, 'F2,A2,D3,G3,B3,E4');
    expect(tuning.custom.map((t) => t.name), contains('我的调弦'));
    expect(find.text('我的调弦'), findsOneWidget);
  });

  testWidgets('参数卡调弦面板：从曲谱详情新建后取消，无副作用', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    final tuning = TuningState(db);
    await tuning.load();
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp);
    await pumpDetail(tester, db, tmp, id, tuning: tuning);
    await tester.pumpAndSettle();
    final before =
        (await (db.select(db.scores)..where((s) => s.id.equals(id))).getSingle())
            .tuning;
    await tester.tap(find.byKey(const Key('pill-tuning')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('meta-tuning-dd')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    // 改了名称和第 6 弦，然后取消。
    await tester.enterText(find.byType(TextField).last, '临时调弦');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('piano-F')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    // 编辑器已关；没有新增自定义调弦，曲谱调弦没被改。
    expect(find.text('新建调弦'), findsNothing);
    expect(find.text('临时调弦'), findsNothing);
    expect(tuning.custom, isEmpty);
    final row =
        await (db.select(db.scores)..where((s) => s.id.equals(id))).getSingle();
    expect(row.tuning, before);
  });

  testWidgets('参数卡"去调音器照着调"：PDF 曲谱调弦带入调音器会话', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    final tuning = TuningState(db);
    await tuning.load();
    final jump = TuningJump();
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp, tuning: 'D2,A2,D3,G3,A3,D4');
    await pumpDetail(tester, db, tmp, id, tuning: tuning, jump: jump);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('pill-tuning')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('去调音器照着调 ›'));
    await tester.pumpAndSettle();
    expect(jump.scoreId, id, reason: 'TuningJump 会话记下曲谱 id');
    expect(tuning.current.name, 'DADGAD',
        reason: '曲谱调弦带入：命中预设直接选用');
  });

  testWidgets('BPM 胶囊启停节拍器：圆点随节拍变色，空格同效，离开页面自动停止',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final engine = FakeEngine();
    final metro = MetronomeEngine(engine);
    final id = await insertPdfRow(db, tmp, bpm: 96);
    await pumpDetail(tester, db, tmp, id, metronome: metro);
    await tester.pumpAndSettle();
    final p = lightPalette;
    // 停止态：圆点灰。
    expect(bpmDotColor(tester), p.muted);
    // 空格启动（PDF 已设 BPM：空格切节拍器）。节拍器起播后挂 30ms 定时器，
    // 后续只能用 pump 推进（pumpAndSettle 永不稳定）。
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(metro.running, isTrue);
    // 起播即第 1 拍：小节首拍红。
    expect(bpmDotColor(tester), p.negative);
    // 推进 0.7s（96 BPM 一拍 0.625s）→ 第 2 拍琥珀。
    engine.engineTimeValue += const Duration(milliseconds: 700);
    metro.onTick();
    await tester.pump();
    expect(bpmDotColor(tester), p.dataHue);
    // 空格停止。
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(metro.running, isFalse);
    expect(bpmDotColor(tester), p.muted, reason: '停止后圆点回到灰色');
    // 胶囊再点启动，离开页面时自动停止。
    await tester.tap(find.byKey(const Key('pill-bpm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(metro.running, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(metro.running, isFalse, reason: '离开详情页节拍器自动停止');
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开未设置的 PDF 曲谱触发识别预填，成功后胶囊出现；已设置的不触发',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final spy = _PrefillRepo(db, ScoreFiles(tmp))..write = true;
    final id = await insertPdfRow(db, tmp);
    await pumpDetail(tester, db, tmp, id, repoFactory: () => spy);
    await tester.pumpAndSettle();
    expect(spy.calls, 1, reason: '未设置过：打开时识别预填一次');
    expect(find.textContaining('DADGAD'), findsOneWidget,
        reason: '预填成功后调弦胶囊出现');
    expect(find.text('96 BPM'), findsOneWidget, reason: '预填成功后 BPM 胶囊出现');

    // 已设置过速度的：不再触发。
    final spy2 = _PrefillRepo(db, ScoreFiles(tmp));
    final id2 = await insertPdfRow(db, tmp, bpm: 96);
    await pumpDetail(tester, db, tmp, id2, repoFactory: () => spy2);
    await tester.pumpAndSettle();
    expect(spy2.calls, 0, reason: '已设置过：不触发预填');
    expect(find.text('96 BPM'), findsOneWidget);
    expect(find.text('设置调弦'), findsOneWidget);
  });

  testWidgets('PDF 曲谱快捷键翻页：→ / PageDown 下一页，← / PageUp 上一页',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp, pages: 2);
    await pumpDetail(tester, db, tmp, id);
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // —— AB 段干录自检（V1.4 3.1）——
  // 预置练琴状态：A=4、B=12（tempo 60，谱面秒 = 拍序号；4/4 一小节 4s）。
  String abSeedJson({List<Map<String, Object>> recordings = const []}) =>
      jsonEncode({
        'lastLoopA': 4,
        'lastLoopB': 12,
        'recordings': recordings,
      });

  Map<String, Object> seedRec(String name, {int ms = 9000}) => {
        'file': 'recordings/$name',
        'durationMs': ms,
        'loopA': 4.0,
        'loopB': 12.0,
        'createdAt': 1735689600000,
      };

  Future<void> openRecPanel(WidgetTester tester) async {
    await tester.tap(find.byTooltip('自录自检'));
    await tester.pumpAndSettle();
    expect(find.text('AB 段自检'), findsOneWidget);
  }

  testWidgets('完整流程：预备拍 → 到 A 开录（谱声静音）→ 到 B 自动收尾并入库',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    // 用户打点设置 = 关：干录的预备拍要强制出声，收尾恢复。
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        recorder: rec,
        recSound: recSound);
    final volBefore = pg.sample.volume;
    expect(pg.sample.loopA, 4.0, reason: '现场记忆恢复 AB 两点');

    await openRecPanel(tester);
    expect(find.text('开始干录 AB 段'), findsOneWidget);
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('预备拍中…'), findsOneWidget);
    // 预备拍期间：谱声未静音（预备拍要听得见）；打点临时切到声音档；
    // 播放器上的 AB 已摘除（这一次不做循环）。
    expect(pg.sample.volume, volBefore);
    expect(pg.sample.tickMode, TickMode.full,
        reason: '打点设置原本关：干录预备拍强制出声');
    expect(pg.sample.loopA, isNull);
    expect(pg.sample.loopB, isNull);
    expect(rec.started, isFalse, reason: '预备拍期间还没开录');

    // 预备拍何时结束以播放器实际状态为准：推进引擎时钟越过预备拍末尾
    //（4/4、tempo 60、1x：起播点 A=4，预备 4s → 引擎 4s 处音乐起），
    // 收尾回调静音谱声，轮询到播放头 ≥ A 即开录音。
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 4);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(pg.sample.volume, 0, reason: '纯干录：谱面声音静音');
    expect(rec.started, isTrue);
    expect(rec.startedDir, p.join(pg.tmp.path, '${pg.id}', 'recordings'));
    expect(rec.file!.file.existsSync(), isTrue, reason: '录音文件已出现');

    // 播放头到 B 点（12s）：自动收尾。
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 12);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('开始干录 AB 段'), findsOneWidget, reason: '回空闲');
    expect(pg.sample.volume, volBefore, reason: '音量恢复');
    expect(pg.sample.tickMode, TickMode.off, reason: '打点模式恢复用户设置');
    expect(pg.sample.loopA, 4.0, reason: '播放器上的 AB 两点恢复');
    expect(pg.sample.loopB, 12.0);

    // 面板列表出现这条录音；记录写进了练琴状态；文件在 recordings 目录。
    await tester.pumpAndSettle();
    expect(find.textContaining('第 1 条'), findsOneWidget);
    final st = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(st.recordings.length, 1);
    expect(st.recordings.single.loopA, 4.0);
    expect(st.recordings.single.loopB, 12.0);
    expect(st.recordings.single.createdAt, isNotNull);
    final recDir = Directory(p.join(pg.tmp.path, '${pg.id}', 'recordings'));
    expect(recDir.listSync().whereType<File>().length, 1);
  });

  testWidgets('合成音色干录：采样不可用时页面自己打预备拍，KS 从 A 静音起播，到 B 收尾恢复',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    // 用户打点设置 = 关：合成路径的预备拍打点与播放器打点设置无关，
    // 每拍都出声；收尾恢复。
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        sampleLoader: (_) async => throw Exception('采样缺失'),
        recorder: rec,
        recSound: recSound);
    final volBefore = pg.sample.volume;
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('预备拍中…'), findsOneWidget);
    // 降级到合成音色：合成播放器已装载但还没起播（窗口未到）；谱声从
    // 这一刻起就静音（合成路径没有"预备拍期间谱声未响"的保护窗）；
    // 预备拍打点由页面排进引擎：4/4 一小节 4 拍、首拍重音。
    expect(pg.ksEngine.loadCount, 1, reason: '合成音色已装载');
    expect(pg.ks.playing, isFalse, reason: '预备拍期间合成播放器不起播');
    expect(pg.ks.volume, 0, reason: '合成路径谱声从预备拍起就静音');
    expect(pg.sample.volume, 0, reason: '静音同时设到两个播放器');
    expect(recSound.loadCount, 2, reason: '预备拍打点装载重音/强拍 click');
    expect(recSound.scheduleCount, 4, reason: '4/4 一小节 4 个预备拍');
    expect(recSound.keepAlive, isTrue, reason: '预备拍期间设备保持运行');
    expect(rec.started, isFalse, reason: '预备拍期间还没开录');

    // 预备拍窗口结束（A=4 所在小节 4/4、tempo 60、1x = 4s）：合成播放器
    // 从 A 点起播（音量 0 无声），会话轮询到播放头 ≥ A 即开录音。
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 150));
    expect(pg.ks.playing, isTrue, reason: '窗口结束起播合成播放器');
    expect(pg.ksEngine.lastSeek, const Duration(seconds: 4), reason: '从 A 点起播');
    expect(pg.ks.volume, 0, reason: '起播后谱声仍静音');
    pg.ksEngine.positionValue = const Duration(seconds: 4);
    pg.ks.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(rec.started, isTrue, reason: '播放头到 A：开始录音');
    expect(rec.startedDir, p.join(pg.tmp.path, '${pg.id}', 'recordings'));

    // 播放头到 B 点（12s）：自动收尾。
    pg.ksEngine.positionValue = const Duration(seconds: 12);
    pg.ks.onTick();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('开始干录 AB 段'), findsOneWidget, reason: '回空闲');
    expect(pg.ks.playing, isFalse, reason: '收尾停掉合成播放器');
    expect(pg.ks.volume, volBefore, reason: '音量恢复');
    expect(pg.sample.volume, volBefore);
    expect(pg.sample.tickMode, TickMode.off, reason: '打点模式恢复用户设置');
    expect(pg.sample.loopA, 4.0, reason: '播放器上的 AB 两点恢复');
    expect(pg.sample.loopB, 12.0);
    expect(recSound.keepAlive, isFalse, reason: '设备恢复空闲自停');
    expect(rec.stops, 1);

    // 面板列表出现这条录音；记录写进了练琴状态。
    await tester.pumpAndSettle();
    expect(find.textContaining('第 1 条'), findsOneWidget);
    final st = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(st.recordings.length, 1);
    expect(st.recordings.single.loopA, 4.0);
    expect(st.recordings.single.loopB, 12.0);
  });

  testWidgets('合成音色干录：渲染没有可演奏的音符时提示并恢复设置', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    // 全 failed 小节：采样与合成渲染都没有可发音符。
    final emptyIr = ScoreIr(
        version: irParserVersion,
        title: '空谱',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            for (var m = 0; m < 4; m++)
              MeasureIr(
                  index: m, confidence: 0, failed: true, notes: const []),
          ]),
        ]);
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        irOverride: emptyIr,
        sampleLoader: (_) async => throw Exception('采样缺失'),
        recorder: rec,
        recSound: recSound);
    final volBefore = pg.sample.volume;
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('这份谱还没有可演奏的音符'), findsOneWidget,
        reason: '面板给出清楚的原因');
    expect(rec.started, isFalse);
    expect(pg.ksEngine.loadCount, 0, reason: '没有装载合成音色');
    expect(recSound.scheduleCount, 0, reason: '没有排预备拍打点');
    expect(pg.sample.volume, volBefore, reason: '音量恢复原状');
    expect(pg.sample.tickMode, TickMode.off, reason: '打点模式恢复用户设置');
    expect(pg.sample.loopA, 4.0, reason: 'AB 两点恢复');
    expect(pg.sample.loopB, 12.0);
    await tester.pumpAndSettle();
  });

  testWidgets('合成音色干录：预备拍期间离开页面，不留定时器也不起播',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        sampleLoader: (_) async => throw Exception('采样缺失'),
        recorder: rec,
        recSound: recSound);
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('预备拍中…'), findsOneWidget);
    expect(pg.ksEngine.loadCount, 1, reason: '合成音色已装载，起播挂在窗口上');

    // 直接离开页面：预备拍窗口定时器取消、合成播放器不起播。
    await tester.pumpWidget(const SizedBox());
    // 越过预备拍窗口（4s）：没有挂起的起播回调。
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 300));
    expect(pg.ksEngine.playCount, 0, reason: '退出的页面上合成播放器不起播');
    expect(rec.stops, 0, reason: '没开过录，没有收尾');
    expect(recSound.disposeCount, 2, reason: '预备拍打点音源已释放');
    expect(recSound.keepAlive, isFalse, reason: '设备恢复空闲自停');
    expect(tester.takeException(), isNull);
  });

  testWidgets('中途手动停止：收尾生成记录；没有 AB 时开始按钮不可用',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    // 没有设 AB 的页面：面板提示原因，点开始无动作。
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    await pumpLoopPage(tester, db: db, recorder: rec, recSound: recSound);
    await openRecPanel(tester);
    expect(find.text('先设好 A、B 两点'), findsOneWidget);
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('开始干录 AB 段'), findsOneWidget);
    expect(rec.started, isFalse, reason: '没有 AB 不能开始');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    // 设好 AB（走页面的 A/B 钮）：开始后录音中手动停止。
    final rec2 = _StubRecorder();
    final pg = await pumpLoopPage(tester,
        db: db, recorder: rec2, recSound: FakeEngine());
    await openTools(tester);
    await pg.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await pg.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成（预备拍铺轨）后再推进引擎时钟越过预备拍末尾：
    // 静音并开录。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 4);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('停止录制'), findsOneWidget);
    expect(rec2.started, isTrue);
    await tester.tap(find.text('停止录制'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('开始干录 AB 段'), findsOneWidget, reason: '手动停止回空闲');
    expect(rec2.stops, 1);
    final st = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(st.recordings.length, 1, reason: '已录内容生成一条记录');
    await tester.pumpAndSettle();
    expect(find.textContaining('第 1 条'), findsOneWidget);
  });

  testWidgets('配额：录满 3 条后再录一条，最旧一条的文件与记录都被清掉',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final rec = _StubRecorder();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(recordings: [
          seedRec('ab_20260101_000001_000.wav'),
          seedRec('ab_20260101_000002_000.wav'),
          seedRec('ab_20260101_000003_000.wav'),
        ]),
        recorder: rec,
        recSound: FakeEngine());
    final recDir = Directory(p.join(pg.tmp.path, '${pg.id}', 'recordings'));
    rec.seed(recDir, 'ab_20260101_000001_000.wav');
    rec.seed(recDir, 'ab_20260101_000002_000.wav');
    rec.seed(recDir, 'ab_20260101_000003_000.wav');

    await openRecPanel(tester);
    expect(find.text('第 3 条 · 0:09'), findsOneWidget, reason: '预置 3 条都在');
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成（预备拍铺轨）后再推进引擎时钟越过预备拍末尾：
    // 静音并开录。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 4);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    // 播放头到 B 点：自动收尾。
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 12);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    // 最旧一条（000001）：文件与记录一起消失；记录列表仍是 3 条。
    expect(recDir.listSync().whereType<File>().length, 3);
    expect(
        File(p.join(recDir.path, 'ab_20260101_000001_000.wav')).existsSync(),
        isFalse);
    final st = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(st.recordings.length, 3);
    expect(
        st.recordings.map((r) => r.file),
        isNot(contains('recordings/ab_20260101_000001_000.wav')));
    expect(find.textContaining('ab_20260101_000001'), findsNothing);
  });

  testWidgets('回听：点"听我弹的"把录音数据交给引擎；再点同一条停止；开关打开时叠打点',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(recordings: [
          seedRec('ab_20260101_000002_000.wav', ms: 8000),
        ]),
        recorder: rec,
        recSound: recSound);
    rec.seed(Directory(p.join(pg.tmp.path, '${pg.id}', 'recordings')),
        'ab_20260101_000002_000.wav');
    await openRecPanel(tester);

    // 开关关闭：只回放录音本身（1 条 PCM），不安排打点。
    await tester.tap(find.text('听我弹的'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(recSound.playCount, 1);
    final loadsBefore = recSound.loadCount;
    expect(recSound.scheduleCount, 0, reason: '开关关闭不叠打点');

    // 再点同一条 = 停止。
    await tester.tap(find.text('听我弹的'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(recSound.stopCount, greaterThanOrEqualTo(1));
    expect(recSound.playCount, 1);

    // 开关打开：回放的同时从 A 点起按录音时的倍速轻声打点。
    await tester.tap(find.byType(Switch));
    await tester.pump();
    await tester.tap(find.text('听我弹的'));
    await tester.pump(const Duration(milliseconds: 150));
    expect(recSound.playCount, 2);
    expect(recSound.loadCount, greaterThan(loadsBefore),
        reason: '叠打点装载 click 音源');
    expect(recSound.scheduleCount, greaterThanOrEqualTo(3),
        reason: 'A=4、8s 段（1x）内至少 3 拍钉进 2s 前瞻窗');
  });

  testWidgets('离开页面：进行中的录音收尾落盘，回听停止', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(recordings: [
          seedRec('ab_20260101_000002_000.wav', ms: 8000),
        ]),
        recorder: rec,
        recSound: recSound);
    rec.seed(Directory(p.join(pg.tmp.path, '${pg.id}', 'recordings')),
        'ab_20260101_000002_000.wav');
    await openRecPanel(tester);
    await tester.tap(find.text('听我弹的'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(recSound.playCount, 1);
    // 同时开始一段干录（先停掉回听，回放声不能串进麦克风）。
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成（预备拍铺轨）后再推进引擎时钟越过预备拍末尾：
    // 静音并开录。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 4);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(rec.started, isTrue);

    // 直接离开页面：录音收尾（记录入库）、回听停掉。
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 300));
    expect(rec.stops, 1, reason: '进行中的录音被收尾');
    expect(recSound.stopCount, greaterThanOrEqualTo(1), reason: '回听停止');
    final st = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(st.recordings.length, 2, reason: '收尾的录音也写进练琴状态');
    expect(tester.takeException(), isNull);
  });

  testWidgets('干录静音期间拖音量：播放器保持静音，收尾恢复成新设置的值',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        recorder: rec,
        recSound: recSound);
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成后再推进引擎时钟越过预备拍末尾：谱声静音、开录。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 4);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(pg.sample.volume, 0, reason: '干录静音已生效');
    expect(rec.started, isTrue);

    // 静音期间调音量：播放器保持静音（谱声不能漏进录音），新值只记下。
    await openTools(tester);
    final slider = tester.getRect(find.byKey(const Key('playbar-volume')));
    await tester
        .tapAt(Offset(slider.left + slider.width * 0.5, slider.center.dy));
    await tester.pumpAndSettle();
    expect(pg.sample.volume, 0, reason: '静音期间不把新音量套到播放器上');
    expect(pg.ks.volume, 0);

    // 收尾（到 B 点）：音量恢复成用户刚设置的新值。
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 12);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    final saved = await (db.select(db.settings)
          ..where((t) => t.key.equals('scoreVolume')))
        .getSingleOrNull();
    expect(saved, isNotNull);
    final newVol = double.parse(saved!.value);
    expect(pg.sample.volume, closeTo(newVol, 1e-9),
        reason: '收尾恢复成用户刚设置的新值');
    expect(pg.ks.volume, closeTo(newVol, 1e-9));
  });

  testWidgets('混合拍号：预备拍以播放器实际状态收口（A 点小节 2/4、主流 4/4）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    // m1 是 2/4（tempo 60 下 2s）、m2-m4 是 4/4：A=1s 落在 2/4 小节里。
    // 播放器的预备拍按全曲主流拍号 4/4 算 = 4s——旧墙钟按 A 点小节算
    // 只有 2s，会提前静音并开录。
    final ir = ScoreIr(
        version: irParserVersion,
        title: '混合拍号',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            MeasureIr(
                index: 0,
                confidence: 0.9,
                failed: false,
                timeSignature: '2/4',
                notes: [
                  NoteIr(beat: 0, duration: 1, string: 1, fret: 0),
                  NoteIr(beat: 1, duration: 1, string: 1, fret: 0),
                ]),
            for (var m = 1; m < 4; m++)
              MeasureIr(
                  index: m,
                  confidence: 0.9,
                  failed: false,
                  notes: [
                    for (var b = 0; b < 4; b++)
                      NoteIr(
                          beat: b.toDouble(),
                          duration: 1,
                          string: 1,
                          fret: 0),
                  ]),
          ]),
        ]);
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: jsonEncode({
          'lastLoopA': 1,
          'lastLoopB': 12,
          'recordings': <Map<String, Object>>[],
        }),
        irOverride: ir,
        recorder: rec,
        recSound: recSound);
    expect(pg.sample.loopA, 1.0, reason: 'A 点落在 2/4 小节里');
    final volBefore = pg.sample.volume;
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('预备拍中…'), findsOneWidget);
    // 播放器预备拍要 4s 才结束（引擎时钟只走到 0）：旧实现按墙钟 2s
    // 早已静音开录；现在谱声未静音、未开录。
    await tester.pump(const Duration(seconds: 2, milliseconds: 500));
    expect(pg.sample.volume, volBefore, reason: '预备拍期间不提前静音');
    expect(rec.started, isFalse, reason: '预备拍期间不开录');

    // 引擎时钟推进到预备拍收尾（音乐起播前 30ms）：那一刻静音。
    pg.sampleEngine.engineTimeValue = const Duration(milliseconds: 3970);
    pg.sample.onTick();
    expect(pg.sample.volume, 0, reason: '预备拍结束的那一刻静音');
    await tester.pump(const Duration(milliseconds: 150));
    expect(rec.started, isTrue, reason: '录音从 A 点开始');

    // 收尾恢复。
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 15);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('开始干录 AB 段'), findsOneWidget);
    expect(pg.sample.volume, volBefore, reason: '音量恢复');
  });

  testWidgets('回听装载期间离开页面：页面销毁后不出声，已装载的释放',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final rec = _StubRecorder();
    final gate = Completer<void>();
    final recSound = FakeEngine()..loadPcmGate = gate;
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(recordings: [
          seedRec('ab_20260101_000002_000.wav', ms: 8000),
        ]),
        recorder: rec,
        recSound: recSound);
    rec.seed(Directory(p.join(pg.tmp.path, '${pg.id}', 'recordings')),
        'ab_20260101_000002_000.wav');
    await openRecPanel(tester);
    await tester.tap(find.text('听我弹的'));
    // 等回放走到"装载录音 PCM"这一步（闸门拦住）。
    while (recSound.loadCount == 0) {
      await tester.pump();
    }
    // 离开页面，之后装载才完成。
    await tester.pumpWidget(const SizedBox());
    gate.complete();
    await tester.pump(const Duration(milliseconds: 100));
    expect(recSound.playCount, 0, reason: '已退出的页面不再出声');
    expect(recSound.disposeCount, 1, reason: '已装载的录音音源被释放');
    expect(tester.takeException(), isNull);
  });

  testWidgets('叠打点装载期间停止回放：不留下打点定时器，音源释放',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final rec = _StubRecorder();
    final c0 = Completer<void>();
    final c1 = Completer<void>();
    final c2 = Completer<void>();
    final recSound = _GateRecEngine()..pcmGates.addAll([c0, c1, c2]);
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(recordings: [
          seedRec('ab_20260101_000002_000.wav', ms: 8000),
        ]),
        recorder: rec,
        recSound: recSound);
    rec.seed(Directory(p.join(pg.tmp.path, '${pg.id}', 'recordings')),
        'ab_20260101_000002_000.wav');
    await openRecPanel(tester);
    // 打点开关打开：回放要叠轻打点（click 音源装载）。
    await tester.tap(find.byType(Switch));
    await tester.pump();
    await tester.tap(find.text('听我弹的'));
    await tester.pump();
    expect(recSound.loadCount, 1, reason: '录音 PCM 在第一个闸门等放行');
    c0.complete();
    await tester.pump();
    expect(recSound.playCount, 1, reason: '回放已开始');
    expect(recSound.loadCount, 2, reason: '叠打点 click 在第二个闸门等放行');
    // 装载期间停止回放（再点同一条）。
    await tester.tap(find.text('听我弹的'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(recSound.stopCount, greaterThanOrEqualTo(1));
    // 放行两次 click 装载：这次回放已作废，不启动打点定时器。
    c1.complete();
    c2.complete();
    await tester.pump(const Duration(seconds: 1));
    expect(recSound.scheduleCount, 0,
        reason: '没有留下打点定时器（无拍被排入引擎）');
    // 停止时释放的录音 PCM 音源 + 作废路径释放的两个 click 音源。
    expect(recSound.disposeCount, 3, reason: '已装载的音源全部释放');
    expect(tester.takeException(), isNull);
  });

  testWidgets('录音进行中切沉浸模式：播放条保留、录音不中断', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        recorder: rec,
        recSound: FakeEngine());
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成（预备拍铺轨）后再推进引擎时钟。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 4);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(rec.started, isTrue);
    expect(find.text('录音中…'), findsOneWidget);

    // 录音中按 F 键：进入沉浸只藏顶栏，播放条与自录面板保留，录音继续
    //（2026-12-15 用户定：全屏仍要能控制播放/停止录音）。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pump(const Duration(milliseconds: 300));
    expect(rec.stops, 0, reason: '录音不被强制结束');
    expect(find.text('AB谱'), findsNothing, reason: '顶栏标题隐藏=已进入沉浸');
    expect(find.text('录音中…'), findsOneWidget, reason: '自录面板保留');
    expect(find.byKey(const Key('playbar-rec')), findsOneWidget,
        reason: '播放条保留');
    // 退出沉浸：录音仍在进行，面板回到可见顶栏布局。
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('AB谱'), findsOneWidget);
    expect(find.text('录音中…'), findsOneWidget, reason: '录音持续未中断');
  });

  testWidgets('结尾有反复的谱：后一遍里的 AB 与位置重开仍然恢复', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    // 两小节 4/4（tempo 60）整小节反复 → 展开轴 16s。旧算法按"这一拍
    // 第一次出现的位置"算总长只有 8s+尾音，后一遍里的记忆被当成超
    // 时长丢掉。
    final ir = ScoreIr(
        version: irParserVersion,
        title: '反复谱',
        tempo: 60,
        timeSignature: '4/4',
        tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
        capo: 0,
        tracks: [
          TrackIr(name: '主旋律', measures: [
            MeasureIr(
                index: 0,
                confidence: 0.9,
                failed: false,
                repeatStart: true,
                notes: [
                  for (var b = 0; b < 4; b++)
                    NoteIr(
                        beat: b.toDouble(), duration: 1, string: 1, fret: 0),
                ]),
            MeasureIr(
                index: 1,
                confidence: 0.9,
                failed: false,
                repeatEnd: true,
                notes: [
                  for (var b = 0; b < 4; b++)
                    NoteIr(
                        beat: b.toDouble(), duration: 1, string: 1, fret: 0),
                ]),
          ]),
        ]);
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: jsonEncode({
          'lastLoopA': 10,
          'lastLoopB': 14,
          'lastPosSeconds': 12,
          'recordings': <Map<String, Object>>[],
        }),
        irOverride: ir);
    // 展开后的总时长 16s+尾音：后一遍里的 A=10、B=14、插针 12 都合法。
    expect(pg.sample.loopA, 10.0, reason: '后一遍里的 A 不被当成超时长丢弃');
    expect(pg.sample.loopB, 14.0);
    expect(pg.sample.pendingSeek, 12.0, reason: '插针位置恢复');
  });

  testWidgets('书签越界（曲谱被重新解析过）：提示并不应用', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: jsonEncode({
          'lastRate': 1.0,
          'bookmarks': [
            {'name': '远', 'loopA': 30.0, 'loopB': 40.0, 'rate': 1.0},
          ],
          'recordings': <Map<String, Object>>[],
        }));
    await tester.tap(find.byKey(const Key('bookmark-pill-远')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('超出曲谱'), findsOneWidget,
        reason: '给出提示');
    expect(pg.sample.loopA, isNull, reason: '越界的范围不写进 AB');
    expect(pg.sample.loopB, isNull);
  });

  testWidgets('重命名书签撞名：提示并保留原名', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester,
        db: db,
        practiceStateJson: jsonEncode({
          'lastRate': 1.0,
          'bookmarks': [
            {'name': '甲', 'loopA': 0.0, 'loopB': 4.0, 'rate': 1.0},
            {'name': '乙', 'loopA': 4.0, 'loopB': 8.0, 'rate': 1.0},
          ],
          'recordings': <Map<String, Object>>[],
        }));
    await tester.longPress(find.byKey(const Key('bookmark-pill-甲')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '乙');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已有同名书签'), findsOneWidget);
    expect(find.byKey(const Key('bookmark-pill-甲')), findsOneWidget,
        reason: '保留原名');
    expect(find.byKey(const Key('bookmark-pill-乙')), findsOneWidget);
  });

  testWidgets('录音进行中按暂停：先结束这次录音', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        recorder: rec,
        recSound: FakeEngine());
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成（预备拍铺轨）后再推进引擎时钟。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 5);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(rec.started, isTrue);

    // 播放条上的暂停：录音先收尾。
    await tester.tap(find.byIcon(Icons.pause));
    await tester.pump(const Duration(milliseconds: 300));
    expect(rec.stops, 1, reason: '暂停 = 结束这次录音');
    expect(find.text('开始干录 AB 段'), findsOneWidget, reason: '回空闲');
    expect(pg.sample.playing, isFalse);
  });

  testWidgets('录音进行中忽略改位置/AB/倍速的操作', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: jsonEncode({
          'lastLoopA': 4,
          'lastLoopB': 12,
          'bookmarks': [
            {'name': '段', 'loopA': 0.0, 'loopB': 4.0, 'rate': 1.0},
          ],
          'recordings': <Map<String, Object>>[],
        }),
        recorder: rec,
        recSound: FakeEngine());
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成（预备拍铺轨）后再推进引擎时钟。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 5);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(rec.started, isTrue);

    // 录音中：改 A、倍速微调、步进小节、点书签——一律忽略。
    await openTools(tester);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.equal);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.tap(find.byKey(const Key('bookmark-pill-段')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(pg.sample.rate, 1.0, reason: '倍速微调被忽略');
    expect(pg.sample.positionSeconds.value, 5.0,
        reason: '步进小节与书签定位被忽略');
    // 到 B 收尾：记录里的 A、B 仍是开始录音时的值。
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 12);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 300));
    final st = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(st.recordings.single.loopA, 4.0, reason: 'A 用开始录音时的值');
    expect(st.recordings.single.loopB, 12.0);
  });

  testWidgets('录音进行中忽略 M 键（打点模式不被改掉）', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        recorder: rec,
        recSound: FakeEngine());
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成（预备拍铺轨）后再推进引擎时钟。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 5);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(pg.sample.tickMode, TickMode.full, reason: '干录强制声音档');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
    await tester.pump();
    expect(pg.sample.tickMode, TickMode.full, reason: '录音进行中忽略 M 键');
    // 收尾后恢复用户设置（关）。
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 12);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 300));
    expect(pg.sample.tickMode, TickMode.off, reason: '恢复用户设置');
  });

  testWidgets('开始干录前先停掉回听', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(recordings: [
          seedRec('ab_20260101_000002_000.wav', ms: 8000),
        ]),
        recorder: rec,
        recSound: recSound);
    rec.seed(Directory(p.join(pg.tmp.path, '${pg.id}', 'recordings')),
        'ab_20260101_000002_000.wav');
    await openRecPanel(tester);
    await tester.tap(find.text('听我弹的'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(recSound.playCount, 1);
    // 开始干录：正在响的回放先停（回放声会被录进麦克风）。
    await tester.tap(find.text('开始干录 AB 段'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(recSound.stopCount, greaterThanOrEqualTo(1), reason: '回听被停掉');
  });

  testWidgets('连点两条录音：只有后一条在响，前一次装载作废并释放',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final rec = _StubRecorder();
    final c0 = Completer<void>();
    final recSound = _GateRecEngine()..pcmGates.add(c0);
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(recordings: [
          seedRec('ab_20260101_000001_000.wav', ms: 8000),
          seedRec('ab_20260101_000002_000.wav', ms: 8000),
        ]),
        recorder: rec,
        recSound: recSound);
    final recDir = Directory(p.join(pg.tmp.path, '${pg.id}', 'recordings'));
    rec.seed(recDir, 'ab_20260101_000001_000.wav');
    rec.seed(recDir, 'ab_20260101_000002_000.wav');
    await openRecPanel(tester);
    // 点第 1 行（000002，新到旧）：装载停在闸门里。
    await tester.tap(find.text('听我弹的').first);
    await tester.pump();
    expect(recSound.loadCount, 1);
    // 立刻点第 2 行（000001）：前一次装载作废。
    await tester.tap(find.text('听我弹的').last);
    await tester.pump(const Duration(milliseconds: 100));
    expect(recSound.playCount, 1, reason: '只有后一条在响');
    // 放行第一条的装载：作废，不发声。
    c0.complete();
    await tester.pump(const Duration(milliseconds: 100));
    expect(recSound.playCount, 1, reason: '前一条不发声');
    expect(recSound.disposeCount, 1, reason: '前一条已装载的音源被释放');
  });

  testWidgets('提前停止的录音：叠打点按实际速度对上', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final rec = _StubRecorder();
    final recSound = FakeEngine();
    final pg = await pumpLoopPage(tester,
        db: db,
        practiceStateJson: abSeedJson(),
        recorder: rec,
        recSound: recSound);
    await openRecPanel(tester);
    await tester.tap(find.text('开始干录 AB 段'));
    // 起播链路异步完成后再推进引擎时钟越过预备拍末尾开录；录到谱面
    // 6s（实际录了 2s）手动停。
    await tester.pump(const Duration(milliseconds: 100));
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 4);
    pg.sample.onTick();
    await tester.pump(const Duration(milliseconds: 150));
    expect(rec.started, isTrue);
    pg.sampleEngine.engineTimeValue = const Duration(seconds: 6);
    pg.sample.onTick();
    rec.nextStop = AbRecording(rec.file!.file, 2000, 48000);
    await tester.tap(find.text('停止录制'));
    await tester.pump(const Duration(milliseconds: 300));
    // 记录：A=4、B 收口到停止位置 6、实长 2s → 实际倍速 1.0。
    final st = PracticeState.fromJson(
        (await db.select(db.scores).getSingle()).practiceStateJson);
    expect(st.recordings.single.loopA, 4.0);
    expect(st.recordings.single.loopB, 6.0,
        reason: '提前停止：B 收口到实际停止位置');

    // 回听这条录音（开关打开）：叠打点按 1.0x 布拍——谱面 4、5s 的拍
    // 落在录音 0、1s 处（旧实现按名义 B−A=8s 反推成 4x，拍距变 0.25s）。
    await tester.tap(find.byType(Switch));
    await tester.pump();
    await tester.tap(find.text('听我弹的'));
    await tester.pump(const Duration(milliseconds: 150));
    final ats = [
      for (final (at, _) in recSound.scheduleLog) at.inMicroseconds / 1e6
    ]..sort();
    expect(ats.length, greaterThanOrEqualTo(2), reason: 'ats=$ats');
    expect(ats[0], closeTo(0, 1e-6));
    expect(ats[1], closeTo(1, 1e-6), reason: '拍距 1s（1.0x）ats=$ats');
  });

  testWidgets('调弦胶囊用内置图标（缺字形字体不再显示方框）', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester,
        db: db, sourceType: 'image', withPageImage: true);
    // PDF/图片谱顶栏的调弦胶囊：Icons.tune，无"🎛"字符。
    expect(find.byIcon(Icons.tune), findsOneWidget);
    expect(find.text('🎛'), findsNothing);
  });

  testWidgets('参数卡 BPM 输入：停手后才落库，不逐键写', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final pg = await pumpLoopPage(tester,
        db: db, sourceType: 'image', withPageImage: true);
    // 未设 BPM 的谱：点胶囊打开参数卡。
    await tester.tap(find.byKey(const Key('pill-bpm')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '96');
    await tester.pump(const Duration(milliseconds: 100));
    var row = await (db.select(db.scores)..where((s) => s.id.equals(pg.id)))
        .getSingle();
    expect(row.bpm, isNull, reason: '输入未告一段落，不逐键写库');
    // 停手 600ms 后落库。
    await tester.pump(const Duration(milliseconds: 700));
    row = await (db.select(db.scores)..where((s) => s.id.equals(pg.id)))
        .getSingle();
    expect(row.bpm, 96);
  });
  // —— 左侧曲单树（2026-12-16 规格第三章）——
  ScoreIr treeIr(String title, {double tempo = 60}) => ScoreIr(
      version: irParserVersion,
      title: title,
      tempo: tempo,
      timeSignature: '4/4',
      tuning: const ['E2', 'A2', 'D3', 'G3', 'B3', 'E4'],
      capo: 0,
      tracks: [
        TrackIr(name: '主旋律', measures: [
          for (var m = 0; m < 4; m++)
            MeasureIr(index: m, confidence: 0.9, failed: false, notes: [
              for (var b = 0; b < 4; b++)
                NoteIr(beat: b.toDouble(), duration: 1, string: 1,
                    fret: 0, technique: null, confidence: null),
            ]),
        ]),
      ]);

  Future<int> insertTreeScore(AppDatabase db, String title,
          {double tempo = 60}) =>
      db.into(db.scores).insert(ScoresCompanion.insert(
          title: title,
          sourceType: 'gtp',
          sourcePath: '',
          irJson: Value(jsonEncode(treeIr(title, tempo: tempo).toJson()))));

  Future<({
    FakeEngine sampleEngine,
    SampleScorePlayer sample,
    FakeEngine ksEngine,
    ScorePlayer ks,
  })> pumpTreeDetail(WidgetTester tester, AppDatabase db, Directory tmp,
      int id,
      {int? initialCollectionId,
      double width = 800,
      bool viaHost = false}) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = Size(width, 800);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await db.into(db.settings).insertOnConflictUpdate(
        SettingsCompanion.insert(key: 'playMetronome', value: '0'));
    final sampleEngine = FakeEngine();
    final samplePlayer = SampleScorePlayer(
        sampleEngine,
        SteelSampleBank(sampleEngine,
            assetLoader: (_) async => ByteData(4)))
      ..tickMode = TickMode.off;
    final ksEngine = FakeEngine();
    final ksPlayer = ScorePlayer(ksEngine);
    final theme = ThemeSettingsState(db);
    await theme.load();
    final detail = ScoreDetailPage(
        scoreId: id,
        initialCollectionId: initialCollectionId,
        repoFactory: () => ScoreRepository(db, ScoreFiles(tmp)),
        players: (sample: samplePlayer, ks: ksPlayer));
    await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<AppDatabase>.value(value: db),
          ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
          ChangeNotifierProvider<ThemeSettingsState>.value(value: theme),
          ChangeNotifierProvider(create: (_) => ShortcutSettings(db)..load()),
          ChangeNotifierProvider(create: (_) => TuningJump()),
        ],
        child: MaterialApp(
            theme: GuitarBarTheme.light(),
            home: viaHost ? _TreeHost(detail: detail) : detail)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    if (viaHost) {
      await tester.tap(find.text('打开曲谱'));
      await tester.pumpAndSettle();
    }
    return (
      sampleEngine: sampleEngine,
      sample: samplePlayer,
      ksEngine: ksEngine,
      ks: ksPlayer,
    );
  }

  Future<void> openTree(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('score-tree-toggle')));
    await tester.pumpAndSettle();
  }

  testWidgets('曲单树：默认展开来源合集并高亮当前曲；可展开/折叠其他分组；无上下首底栏',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final c1 = (await repo.createCollection('热手')).id;
    final c2 = (await repo.createCollection('DADGAD 专练')).id;
    final s1 = await insertTreeScore(db, '爬格子');
    final s2 = await insertTreeScore(db, '风之诗');
    await repo.addScoresToCollection(c1, [s1, s2]);
    await repo.addScoresToCollection(c2, [s2]);
    await pumpTreeDetail(tester, db, tmp, s2, initialCollectionId: c2);
    final drawer = find.byKey(const Key('score-tree-drawer'));
    expect(drawer, findsNothing, reason: '默认隐藏（offstage）');
    await openTree(tester);
    expect(tester.getTopLeft(drawer).dx, 0);
    // initialCollectionId 优先：c2 展开（虽然 c1 排在前面且也含当前曲）。
    expect(find.descendant(of: drawer, matching: find.text('风之诗')),
        findsOneWidget);
    expect(find.descendant(of: drawer, matching: find.text('爬格子')),
        findsNothing, reason: 'c1 默认折叠');
    expect(find.descendant(of: drawer, matching: find.text('正在练')),
        findsOneWidget);
    expect(find.byKey(const Key('score-tree-pin')), findsNothing,
        reason: '窄屏不提供图钉');
    // 同属多合集：展开 c1 后两个分支都标注当前状态。
    await tester.tap(find.byKey(Key('tree-group-$c1')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: drawer, matching: find.text('风之诗')),
        findsNWidgets(2));
    expect(find.descendant(of: drawer, matching: find.text('正在练')),
        findsNWidgets(2));
    expect(find.descendant(of: drawer, matching: find.text('爬格子')),
        findsOneWidget);
    // 再次点击折叠。
    await tester.tap(find.byKey(Key('tree-group-$c1')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: drawer, matching: find.text('爬格子')),
        findsNothing);
    // 无底部上一首/下一首底栏。
    expect(find.textContaining('上一首'), findsNothing);
    expect(find.textContaining('下一首'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('曲单树：未归类曲谱兜底展开并高亮当前曲', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final c1 = (await repo.createCollection('热手')).id;
    final s1 = await insertTreeScore(db, '爬格子');
    final s2 = await insertTreeScore(db, '未归曲');
    await repo.addScoresToCollection(c1, [s1]);
    await pumpTreeDetail(tester, db, tmp, s2);
    await openTree(tester);
    final drawer = find.byKey(const Key('score-tree-drawer'));
    expect(find.descendant(of: drawer, matching: find.text('未归曲')),
        findsOneWidget);
    expect(find.descendant(of: drawer, matching: find.text('正在练')),
        findsOneWidget);
    expect(find.descendant(of: drawer, matching: find.text('爬格子')),
        findsNothing, reason: '自定义合集默认折叠');
    expect(tester.takeException(), isNull);
  });

  testWidgets('曲单树：来源合集已被外部删除时降级重定位不崩溃', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final c1 = (await repo.createCollection('热手')).id;
    final s1 = await insertTreeScore(db, '爬格子');
    await repo.addScoresToCollection(c1, [s1]);
    await pumpTreeDetail(tester, db, tmp, s1, initialCollectionId: 9999);
    await openTree(tester);
    final drawer = find.byKey(const Key('score-tree-drawer'));
    expect(find.descendant(of: drawer, matching: find.text('爬格子')),
        findsOneWidget);
    expect(find.descendant(of: drawer, matching: find.text('正在练')),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('曲单树：点他曲停旧播新、旧曲现场记忆落盘、← 一步回曲谱库',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final c1 = (await repo.createCollection('热手')).id;
    final s1 = await insertTreeScore(db, '旧曲', tempo: 60);
    final s2 = await insertTreeScore(db, '新曲', tempo: 90);
    await repo.addScoresToCollection(c1, [s1, s2]);
    final p = await pumpTreeDetail(tester, db, tmp, s1, viaHost: true);
    // 旧曲改倍速并起播。
    await openTools(tester);
    await tester.tap(find.descendant(
        of: find.byKey(const Key('playbar-drawer')),
        matching: find.byIcon(Icons.remove)));
    await tester.pumpAndSettle();
    expect(p.sample.rate, 0.95);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pumpAndSettle();
    expect(p.sample.playing, isTrue);
    // 展开曲单树切到新曲。
    await openTree(tester);
    await tester.tap(find.byKey(ValueKey('tree-score-$c1-$s2')));
    await tester.pumpAndSettle();
    // 旧曲播放已停；新曲原地加载（标题/速度更新）。
    expect(p.sample.playing, isFalse, reason: '旧曲采样播放已停');
    expect(p.ks.playing, isFalse);
    expect(
        find.descendant(of: find.byType(AppBar), matching: find.text('新曲')),
        findsOneWidget);
    expect(find.textContaining('90 BPM'), findsOneWidget);
    // 旧曲现场记忆已落盘。
    final oldRow =
        await (db.select(db.scores)..where((s) => s.id.equals(s1))).getSingle();
    final saved = PracticeState.fromJson(oldRow.practiceStateJson);
    expect(saved.lastRate, 0.95);
    // 未固定：切曲后抽屉自动收起。
    expect(find.byKey(const Key('score-tree-drawer')), findsNothing);
    // ← 一步回到曲谱库（宿主页）。
    await tester.tap(find.byKey(const Key('detail-back')));
    await tester.pumpAndSettle();
    expect(find.byType(ScoreDetailPage), findsNothing);
    expect(find.text('打开曲谱'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('曲单树：切歌保存旧曲 AB 插针位置（停止态不被清零）',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final c1 = (await repo.createCollection('热手')).id;
    final s1 = await insertTreeScore(db, '旧曲', tempo: 60);
    final s2 = await insertTreeScore(db, '新曲', tempo: 90);
    await repo.addScoresToCollection(c1, [s1, s2]);
    final p = await pumpTreeDetail(tester, db, tmp, s1, viaHost: true);
    await openTools(tester);
    await p.sample.seekToSecond(4);
    await tester.tap(find.byTooltip('A 点（循环起点）'));
    await tester.pumpAndSettle();
    await p.sample.seekToSecond(12);
    await tester.tap(find.byTooltip('B 点（循环终点）'));
    await tester.pumpAndSettle();
    // 停止态把插针挪到 6s：切歌前必须按它保存旧曲位置，而不是停播后的 0。
    await p.sample.seekToSecond(6);
    await openTree(tester);
    await tester.tap(find.byKey(ValueKey('tree-score-$c1-$s2')));
    await tester.pumpAndSettle();
    final oldRow = await (db.select(db.scores)
          ..where((s) => s.id.equals(s1)))
        .getSingle();
    final saved = PracticeState.fromJson(oldRow.practiceStateJson);
    expect(saved.lastLoopA, 4.0);
    expect(saved.lastLoopB, 12.0);
    expect(saved.lastPosSeconds, 6.0, reason: '停播前取插针位置，不能被停止态 0 覆盖');
    final newRow = await (db.select(db.scores)
          ..where((s) => s.id.equals(s2)))
        .getSingle();
    expect(newRow.practiceStateJson, isNull, reason: '新曲不受旧曲记忆影响');
    expect(tester.takeException(), isNull);
  });

  testWidgets('曲单树：宽屏图钉开启后切曲不收抽屉，取消图钉自动收起', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final c1 = (await repo.createCollection('热手')).id;
    final s1 = await insertTreeScore(db, '旧曲');
    final s2 = await insertTreeScore(db, '新曲', tempo: 90);
    await repo.addScoresToCollection(c1, [s1, s2]);
    await pumpTreeDetail(tester, db, tmp, s1, width: 1200);
    await openTree(tester);
    final drawer = find.byKey(const Key('score-tree-drawer'));
    await tester.tap(find.byKey(const Key('score-tree-pin')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('score-tree-backdrop')), findsNothing);
    expect(tester.getTopLeft(drawer).dx, 0);
    // 固定侧栏下切曲：抽屉保持展开，高亮移到新曲。
    await tester.tap(find.byKey(ValueKey('tree-score-$c1-$s2')));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(drawer).dx, 0, reason: '固定模式切曲不收起');
    expect(
        find.descendant(of: find.byType(AppBar), matching: find.text('新曲')),
        findsOneWidget);
    expect(find.descendant(of: drawer, matching: find.text('正在练')),
        findsOneWidget);
    // 取消图钉：退回流层并收起。
    await tester.tap(find.byKey(const Key('score-tree-pin')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('score-tree-drawer')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('曲单树：过滤框按曲名/拼音/调弦实时过滤并自动展开命中分组',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final c1 = (await repo.createCollection('热手')).id;
    final c2 = (await repo.createCollection('专练')).id;
    final s1 = await insertTreeScore(db, '爬格子');
    final s2 = await insertTreeScore(db, '风之诗');
    await db.into(db.scores).insert(ScoresCompanion.insert(
        title: 'DAD 曲',
        sourceType: 'gtp',
        sourcePath: '',
        tuning: const Value('D2,A2,D3,G3,A3,D4'),
        irJson: Value(jsonEncode(treeIr('DAD 曲').toJson()))));
    final s3 = (await (db.select(db.scores)
          ..where((s) => s.title.equals('DAD 曲')))
        .getSingle())
        .id;
    await repo.addScoresToCollection(c1, [s1]);
    await repo.addScoresToCollection(c2, [s2, s3]);
    await pumpTreeDetail(tester, db, tmp, s1);
    await openTree(tester);
    final drawer = find.byKey(const Key('score-tree-drawer'));
    final search = find.descendant(
        of: drawer, matching: find.byType(TextField));
    // 拼音命中 c2 内的曲谱：自动展开 c2，且隐藏无命中分组。
    await tester.enterText(search, 'feng');
    await tester.pumpAndSettle();
    expect(find.descendant(of: drawer, matching: find.text('风之诗')),
        findsOneWidget);
    expect(find.descendant(of: drawer, matching: find.text('爬格子')),
        findsNothing);
    expect(find.descendant(of: drawer, matching: find.text('热手')),
        findsNothing);
    // 调弦名命中（预设名 DADGAD）。
    await tester.enterText(search, 'dadgad');
    await tester.pumpAndSettle();
    expect(find.descendant(of: drawer, matching: find.text('DAD 曲')),
        findsOneWidget);
    expect(find.descendant(of: drawer, matching: find.text('风之诗')),
        findsNothing);
    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(find.descendant(of: drawer, matching: find.text('爬格子')),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('曲单树：进入沉浸态按钮与抽屉一并隐藏，退出后恢复', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final repo = ScoreRepository(db, ScoreFiles(tmp));
    final c1 = (await repo.createCollection('热手')).id;
    final s1 = await insertTreeScore(db, '爬格子');
    await repo.addScoresToCollection(c1, [s1]);
    await pumpTreeDetail(tester, db, tmp, s1);
    await openTree(tester);
    expect(find.byKey(const Key('score-tree-drawer')), findsOneWidget);
    expect(find.byKey(const Key('score-tree-toggle')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsNothing);
    expect(find.byKey(const Key('score-tree-toggle')), findsNothing);
    expect(find.byKey(const Key('score-tree-drawer')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.byKey(const Key('score-tree-toggle')), findsOneWidget);
    expect(find.byKey(const Key('score-tree-drawer')), findsNothing,
        reason: '退出沉浸后抽屉保持收起');
    expect(tester.takeException(), isNull);
  });

  // —— 干录面板点击其他位置收起 / 顶栏空白回顶（2026-12-23）——

  testWidgets('干录面板：点谱面其他位置收起，点面板内部不收起', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db,
        recorder: _StubRecorder(), recSound: FakeEngine());
    await tester.tap(find.byTooltip('自录自检'));
    await tester.pumpAndSettle();
    expect(find.text('AB 段自检'), findsOneWidget);

    // 点面板内部（标题空白）：面板保留。
    await tester.tap(find.text('AB 段自检'));
    await tester.pumpAndSettle();
    expect(find.text('AB 段自检'), findsOneWidget);

    // 点谱面空白：面板收起，不进入沉浸态。
    final score = tester.getRect(find.byType(TabView));
    await tester.tapAt(Offset(score.right - 4, score.top + 60));
    await tester.pumpAndSettle();
    expect(find.text('AB 段自检'), findsNothing);
    expect(find.byType(AppBar), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('干录面板：单击查看器只收起面板，不进入沉浸态', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await pumpLoopPage(tester, db: db,
        sourceType: 'image',
        withPageImage: true,
        recorder: _StubRecorder(),
        recSound: FakeEngine());
    await tester.tap(find.byTooltip('自录自检'));
    await tester.pumpAndSettle();
    expect(find.text('AB 段自检'), findsOneWidget);

    await tester.tap(find.byType(SourceViewer));
    await tester.pump();
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(find.text('AB 段自检'), findsNothing);
    expect(find.byType(AppBar), findsOneWidget, reason: '只收面板，不进沉浸态');
    expect(tester.takeException(), isNull);
  });

  testWidgets('PDF 竖看：点顶栏空白回到顶部；顶栏按钮不回顶；横看/GTP 无副作用',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp, pages: 3);
    final tall = img.encodePng(img.Image(width: 400, height: 1200));
    for (var i = 1; i <= 3; i++) {
      File(p.join(tmp.path, '$id', 'page-00$i.png')).writeAsBytesSync(tall);
    }
    await pumpDetail(tester, db, tmp, id);
    await tester.pumpAndSettle();
    final bar = tester.getRect(find.byType(AppBar));

    // 横看（默认分页）：点顶栏空白无副作用。
    await tester.tapAt(Offset(bar.left + 200, bar.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('1 / 3'), findsOneWidget);

    // 切到竖看并等页图解码布局完成。
    await tester.tap(find.byIcon(Icons.view_agenda_outlined));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.swap_horiz), findsOneWidget);
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.maxScrollExtent, greaterThan(400));
    scrollable.position.jumpTo(400);
    await tester.pump();
    expect(scrollable.position.pixels, 400);

    // 顶栏按钮（返回键）：不触发回顶。
    await tester.tap(find.byKey(const Key('detail-back')));
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, closeTo(400, 0.5));

    // 顶栏空白：动画滚回顶部。
    await tester.tapAt(Offset(bar.left + 200, bar.center.dy));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, closeTo(0, 0.5));
    expect(find.text('1 / 3'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // GTP 谱：点顶栏空白无副作用（不进沉浸、不报错）。
    await pumpLoopPage(tester);
    final gtpBar = tester.getRect(find.byType(AppBar));
    await tester.tapAt(Offset(gtpBar.left + 200, gtpBar.center.dy));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.byType(SourceViewer), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('深色 PDF 单曲护眼覆盖：循环切换落库、总开关关闭保留、重开恢复、恢复全局清空',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    final id = await insertPdfRow(db, tmp);
    final theme = ThemeSettingsState(db);
    await theme.load();
    await pumpDetail(tester, db, tmp, id,
        themeState: theme, appTheme: GuitarBarTheme.dark());
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('viewer-dark-tone-toggle'));
    final tune = find.byKey(const ValueKey('viewer-soft-brightness-btn'));
    final reset = find.byKey(const ValueKey('viewer-tone-reset'));
    Future<PracticeState> savedState() async {
      final row = await (db.select(db.scores)
            ..where((t) => t.id.equals(id)))
          .getSingle();
      return PracticeState.fromJson(row.practiceStateJson);
    }

    expect(toggle, findsOneWidget);
    expect(find.text('反色'), findsOneWidget);
    // 深色默认反色滤镜生效。
    expect(
        find.descendant(
            of: find.byType(SourceViewer),
            matching: find.byType(ColorFiltered)),
        findsWidgets);

    // 切到柔光并拖滑条 → 防抖写入单曲覆盖。
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('柔光'), findsOneWidget);
    expect(tune, findsOneWidget);
    await tester.tap(tune);
    await tester.pumpAndSettle();
    expect(reset, findsOneWidget);
    await tester.drag(
        find.byKey(const ValueKey('viewer-soft-brightness-slider')),
        const Offset(-40, 0));
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
    final saved1 = await savedState();
    expect(saved1.darkTone, 'soft');
    expect(saved1.darkSoftBrightness, isNotNull);

    // 关闭全局总开关：入口隐藏，但单曲覆盖数据仍在。
    await theme.setAllowPerScoreDarkTone(false);
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    expect(reset, findsNothing);
    final saved2 = await savedState();
    expect(saved2.darkTone, 'soft', reason: '关闭总开关不清除单曲覆盖');
    expect(saved2.darkSoftBrightness, saved1.darkSoftBrightness);

    // 重新打开总开关：入口与单曲柔光覆盖恢复生效。
    await theme.setAllowPerScoreDarkTone(true);
    await tester.pumpAndSettle();
    expect(toggle, findsOneWidget);
    expect(find.text('柔光'), findsOneWidget);
    expect(tune, findsOneWidget);

    // 恢全局：单曲两值置 null 并收起浮动条，回到全局默认反色。
    await tester.tap(tune);
    await tester.pumpAndSettle();
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(reset, findsNothing);
    expect(find.text('反色'), findsOneWidget);
    final saved3 = await savedState();
    expect(saved3.darkTone, isNull);
    expect(saved3.darkSoftBrightness, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('M04 四组调弦显示：内置优先、仅暂存匹配显示音名、无匹配显示音名、无调弦显示设置调弦',
      (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final tmp = Directory.systemTemp.createTempSync('scoredetail');
    final tuning = TuningState(db);
    await tuning.load();
    addTearDown(() {
      tmp.deleteSync(recursive: true);
      db.close();
    });
    const dropD = ['D2', 'A2', 'D3', 'G3', 'B3', 'E4'];
    const stagingOnly = ['E2', 'A2', 'D3', 'G3', 'B3', 'F#4'];
    const noMatch = ['C#2', 'G#2', 'E3', 'G#3', 'B3', 'E4'];
    // 同时准备：同音高的内置及自定义预设、只有暂存匹配的六音。
    await tuning.addCustom('我的Drop D', dropD);
    await tuning.applyScoreTuning('曲名', stagingOnly);

    Future<int> insertGtp(String title, List<String> notes) async {
      final ir = ScoreIr(
          version: 1,
          title: title,
          tempo: 90,
          timeSignature: '4/4',
          tuning: notes,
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
          title: title,
          sourceType: 'gtp',
          sourcePath: '',
          irJson: Value(jsonEncode(ir.toJson()))));
      Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
      return id;
    }

    Future<int> insertSheet(String title, String type) async {
      final id = await db.into(db.scores).insert(ScoresCompanion.insert(
          title: title, sourceType: type, sourcePath: ''));
      Directory(p.join(tmp.path, '$id')).createSync(recursive: true);
      File(p.join(tmp.path, '$id', 'page-001.png'))
          .writeAsBytesSync(base64Decode(_pagePngBase64));
      return id;
    }

    final builtinAndCustom = await insertGtp('同音高', dropD);
    final stagingHit = await insertGtp('只有暂存', stagingOnly);
    final noHit = await insertGtp('无匹配', noMatch);
    final pdfId = await insertSheet('PDF无调弦', 'pdf');
    final imageId = await insertSheet('图片无调弦', 'image');
    final repo = _PrefillRepo(db, ScoreFiles(tmp));

    // 1) 内置与自定义同音高 → 内置名称优先。
    await pumpDetail(tester, db, tmp, builtinAndCustom, tuning: tuning);
    await tester.pumpAndSettle();
    expect(find.textContaining('调弦 Drop D'), findsOneWidget);
    expect(find.textContaining('我的Drop D'), findsNothing);

    // 2) 只有暂存匹配 → 暂存不参与，显示六个音名。
    await pumpDetail(tester, db, tmp, stagingHit, tuning: tuning);
    await tester.pumpAndSettle();
    expect(find.textContaining('调弦 E2 - A2 - D3 - G3 - B3 - F#4'), findsOneWidget);
    expect(find.textContaining('曲名-暂存'), findsNothing);

    // 3) 无匹配的六音 → 显示六个音名。
    await pumpDetail(tester, db, tmp, noHit, tuning: tuning);
    await tester.pumpAndSettle();
    expect(find.textContaining('调弦 C#2 - G#2 - E3 - G#3 - B3 - E4'), findsOneWidget);

    // 4) 无调弦的 PDF / 图片谱 → 设置调弦。
    await pumpDetail(tester, db, tmp, pdfId,
        tuning: tuning, repoFactory: () => repo);
    await tester.pumpAndSettle();
    expect(find.text('设置调弦'), findsOneWidget);
    await pumpDetail(tester, db, tmp, imageId,
        tuning: tuning, repoFactory: () => repo);
    await tester.pumpAndSettle();
    expect(find.text('设置调弦'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

/// 第 [from] 条之后新增的调度（引擎时刻秒，升序）——"这一步排了什么"。
List<double> addedAts(FakeEngine e, int from) => [
      for (final (at, _) in e.scheduleLog.sublist(from))
        at.inMicroseconds / 1e6
    ]..sort();

/// 展开灵动岛的工具翼（速度 / AB / 打点 / 音量都在里面）。
Future<void> openTools(WidgetTester tester) async {
  await tester.tap(find.byTooltip('练琴工具'));
  await tester.pumpAndSettle();
}

/// 工具翼当前的不透明度：1 = 完全展开，0 = 收起。
double drawerOpacity(WidgetTester tester) => tester
    .widget<Opacity>(find
        .ancestor(
            of: find.byKey(const Key('playbar-drawer')),
            matching: find.byType(Opacity))
        .first)
    .opacity;
