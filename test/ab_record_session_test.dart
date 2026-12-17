import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/ab_recorder.dart';
import 'package:guitarbar/core/score/practice_state.dart';
import 'package:guitarbar/ui/scores/ab_record_session.dart';
import 'package:record/record.dart';

// 假宿主：AB 段与播放头位置由测试直接赋值；录音目录给的是虚拟路径
// （流程测试不碰真实文件）。startSilentPlayback 后播放头停在 0
// （A 点之前的预备拍位置），到 A / 到 B / 意外结束由测试改位置。
class _FakeHost implements AbRecordHost {
  _FakeHost({
    this.scoreDir = r'C:\gb\score',
    this.recordingsDir = r'C:\gb\score\recordings',
  });

  @override
  double? loopA = 2.0;
  @override
  double? loopB = 6.0;
  double? position;

  @override
  double? get positionSeconds => position;

  @override
  final String scoreDir;
  @override
  final String recordingsDir;

  int silentStarts = 0;
  int stops = 0;

  @override
  Future<void> startSilentPlayback() async {
    silentStarts++;
    position = 0.0; // 预备拍：播放头在 A 之前的谱面时间轴位置
  }

  @override
  Future<void> stopPlayback() async {
    stops++;
    position = null; // 停止 = 没有在播放
  }
}

// 假录音器：与真实录音器同款状态机（没打开成功时 stop 什么也停不了，
// 重复 start 报"已在录音中"）。startGate 让 start 挂起，模拟打开麦克
// 风耗时 / 等权限确认；endedCtrl 模拟设备端结束通知。
class _FakeRecorder implements AbRecorder {
  final errCtrl = StreamController<Object>.broadcast();
  final endedCtrl = StreamController<AbRecording?>.broadcast();

  int starts = 0;
  int stops = 0;
  int prunes = 0;
  String? startedDir;
  String? prunedDir;
  final List<String> deleted = [];
  AbRecording? nextStop;
  Object? startError;

  /// start 挂起闸门：非 null 时先等它放行再继续。
  Completer<void>? startGate;

  /// 打开状态。
  bool open = false;

  @override
  Future<File> start(String directory, {String? deviceId}) async {
    if (startGate != null) await startGate!.future;
    if (startError != null) throw startError!;
    if (open) throw StateError('已在录音中');
    starts++;
    startedDir = directory;
    open = true;
    return File('$directory${Platform.pathSeparator}ab_test.wav');
  }

  @override
  Future<AbRecording?> stop() async {
    if (!open) return null;
    stops++;
    open = false;
    return nextStop;
  }

  @override
  Future<({Int16List samples, int sampleRate})> readForPlayback(
      String path) async {
    throw UnimplementedError();
  }

  @override
  Future<List<AbRecording>> listRecordings(String directory) async =>
      const [];

  @override
  Future<void> pruneOld(String directory, {int keep = 3}) async {
    prunes++;
    prunedDir = directory;
  }

  @override
  Future<void> deleteRecording(String path) async {
    deleted.add(path);
  }

  @override
  Stream<Object> get errors => errCtrl.stream;

  @override
  Stream<AbRecording?> get deviceEnded => endedCtrl.stream;

  @override
  Future<Stream<Uint8List>> Function(RecordConfig config)?
      get recordStreamForTest => null;

  @override
  set recordStreamForTest(
      Future<Stream<Uint8List>> Function(RecordConfig config)? value) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeHost host;
  late _FakeRecorder rec;
  late List<int> saved;
  // 假调度器抓到的轮询回调：测试手动调用它 = 推进一个轮询周期。
  void Function()? pollTick;

  setUp(() {
    host = _FakeHost();
    rec = _FakeRecorder();
    saved = [];
    pollTick = null;
  });

  AbRecordSession makeSession(PracticeState state) => AbRecordSession(
        host: host,
        recorder: rec,
        state: state,
        pollInterval: const Duration(milliseconds: 50),
        onStateDirty: () => saved.add(saved.length),
        schedulePeriodic: (interval, onTick) => pollTick = onTick,
      );

  // 推进一次轮询并等异步链跑完。
  Future<void> tick() async {
    expect(pollTick, isNotNull, reason: '轮询还没被调度');
    pollTick!();
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }

