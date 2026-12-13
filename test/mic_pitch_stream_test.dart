import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/mic_pitch_stream.dart';
import 'package:guitarbar/audio/pitch_detector.dart';
import 'package:record/record.dart';

// 假 WASAPI 通道：模拟原生采集事件（格式映射 / 样本块 / 错误 / 无响应）。
class _FakeWasapi extends MockStreamHandler {
  _FakeWasapi({this.setup});
  final void Function(MockStreamHandlerEventSink events, Object? arguments)?
      setup;
  MockStreamHandlerEventSink? sink;
  Object? lastArgs;

  @override
  void onListen(Object? arguments, MockStreamHandlerEventSink events) {
    lastArgs = arguments;
    sink = events;
    setup?.call(events, arguments);
  }

  @override
  void onCancel(Object? arguments) {}
}

// 录音插件替代流：recordStreamForTest 接缝用，同时记录是否被调用。
class _FakeRecord {
  final opened = <RecordConfig>[];
  StreamController<Uint8List>? controller;

  /// 不为空时，打开录音先等它完成（模拟打开设备需要时间）。
  Completer<void>? openGate;

  Future<Stream<Uint8List>> call(RecordConfig config) async {
    opened.add(config);
    if (openGate != null) await openGate!.future;
    // 每次打开都是新控制器：流只能被监听一次（多次 start 会话各自一条）。
    return (controller = StreamController<Uint8List>()).stream;
  }
}

final _wasapi = const EventChannel('guitarbar/wasapi_capture');

void _install(_FakeWasapi handler) {
  TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
      .setMockStreamHandler(_wasapi, handler);
}

// 交错正弦样本块（32 位浮点或 16 位整数）。
Uint8List _sineChunk({
  required int rate,
  required int ch,
  required bool float32,
  required double amp,
  required double freq,
  required int frames,
}) {
  final bytesPer = float32 ? 4 : 2;
  final bd = ByteData(frames * ch * bytesPer);
  for (var i = 0; i < frames; i++) {
    final v = amp * math.sin(2 * math.pi * freq * i / rate);
    for (var c = 0; c < ch; c++) {
      if (float32) {
        bd.setFloat32((i * ch + c) * 4, v, Endian.little);
      } else {
        bd.setInt16((i * ch + c) * 2, (v * 32767).round(), Endian.little);
      }
    }
  }
  return bd.buffer.asUint8List();
}

// 双声道 32 位浮点块：一个直流偏移上叠着幅度为 amp 的 440Hz 琴声。
Uint8List _dcChunk({required double dc, required double amp, required int frames}) {
  final bd = ByteData(frames * 2 * 4);
  for (var i = 0; i < frames; i++) {
    final v = dc + amp * math.sin(2 * math.pi * 440 * i / 48000);
    bd.setFloat32(i * 8, v, Endian.little);
    bd.setFloat32(i * 8 + 4, v, Endian.little);
  }
  return bd.buffer.asUint8List();
}

Uint8List _zeroChunk({required int ch, required bool float32, int frames = 2048}) {
  final bytesPer = float32 ? 4 : 2;
  return Uint8List(frames * ch * bytesPer);
}

