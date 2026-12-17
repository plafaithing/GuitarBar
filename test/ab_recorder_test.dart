import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/ab_recorder.dart';
import 'package:record/record.dart';

// 录音插件替代流：recordStreamForTest 接缝用，记录传入的采集配置。
class _FakeMic {
  RecordConfig? opened;
  final controller = StreamController<Uint8List>();

  Future<Stream<Uint8List>> call(RecordConfig config) async {
    opened = config;
    return controller.stream;
  }
}

// 16 位小端 PCM 块。
Uint8List _chunk(List<int> samples) {
  final bd = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    bd.setInt16(i * 2, samples[i], Endian.little);
  }
  return bd.buffer.asUint8List();
}

// 手搓一个 WAV 文件（与引擎产出的布局一致），供列举 / 删除 / 读取测试用。
Future<File> _writeWav(Directory dir, String name,
    {int rate = 48000, int channels = 1, required List<int> samples}) async {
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
  bd.setUint16(22, channels, Endian.little);
  bd.setUint32(24, rate, Endian.little);
  bd.setUint32(28, rate * channels * 2, Endian.little);
  bd.setUint16(32, channels * 2, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bd.setUint32(40, dataLen, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    bd.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return File('${dir.path}${Platform.pathSeparator}$name')
      .writeAsBytes(out, flush: true);
}

Future<void> _pump() async {
  await Future<void>.delayed(const Duration(milliseconds: 30));
}

String _nameOf(File f) => f.path.split(Platform.pathSeparator).last;

void main() {
  late Directory tmp;
  late AbRecorder rec;
  late _FakeMic mic;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // 录音插件的方法通道打桩，让 stop() 在测试环境安全返回。
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.record/messages'),
            (call) async => null);
    tmp = await Directory.systemTemp.createTemp('guitarbar_ab_test_');
    rec = AbRecorder();
    mic = _FakeMic();
    rec.recordStreamForTest = mic.call;
  });

  tearDown(() {
    rec.recordStreamForTest = null;
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('录出的 WAV：文件名带时间戳，头部字段与样本内容与送入的数据一致', () async {
    final file = await rec.start(tmp.path);
    expect(_nameOf(file), matches(RegExp(r'^ab_\d{8}_\d{6}_\d{3}\.wav$')));
    expect(mic.opened!.encoder, AudioEncoder.pcm16bits);
    expect(mic.opened!.sampleRate, 48000);
    expect(mic.opened!.numChannels, 1);

    final a = [for (var i = 0; i < 480; i++) (i % 97) - 48];
    final b = [for (var i = 0; i < 480; i++) 100 - (i % 31)];
    mic.controller.add(_chunk(a));
    mic.controller.add(_chunk(b));
    await _pump(); // 等两块数据送达并落盘

    final info = await rec.stop();
    expect(info, isNotNull);
    expect(info!.file.path, file.path);
    expect(info.sampleRate, 48000);
    expect(info.durationMs, 20); // 960 样本 / 48kHz

    final bytes = await file.readAsBytes();
    final bd = bytes.buffer.asByteData();
    expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(bytes.sublist(8, 12)), 'WAVE');
    expect(bd.getUint16(20, Endian.little), 1); // PCM
    expect(bd.getUint16(22, Endian.little), 1); // 单声道
    expect(bd.getUint32(24, Endian.little), 48000); // 采样率
    expect(bd.getUint16(34, Endian.little), 16); // 位深
    expect(bd.getUint32(40, Endian.little), 1920); // data 块长
    expect(bd.getUint32(4, Endian.little), 36 + 1920); // RIFF 总长
    expect(bytes.length, 44 + 1920);
    expect([
      for (var i = 0; i < 960; i++) bd.getInt16(44 + i * 2, Endian.little)
    ], [...a, ...b]);
  });

  test('未开始就 stop 与重复 stop 都安全', () async {
    expect(await rec.stop(), isNull);
    await rec.start(tmp.path);
    mic.controller.add(_chunk([1, -1]));
    await _pump();
    expect(await rec.stop(), isNotNull);
    expect(await rec.stop(), isNull);
    expect(await rec.stop(), isNull);
  });

  test('只保留最近 3 条：5 条时删掉最旧的 2 条', () async {
    for (var i = 1; i <= 5; i++) {
      await _writeWav(tmp, 'ab_20261214_00000${i}_000.wav',
          samples: [for (var j = 0; j < 480; j++) j % 5]);
    }
    await rec.pruneOld(tmp.path);
    final left = await rec.listRecordings(tmp.path);
    expect(left.map((r) => _nameOf(r.file)), [
      'ab_20261214_000005_000.wav',
      'ab_20261214_000004_000.wav',
      'ab_20261214_000003_000.wav'
    ]);
    expect(left.map((r) => r.durationMs), everyElement(10));
    expect(
        File(
            '${tmp.path}${Platform.pathSeparator}ab_20261214_000005_000.wav')
            .existsSync(),
        isTrue);
    expect(
        File(
            '${tmp.path}${Platform.pathSeparator}ab_20261214_000002_000.wav')
            .existsSync(),
        isFalse);
    expect(
        File(
            '${tmp.path}${Platform.pathSeparator}ab_20261214_000001_000.wav')
            .existsSync(),
        isFalse);
  });

  test('删除单条录音；重复删除不报错', () async {
    final f = await _writeWav(tmp, 'ab_20261214_000001_000.wav', samples: [1]);
    await _writeWav(tmp, 'ab_20261214_000002_000.wav', samples: [2]);
    await rec.deleteRecording(f.path);
    expect(f.existsSync(), isFalse);
    expect((await rec.listRecordings(tmp.path)).length, 1);
    await rec.deleteRecording(f.path); // 已不存在：静默
  });

  test('48kHz 录音读回是 44100Hz，样本点数符合比例', () async {
    await rec.start(tmp.path);
    mic.controller.add(_chunk([for (var i = 0; i < 4800; i++) (i % 8) * 100]));
    await _pump();
    final info = await rec.stop();
    final play = await rec.readForPlayback(info!.file.path);
    expect(play.sampleRate, 44100);
    expect(play.samples.length, 4410); // 4800 × 44100 / 48000
  });

  test('双声道 WAV 先逐帧混成单声道再重采样', () async {
    final f = await _writeWav(tmp, 'ab_20261214_000001_000.wav',
        rate: 44100, channels: 2, samples: [1000, 500, -1000, 500]);
    final play = await rec.readForPlayback(f.path);
    expect(play.sampleRate, 44100);
    expect(play.samples.length, 2);
    expect(play.samples[0], 750);
    expect(play.samples[1], -250);
  });

  test('流中途出错：错误交给调用方，不留损坏的文件', () async {
    final got = <Object>[];
    final sub = rec.errors.listen(got.add);
    final file = await rec.start(tmp.path);
    mic.controller.addError(StateError('采集流中断'));
    await _pump();
    expect(got.single, isA<StateError>());
    expect(file.existsSync(), isFalse);
    expect(await rec.stop(), isNull);
    await sub.cancel();
  });

  test('麦克风打不开：start 抛出错误，不留半截文件', () async {
    rec.recordStreamForTest = (config) async => throw StateError('设备打不开');
    await expectLater(rec.start(tmp.path), throwsStateError);
    expect(tmp.listSync(), isEmpty);
  });

  test('0 数据空文件（异常退出残留）不算有效录音：列举跳过、清理时顺手删（缺陷 5b）',
      () async {
    final junk =
        await _writeWav(tmp, 'ab_20261214_000009_000.wav', samples: []);
    await _writeWav(tmp, 'ab_20261214_000008_000.wav',
        samples: [for (var j = 0; j < 480; j++) j % 5]);
    // 列举：只有有效的那条，空文件不占名额。
    final list = await rec.listRecordings(tmp.path);
    expect(list.map((r) => _nameOf(r.file)), ['ab_20261214_000008_000.wav']);
    // 清理：空文件顺手删掉，有效文件保留。
    await rec.pruneOld(tmp.path);
    expect(junk.existsSync(), isFalse);
    expect(
        File(
            '${tmp.path}${Platform.pathSeparator}ab_20261214_000008_000.wav')
            .existsSync(),
        isTrue);
    expect((await rec.listRecordings(tmp.path)), hasLength(1));
  });

  test('设备端结束（拔麦）：已录内容自动收尾保留，deviceEnded 通知带回信息（缺陷 7）',
      () async {
    final got = <AbRecording?>[];
    final sub = rec.deviceEnded.listen(got.add);
    final file = await rec.start(tmp.path);
    mic.controller.add(_chunk([for (var i = 0; i < 480; i++) 100]));
    await _pump();
    await mic.controller.close(); // 设备端结束采集
    await _pump();
    expect(got, hasLength(1));
    expect(got.single!.file.path, file.path);
    expect(got.single!.durationMs, 10);
    expect(file.existsSync(), isTrue, reason: '已录内容保留成文件');
    expect(await rec.stop(), isNull, reason: '已自行收尾，重复 stop 安全');
    await sub.cancel();
  });
}