  test('正常流程：预备拍 → 到 A 点开始录音 → 到 B 点自动收尾并生成记录',
      () async {
    final state = PracticeState();
    final session = makeSession(state);
    rec.nextStop = AbRecording(
        File(r'C:\gb\score\recordings\ab_test.wav'), 11500, 48000);

    await session.startRecording();
    expect(host.silentStarts, 1);
    expect(session.phase, AbRecordPhase.countIn);
    expect(rec.starts, 0); // 预备拍期间还没录音
    expect(session.canStart, isTrue);

    host.position = 2.0; // 播放头到 A 点（预备拍结束，谱声静音推进）
    await tick();
    expect(session.phase, AbRecordPhase.recording);
    expect(rec.starts, 1);
    expect(rec.startedDir, r'C:\gb\score\recordings');

    host.position = 6.4; // 播放头第一次到 B 点
    await tick();
    expect(session.phase, AbRecordPhase.idle);
    expect(rec.stops, 1);
    expect(host.stops, 1); // 自动收尾也要停宿主播放
    expect(rec.prunes, 1);
    expect(rec.prunedDir, r'C:\gb\score\recordings');
    expect(session.error, isNull);

    expect(state.recordings.length, 1);
    final r = state.recordings.single;
    expect(r.file, 'recordings/ab_test.wav'); // 曲谱目录内的相对路径
    expect(r.durationMs, 11500);
    expect(r.loopA, 2.0);
    expect(r.loopB, 6.0);
    expect(r.createdAt, isNotNull);
    expect(saved.length, 1); // 生成记录后通知调用方保存
    expect(session.lastRecording, same(r));
  });

  test('录音中手动停止：同样收尾并生成记录', () async {
    final state = PracticeState();
    final session = makeSession(state);
    rec.nextStop =
        AbRecording(File(r'C:\gb\score\recordings\ab_test.wav'), 3000, 48000);
    await session.startRecording();
    host.position = 2.5;
    await tick();
    expect(session.phase, AbRecordPhase.recording);
    await session.stopRecording();
    expect(session.phase, AbRecordPhase.idle);
    expect(host.stops, 1);
    expect(rec.stops, 1);
    expect(state.recordings.length, 1);
    expect(saved.length, 1);
  });

  test('预备拍阶段手动停止：放弃本次，不生成记录', () async {
    final state = PracticeState();
    final session = makeSession(state);
    await session.startRecording();
    await session.stopRecording();
    expect(session.phase, AbRecordPhase.idle);
    expect(rec.starts, 0);
    expect(host.stops, 1);
    expect(state.recordings, isEmpty);
    expect(saved, isEmpty);
    expect(session.error, isNull);
  });

  test('没有有效的 AB 段不能开始：不启动播放，给出提示', () async {
    final session = makeSession(PracticeState());
    for (final (a, b) in [
      (null, 6.0),
      (2.0, null),
      (3.0, 3.0),
      (5.0, 2.0)
    ]) {
      host.loopA = a;
      host.loopB = b;
      expect(session.canStart, isFalse, reason: 'A=$a B=$b');
      await session.startRecording();
      expect(session.phase, AbRecordPhase.idle);
      expect(session.error, '先设好 A、B 两点');
      expect(host.silentStarts, 0);
    }
  });

  test('播放意外结束：录音中的按已录内容收尾，预备拍中的直接放弃',
      () async {
    // 录音中播放结束（如到曲末）：留下已录的部分。
    final state = PracticeState();
    final session = makeSession(state);
    rec.nextStop =
        AbRecording(File(r'C:\gb\score\recordings\ab_test.wav'), 800, 48000);
    await session.startRecording();
    host.position = 2.0;
    await tick();
    host.position = null;
    await tick();
    expect(session.phase, AbRecordPhase.idle);
    expect(host.stops, 1);
    expect(state.recordings.length, 1);
    expect(session.error, '播放提前结束，已按已录内容保存');

    // 预备拍中播放结束：没录到东西，不生成记录。
    final host2 = _FakeHost();
    final rec2 = _FakeRecorder();
    final session2 = AbRecordSession(
      host: host2,
      recorder: rec2,
      state: PracticeState(),
      onStateDirty: () => saved.add(saved.length),
      schedulePeriodic: (interval, onTick) => pollTick = onTick,
    );
    await session2.startRecording();
    expect(session2.phase, AbRecordPhase.countIn);
    host2.position = null;
    await tick();
    expect(session2.phase, AbRecordPhase.idle);
    expect(rec2.starts, 0);
    expect(host2.stops, 1);
    expect(session2.error, '播放提前结束，未开始录音');
  });