Future<void> _pump() async {
  await Future<void>.delayed(const Duration(milliseconds: 30));
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    // 录音插件的方法通道打桩，让 stop()/dispose() 在测试环境安全返回。
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async => null);
  });

  tearDown(() async {
    MicPitchStream.I.recordStreamForTest = null;
    await MicPitchStream.I.stop();
  });

  test('WASAPI 通道（原始模式）：跳过启动过程；之后底噪不唤醒，琴声才送进音高检测', () async {
    final handler = _FakeWasapi(setup: (events, args) {
      expect(args, {'deviceId': 'mock-device', 'preferRaw': true},
          reason: '监听参数按约定透传设备 id');
      events.success(const {
        'type': 'format',
        'sampleRate': 48000,
        'channels': 2,
        'format': 'float32',
        'raw': true,
      });
    });
    _install(handler);
    final record = _FakeRecord();
    MicPitchStream.I.recordStreamForTest = record.call;

    final events = <PitchEstimate?>[];
    final stream = await MicPitchStream.I.start(deviceId: 'mock-device');
    final sub = stream.listen(events.add);
    await _pump();

    expect(MicPitchStream.I.captureMode, 'wasapi-raw');
    expect(MicPitchStream.I.sampleRate, 48000);
    expect(record.opened, isEmpty, reason: 'WASAPI 就绪时不回退录音插件');

    // 启动过程：原始模式下开头 1 秒（48000 帧）丢弃，哪怕这段数据顶到
    // 满幅度（本机实测：刚打开时输出先顶满、再带着直流偏移慢慢消退）。
    handler.sink!.success(_sineChunk(
        rate: 48000, ch: 2, float32: true, amp: 9.9, freq: 440, frames: 48000));
    await _pump();
    expect(MicPitchStream.I.windowCount, 0, reason: '启动过程的数据不进音高检测');
    expect(events, isEmpty);

    // 环境底噪（本机实测约 0.02）：电平保持原值，不唤醒音量闸。
    handler.sink!.success(_sineChunk(
        rate: 48000, ch: 2, float32: true, amp: 0.028, freq: 440, frames: 8192));
    await _pump();
    expect(MicPitchStream.I.lastRms, closeTo(0.0198, 0.002), reason: '电平不缩放');
    expect(MicPitchStream.I.noiseFloor, closeTo(0.0198, 0.002));
    expect(MicPitchStream.I.attackLevel, greaterThan(0.06), reason: '门槛跟着底噪抬高');
    expect(events.whereType<PitchEstimate>(), isEmpty, reason: '底噪不送进音高检测');

    // 琴声：明显高于底噪。
    handler.sink!.success(_sineChunk(
        rate: 48000, ch: 2, float32: true, amp: 0.5, freq: 440, frames: 8192));
    await _pump();

    final pitches = events.whereType<PitchEstimate>().toList();
    expect(pitches, isNotEmpty);
    expect(pitches.first.freq, closeTo(440, 25));

    await MicPitchStream.I.stop();
    await sub.cancel();
  });

  test('WASAPI 通道（普通模式，16 位整数）：开头 2 秒丢弃，之后正常解算', () async {
    final handler = _FakeWasapi(setup: (events, args) {
      events.success(const {
        'type': 'format',
        'sampleRate': 48000,
        'channels': 1,
        'format': 'int16',
        'raw': false,
      });
    });
    _install(handler);
    MicPitchStream.I.recordStreamForTest = _FakeRecord().call;

    final events = <PitchEstimate?>[];
    final stream = await MicPitchStream.I.start();
    final sub = stream.listen(events.add);
    await _pump();

    expect(MicPitchStream.I.captureMode, 'wasapi');
    expect(MicPitchStream.I.sampleRate, 48000);

    // 启动过程在普通模式下更长（直流偏移消退得慢）：开头 2 秒丢弃。
    handler.sink!.success(_sineChunk(
        rate: 48000, ch: 1, float32: false, amp: 0.3, freq: 220, frames: 95999));
    await _pump();
    expect(MicPitchStream.I.windowCount, 0);

    // 这一块的前 1 帧补满 2 秒，其余是很低的环境底噪，用来建立底噪估计。
    handler.sink!.success(_sineChunk(
        rate: 48000, ch: 1, float32: false, amp: 0.001, freq: 440, frames: 8193));
    await _pump();
    handler.sink!.success(_sineChunk(
        rate: 48000, ch: 1, float32: false, amp: 0.08, freq: 220, frames: 8192));
    await _pump();

    final pitches = events.whereType<PitchEstimate>().toList();
    expect(pitches, isNotEmpty);
    expect(pitches.first.freq, closeTo(220, 15));

    await MicPitchStream.I.stop();
    await sub.cancel();
  });

  test('隔直：缓慢变化的直流偏移不计入音量', () async {
    final handler = _FakeWasapi(setup: (events, args) {
      events.success(const {
        'type': 'format',
        'sampleRate': 48000,
        'channels': 2,
        'format': 'float32',
        'raw': true,
      });
    });
    _install(handler);
    MicPitchStream.I.recordStreamForTest = _FakeRecord().call;

    final stream = await MicPitchStream.I.start();
    final sub = stream.listen((_) {});
    await _pump();
    handler.sink!.success(_zeroChunk(ch: 2, float32: true, frames: 48000));
    await _pump();

    // 一个 +0.3 的直流偏移上叠着幅度 0.02 的琴声：隔直之后窗口里只剩
    // 琴声，最后一个窗口的电平约 0.014；不隔直的话会是 0.3 左右。
    handler.sink!.success(_dcChunk(dc: 0.3, amp: 0.02, frames: 16384));
    await _pump();
    expect(MicPitchStream.I.lastRms, closeTo(0.0141, 0.004));
    expect(MicPitchStream.I.gateWakes, 1,
        reason: '只有开头还没隔干净的那个窗口会让音量闸醒来一次');

    await MicPitchStream.I.stop();
    await sub.cancel();
  });

  test('WASAPI 通道报错误事件时回退到 record 流程', () async {
    _install(_FakeWasapi(
        setup: (events, args) =>
            events.error(code: 'open_failed', message: '设备被占用')));
    final record = _FakeRecord();
    MicPitchStream.I.recordStreamForTest = record.call;

    final events = <PitchEstimate?>[];
    final stream = await MicPitchStream.I.start();
    final sub = stream.listen(events.add);
    await _pump();

    expect(MicPitchStream.I.captureMode, 'record');
    expect(MicPitchStream.I.sampleRate, 48000,
        reason: 'record 路径按候选表首选 48000Hz 打开');
    expect(record.opened.single.sampleRate, 48000);
    expect(record.opened.single.numChannels, 1);

    // 先来一段很低的环境底噪建立底噪估计，再来琴声。
    record.controller!.add(_sineChunk(
        rate: 48000, ch: 1, float32: false, amp: 0.001, freq: 440, frames: 8192));
    record.controller!.add(_sineChunk(
        rate: 48000, ch: 1, float32: false, amp: 0.06, freq: 330, frames: 8192));
    await _pump();

    final pitches = events.whereType<PitchEstimate>().toList();
    expect(pitches, isNotEmpty);
    expect(pitches.first.freq, closeTo(330, 20));

    await MicPitchStream.I.stop();
    await sub.cancel();
  });

  test('gateWakes/shortWakes 计数；重新开始监听时清零；stop 后 captureMode 清空',
      () async {
    _install(_FakeWasapi(
        setup: (events, args) =>
            events.error(code: 'open_failed', message: 'x')));
    final record = _FakeRecord();
    MicPitchStream.I.recordStreamForTest = record.call;

    final stream = await MicPitchStream.I.start();
    final sub = stream.listen((_) {});
    await _pump();

    // 以 2048 样本为块喂入（恰好一 hop 一个窗口）。滑窗有重叠（窗长
    // 4096），一块有声会出现在相邻两窗里，时序为：
    // 两块静音出第 1 窗 → 一块有声唤醒（其尾部让下一窗保持唤醒）→
    // 五块静音在第 3 个静音窗回睡（短唤醒）→ 再一声再次唤醒。
    // "安静"用幅度很低的数据而不是全零：音量闸用见过的最低电平估计底噪，
    // 全零的数字静音不参与估计。
    final quiet = _sineChunk(
        rate: 48000, ch: 1, float32: false, amp: 0.001, freq: 440, frames: 2048);
    final loud = _sineChunk(
        rate: 48000, ch: 1, float32: false, amp: 0.05, freq: 440, frames: 2048);
    record.controller!
      ..add(quiet)
      ..add(quiet)
      ..add(loud)
      ..add(quiet)
      ..add(quiet)
      ..add(quiet)
      ..add(quiet)
      ..add(quiet)
      ..add(loud);
    await _pump();

    expect(MicPitchStream.I.captureMode, 'record');
    expect(MicPitchStream.I.gateWakes, 2);
    expect(MicPitchStream.I.shortWakes, 1,
        reason: '唤醒后 3 个静音窗之内回睡计一次短唤醒');

    // 重新开始监听：诊断字段清零。
    await MicPitchStream.I.stop();
    expect(MicPitchStream.I.captureMode, '');
    final stream2 = await MicPitchStream.I.start();
    final sub2 = stream2.listen((_) {});
    await _pump();
    expect(MicPitchStream.I.gateWakes, 0);
    expect(MicPitchStream.I.shortWakes, 0);
    expect(MicPitchStream.I.captureMode, 'record');

    await MicPitchStream.I.stop();
    await sub.cancel();
    await sub2.cancel();
  });

  test('回退到录音插件的过程中监听被停止：刚打开的录音被关掉，不留没人监听的采集流', () async {
    final handler = _FakeWasapi(
        setup: (events, args) => events.success(const {
              'type': 'format',
              'sampleRate': 48000,
              'channels': 2,
              'format': 'float32',
              'raw': true,
            }));
    _install(handler);
    final record = _FakeRecord()..openGate = Completer<void>();
    MicPitchStream.I.recordStreamForTest = record.call;
    // 记录录音插件收到的调用，用来确认"停止录音"确实被调用过。
    final methods = <String>[];
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async {
              methods.add(call.method);
              return null;
            });

    final stream = await MicPitchStream.I.start();
    final sub = stream.listen((_) {});
    await _pump();
    expect(MicPitchStream.I.captureMode, 'wasapi-raw');

    // 原生通道中途出错 → 回退到录音插件；打开录音的调用正停在等待上。
    handler.sink!.error(code: 'device_lost', message: '设备已断开');
    await _pump();
    expect(record.opened, hasLength(1));

    // 等待期间监听被停止，录音随后才打开完成。
    await MicPitchStream.I.stop();
    final stopsBefore = methods.where((m) => m == 'stop').length;
    record.openGate!.complete();
    await _pump();
    expect(methods.where((m) => m == 'stop').length, stopsBefore + 1,
        reason: '打开完成时发现监听已停止，要把刚打开的录音关掉');
    expect(MicPitchStream.I.captureMode, '');
    await sub.cancel();
  });

  test('WASAPI 通道迟迟不回格式信息（约 4 秒）也回退到 record', () async {
    _install(_FakeWasapi()); // 监听后什么都不发
    final record = _FakeRecord();
    MicPitchStream.I.recordStreamForTest = record.call;

    final stream = await MicPitchStream.I.start();
    final sub = stream.listen((_) {});
    await _pump();

    expect(MicPitchStream.I.captureMode, 'record');
    expect(record.opened, isNotEmpty);

    await MicPitchStream.I.stop();
    await sub.cancel();
  });
}