  test('录音中途出错：作废本次录音，停播放回空闲', () async {
    final state = PracticeState();
    final session = makeSession(state);
    await session.startRecording();
    host.position = 2.0;
    await tick();
    expect(session.phase, AbRecordPhase.recording);
    rec.errCtrl.add(StateError('采集流中断')); // 录音器的错误按数据事件发出
    await Future<void>.delayed(const Duration(milliseconds: 1));
    expect(session.phase, AbRecordPhase.idle);
    expect(host.stops, 1);
    expect(state.recordings, isEmpty); // 出错不留半截记录
    expect(saved, isEmpty);
    expect(session.error, contains('录音出错'));
  });

  test('流程进行中重复点开始被忽略', () async {
    final session = makeSession(PracticeState());
    await session.startRecording();
    await session.startRecording();
    expect(host.silentStarts, 1);
    expect(session.phase, AbRecordPhase.countIn);
  });

  // —— 2026-12-14 独立走查缺陷 2 / 7 / 8 ——

  test('打开录音挂起期间点停止：等打开完成后再停，不留失控录音（缺陷 2）',
      () async {
    final state = PracticeState();
    final session = makeSession(state);
    final gate = Completer<void>();
    rec.startGate = gate;
    await session.startRecording();
    host.position = 2.0;
    await tick();
    expect(session.phase, AbRecordPhase.recording);
    expect(rec.starts, 0, reason: '录音器还挂在打开中');
    // 等待期间到达的停止请求：收尾接管，先等打开完成再停录音。
    final stopping = session.stopRecording();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    gate.complete(); // 麦克风此刻才打开成功
    await stopping;
    expect(session.phase, AbRecordPhase.idle);
    expect(rec.stops, 1, reason: '收尾必须等打开完成后再停录音，否则录音失控');
    expect(host.stops, 1);
    // 复位后可再次开始（真实录音器此时不再是"已在录音中"）。
    rec.startGate = null;
    await session.startRecording();
    expect(session.phase, AbRecordPhase.countIn);
    await session.stopRecording();
    expect(rec.open, isFalse);
  });

  test('录音被设备端结束：按已录内容收尾生成记录并提示（缺陷 7）', () async {
    final state = PracticeState();
    final session = makeSession(state);
    await session.startRecording();
    host.position = 2.0;
    await tick();
    expect(session.phase, AbRecordPhase.recording);
    // 录音器设备端结束（拔麦）：录音器已自行收尾保留文件，通知带回信息。
    rec.endedCtrl.add(AbRecording(
        File(r'C:\gb\score\recordings\ab_test.wav'), 5200, 48000));
    await Future<void>.delayed(const Duration(milliseconds: 1));
    expect(session.phase, AbRecordPhase.idle);
    expect(host.stops, 1);
    expect(state.recordings, hasLength(1), reason: '已录内容生成记录');
    expect(state.recordings.single.durationMs, 5200);
    expect(saved, hasLength(1));
    expect(session.error, contains('设备端结束'));
  });

  test('收尾进行中点开始：等收尾完成后再启动，互不干扰（缺陷 8b）', () async {
    final state = PracticeState();
    final session = makeSession(state);
    rec.nextStop =
        AbRecording(File(r'C:\gb\score\recordings\ab_test.wav'), 1000, 48000);
    final gate = Completer<void>();
    rec.startGate = gate;
    await session.startRecording();
    host.position = 2.0;
    await tick(); // 进入录音，start 挂起
    expect(session.phase, AbRecordPhase.recording);
    // 收尾开始（停在等待打开完成），随后点开始：应等收尾完成后再启动。
    final silentStartsBefore = host.silentStarts; // 第一次开始已计入
    final stopping = session.stopRecording();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    final starting = session.startRecording();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    expect(host.silentStarts, silentStartsBefore,
        reason: '收尾没完成前不启动新流程');
    gate.complete();
    await stopping;
    await starting;
    expect(session.phase, AbRecordPhase.countIn);
    expect(host.silentStarts, silentStartsBefore + 1,
        reason: '收尾完成后新流程才启动');
    expect(host.stops, 1, reason: '旧收尾的停播放发生在新流程启动之前');
    await session.stopRecording();
  });

  test('release：收好进行中的录音，之后轮询与开始都不再响应（缺陷 8c）',
      () async {
    final state = PracticeState();
    final session = makeSession(state);
    rec.nextStop =
        AbRecording(File(r'C:\gb\score\recordings\ab_test.wav'), 800, 48000);
    await session.startRecording();
    host.position = 2.0;
    await tick();
    expect(session.phase, AbRecordPhase.recording);
    final releasing = session.release(); // 录音中释放：先收好尾
    await Future<void>.delayed(const Duration(milliseconds: 1));
    expect(session.phase, AbRecordPhase.idle);
    expect(state.recordings, hasLength(1), reason: '进行中的录音正常落记录');
    expect(host.stops, 1);
    expect(rec.open, isFalse);
    await releasing;
    // 释放后轮询与开始都不再响应。
    host.position = 4.0;
    await tick();
    expect(session.phase, AbRecordPhase.idle);
    await session.startRecording();
    expect(session.phase, AbRecordPhase.idle, reason: '释放后不接受新的开始');
  });

  test('打开录音失败后取消轮询：不再触发收尾提示，可直接重试（缺陷 8a）',
      () async {
    final session = makeSession(PracticeState());
    rec.startError = StateError('设备打不开');
    await session.startRecording();
    host.position = 2.0;
    await tick();
    expect(session.phase, AbRecordPhase.idle);
    expect(session.error, contains('录音打不开'));
    // 定时器已取消：后续位置变化不再触发"播放提前结束"提示。
    host.position = null;
    await tick();
    expect(session.error, contains('录音打不开'),
        reason: '失败后轮询已停，不应再改写提示');
    // 已回空闲：直接重试。
    rec.startError = null;
    await session.startRecording();
    expect(session.phase, AbRecordPhase.countIn);
    await session.stopRecording();
  });

  // —— 真实录音器（测试接缝 + 真文件）路径：配额、对照与删除 ——
  group('真实录音器：配额与列表对照', () {
    late Directory tmp;
    late Directory scoreDir;
    late Directory recDir;
    late AbRecorder realRec;
    late StreamController<Uint8List> mic;

    Future<File> writeWav(String name, List<int> samples) async {
      final dataLen = samples.length * 2;
      final out = Uint8List(44 + dataLen);
      final bd = out.buffer.asByteData();
      void ascii(int off, String s) {
        for (var i = 0; i < s.length; i++) {
          out[off + i] = s.codeUnitAt(i);
        }
      }

      ascii(0, 'RIFF');
      bd.setUint32(4, 36 + dataLen, Endian.little);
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
      bd.setUint32(40, dataLen, Endian.little);
      for (var i = 0; i < samples.length; i++) {
        bd.setInt16(44 + i * 2, samples[i], Endian.little);
      }
      return File('${recDir.path}${Platform.pathSeparator}$name')
          .writeAsBytes(out, flush: true);
    }

    Uint8List chunk(int n) {
      final bd = ByteData(n * 2);
      for (var i = 0; i < n; i++) {
        bd.setInt16(i * 2, i % 97 - 48, Endian.little);
      }
      return bd.buffer.asUint8List();
    }

    setUp(() async {
      // record 插件的 AudioRecorder 构造函数会异步走一次方法通道，
      // 测试环境打桩兜底（同 ab_recorder_test 的做法）。
      TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('com.llfbandit.record/messages'),
              (call) async => null);
      tmp = await Directory.systemTemp.createTemp('guitarbar_ab_session_');
      scoreDir = Directory('${tmp.path}${Platform.pathSeparator}score');
      recDir =
          Directory('${scoreDir.path}${Platform.pathSeparator}recordings');
      await recDir.create(recursive: true);
      host = _FakeHost(scoreDir: scoreDir.path, recordingsDir: recDir.path);
      realRec = AbRecorder();
      mic = StreamController<Uint8List>();
      realRec.recordStreamForTest = (config) async => mic.stream;
    });

    tearDown(() {
      realRec.recordStreamForTest = null;
      unawaited(mic.close());
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    PracticeRecording recordOf(String name) => PracticeRecording(
        file: 'recordings/$name',
        durationMs: 10,
        loopA: 1.0,
        loopB: 5.0,
        createdAt: DateTime(2026, 1, 1));

    test('第 4 条录成后：最旧的记录与文件都被清掉，新记录入库', () async {
      await writeWav('ab_20260101_000001_000.wav', [1, 2, 3]);
      await writeWav('ab_20260101_000002_000.wav', [4, 5, 6]);
      await writeWav('ab_20260101_000003_000.wav', [7, 8, 9]);
      final state = PracticeState(recordings: [
        recordOf('ab_20260101_000001_000.wav'),
        recordOf('ab_20260101_000002_000.wav'),
        recordOf('ab_20260101_000003_000.wav'),
      ]);
      final session = AbRecordSession(
        host: host,
        recorder: realRec,
        state: state,
        pollInterval: const Duration(milliseconds: 10),
        onStateDirty: () => saved.add(saved.length),
      );

      await session.startRecording();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(session.phase, AbRecordPhase.countIn);
      host.position = 2.0;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(session.phase, AbRecordPhase.recording);
      mic.add(chunk(480)); // 10ms 数据
      await Future<void>.delayed(const Duration(milliseconds: 30));
      host.position = 6.0;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(session.phase, AbRecordPhase.idle);
      expect(session.error, isNull);

      // 配额：记录与文件都只剩 3 条，最旧一条（000001）被清。
      expect(state.recordings.length, 3);
      expect(state.recordings.map((r) => r.file.split('/').last),
          isNot(contains('ab_20260101_000001_000.wav')));
      final files = recDir
          .listSync()
          .whereType<File>()
          .map((f) => f.path.split(Platform.pathSeparator).last)
          .toList();
      expect(files.length, 3);
      expect(files.contains('ab_20260101_000001_000.wav'), isFalse);

      // 新记录：文件相对路径 + 当时的 AB 段；列表里排最前（新到旧）。
      expect(saved.length, 1);
      final list = await session.loadRecordings();
      expect(list.length, 3);
      final newest = list.first;
      expect(newest.file, session.lastRecording!.file);
      expect(newest.file, startsWith('recordings/ab_2026'));
      expect(newest.loopA, 2.0);
      expect(newest.loopB, 6.0);
      expect(newest.durationMs, 10);
    });

    test('记录与实际文件对照：文件已删除的记录不列出；单条删除生效',
        () async {
      final f1 = await writeWav('ab_20260101_000001_000.wav', [1]);
      final f2 = await writeWav('ab_20260101_000002_000.wav', [2]);
      final state = PracticeState(recordings: [
        recordOf('ab_20260101_000001_000.wav'),
        recordOf('ab_20260101_000002_000.wav'),
        recordOf('ab_20260101_000003_000.wav'), // 文件不存在
      ]);
      final session = AbRecordSession(
        host: host,
        recorder: realRec,
        state: state,
        onStateDirty: () => saved.add(saved.length),
      );

      var list = await session.loadRecordings();
      expect(list.map((r) => r.file.split('/').last),
          ['ab_20260101_000002_000.wav', 'ab_20260101_000001_000.wav']);

      // 删除单条（列表第一条 = 最新的 000002）：文件与记录一起消失，
      // 并通知保存；state 里指向已不存在文件的 000003 记录保留（展示时
      // 才过滤），所以记录剩 2 条。
      expect(list.first.file, 'recordings/ab_20260101_000002_000.wav');
      await session.deleteRecording(list.first);
      expect(f2.existsSync(), isFalse);
      expect(f1.existsSync(), isTrue);
      expect(state.recordings.length, 2);
      expect(
          state.recordings.map((r) => r.file),
          isNot(contains('recordings/ab_20260101_000002_000.wav')));
      expect(saved.length, 1);
      list = await session.loadRecordings();
      expect(list.map((r) => r.file.split('/').last),
          ['ab_20260101_000001_000.wav']);
    });

    test('麦克风打不开：报错、停播放、不留记录与半截文件', () async {
      realRec.recordStreamForTest =
          (config) async => throw StateError('设备打不开');
      final state = PracticeState();
      final session = AbRecordSession(
        host: host,
        recorder: realRec,
        state: state,
        pollInterval: const Duration(milliseconds: 10),
        onStateDirty: () => saved.add(saved.length),
      );
      await session.startRecording();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      host.position = 2.0;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(session.phase, AbRecordPhase.idle);
      expect(host.stops, 1);
      expect(session.error, contains('录音打不开'));
      expect(state.recordings, isEmpty);
      expect(saved, isEmpty);
      expect(recDir.listSync(), isEmpty); // 不留半截文件
    });
  });
}
