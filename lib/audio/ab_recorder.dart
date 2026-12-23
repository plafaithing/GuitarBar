import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:record/record.dart';

import 'ios_audio_session.dart';

/// 一条干录草稿的信息（文件、时长毫秒、采样率）。
class AbRecording {
  AbRecording(this.file, this.durationMs, this.sampleRate);

  final File file;

  /// 时长（毫秒）。
  final int durationMs;
  final int sampleRate;
}

/// AB 段干录录音引擎：把麦克风采到的 16-bit PCM 流式追加写成 WAV 草稿
/// 文件（48kHz 单声道，头部先写占位、停止时回填），并提供草稿的列举、
/// 数量上限与删除。预备拍、谱声静音、到 B 点自动停止等播放流程由页面
/// 层负责，不在本类。
class AbRecorder {
  static const _rate = 48000;

  final AudioRecorder _rec = AudioRecorder();

  /// 测试接缝：非空时用它替代录音插件的原生流（并跳过权限检查）——
  /// 测试环境没有录音插件的平台通道，也必须能验证整条录音链路。
  @visibleForTesting
  Future<Stream<Uint8List>> Function(RecordConfig config)? recordStreamForTest;

  /// 录音中途出错（设备拔出、采集流断掉等）从这里交给调用方。出错后
  /// 本次录音作废、半截文件已删除，stop() 返回 null。
  final _errors = StreamController<Object>.broadcast();

  /// 录音中途出错时的错误流（广播流，页面在整页生命周期内监听）。
  Stream<Object> get errors => _errors.stream;

  /// 设备端自行结束采集（拔麦等）的通知流：录音器已把已录内容按一次
  /// 完整录音收尾保留成文件，通知带回这条录音的信息（null = 没救回
  /// 内容）。广播流，调用方在整页生命周期内监听（2026-12-14 走查
  /// 缺陷 7：流程层据此按"录音被中断"收尾并生成记录）。
  final _deviceEnded = StreamController<AbRecording?>.broadcast();

  Stream<AbRecording?> get deviceEnded => _deviceEnded.stream;

  IOSink? _sink;
  File? _file;
  StreamSubscription<Uint8List>? _sub;

  /// 已追加的 PCM 字节数（不含 WAV 头）。
  int _bytes = 0;

  /// 开始一条干录：打开麦克风（record 插件流式采集，16 位单声道
  /// 48kHz），在 [directory]（调用方给的"曲谱 recordings 目录"，不存在
  /// 则创建）新建带时间戳、不重名的 WAV 文件，收到的每块 PCM 追加写入。
  /// 返回正在写入的文件。麦克风打不开（无权限 / 设备失败）时抛出可
  /// 理解的错误，不留半截文件。[deviceId] 为空时用系统默认输入设备。
  Future<File> start(String directory, {String? deviceId}) async {
    if (_sink != null) throw StateError('已在录音中');
    final config = RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: _rate,
        numChannels: 1,
        // 平台端只消费 device.id；label 为必填字段，UI 不读它，传空串占位。
        device:
            deviceId == null ? null : InputDevice(id: deviceId, label: ''));
    Stream<Uint8List> raw;
    try {
      raw = recordStreamForTest != null
          ? await recordStreamForTest!(config)
          : (await _rec.hasPermission()
              ? await _rec.startStream(config)
              : throw StateError('麦克风权限被拒绝'));
    } catch (_) {
      // 打开失败（含权限被拒绝）：把可能已打开的采集流收回，原样抛出。
      try {
        await _rec.stop();
      } catch (_) {}
      rethrow;
    }
    // 流打开成功后才建文件：麦克风打不开不会留下半截文件。
    final dir = Directory(directory);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final file = File(_newPath(dir));
    final IOSink sink;
    try {
      sink = file.openWrite(mode: FileMode.write);
      sink.add(_header(0));
    } catch (_) {
      try {
        await _rec.stop();
      } catch (_) {}
      rethrow;
    }
    _file = file;
    _sink = sink;
    noteRecorderStarted();
    _bytes = 0;
    _sub = raw.listen((chunk) {
      _bytes += chunk.lengthInBytes;
      sink.add(chunk);
    }, onError: (Object e) => _fail(e),
        // 设备端自行结束（拔麦等）：已录到的数据有效，按一次完整录音
        // 收尾保留，并通知调用方（流程层据此生成记录）。
        onDone: () => unawaited(_onDeviceEnded()));
    return file;
  }

  // 设备端自行结束采集：收尾保留已录内容，通知带回录音信息。
  Future<void> _onDeviceEnded() async {
    final info = await stop();
    _deviceEnded.add(info);
  }

  /// 结束当前录音：停采集、回填 WAV 头里的长度字段、返回这条录音的
  /// 信息。没有进行中的录音（含已因出错作废）时返回 null，重复调用安全。
  Future<AbRecording?> stop() async {
    if (_sink == null) return null;
    final sink = _sink!;
    final file = _file!;
    _sink = null;
    _file = null;
    await _sub?.cancel();
    _sub = null;
    await sink.flush();
    await sink.close();
    try {
      await _rec.stop();
    } catch (_) {}
    _afterRecStop();
    final dataLen = _bytes;
    await _backfill(file, dataLen);
    return AbRecording(file, (dataLen / (_rate * 2) * 1000).round(), _rate);
  }

  /// 录音中途出错：收尾采集、删掉半截文件，把错误交给 [errors]。
  Future<void> _fail(Object e) async {
    if (_sink == null) return;
    final sink = _sink!;
    final file = _file!;
    _sink = null;
    _file = null;
    await _sub?.cancel();
    _sub = null;
    try {
      await sink.close();
    } catch (_) {}
    try {
      await _rec.stop();
    } catch (_) {}
    _afterRecStop();
    try {
      await file.delete();
    } catch (_) {}
    _errors.add(e);
  }

  /// 采集停掉之后：录音插件会把共享音频会话停掉，曲谱可能还在播，重新激活。
  /// 非 iOS 平台是纯同步空操作，不给停止流程加任何等待。
  void _afterRecStop() {
    noteRecorderStopped();
    if (Platform.isIOS) {
      unawaited(activateAudioSession().catchError((Object _) {}));
    }
  }

  /// 回填 WAV 头：RIFF 块总长（偏移 4）与 data 块长（偏移 40）。
  Future<void> _backfill(File file, int dataLen) async {
    final raf = await file.open(mode: FileMode.append);
    try {
      final patch = ByteData(4);
      patch.setUint32(0, 36 + dataLen, Endian.little);
      await raf.setPosition(4);
      await raf.writeFrom(patch.buffer.asUint8List());
      patch.setUint32(0, dataLen, Endian.little);
      await raf.setPosition(40);
      await raf.writeFrom(patch.buffer.asUint8List());
      await raf.flush();
    } finally {
      await raf.close();
    }
  }

  // 44 字节 WAV 头（16 位 PCM 单声道），布局与 synth.dart 的 wrapWav
  // 保持一致；dataLen 开始写 0 占位，停止时回填。
  Uint8List _header(int dataLen) {
    final out = Uint8List(44);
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
    bd.setUint32(24, _rate, Endian.little);
    bd.setUint32(28, _rate * 2, Endian.little);
    bd.setUint16(32, 2, Endian.little);
    bd.setUint16(34, 16, Endian.little);
    ascii(36, 'data');
    bd.setUint32(40, dataLen, Endian.little);
    return out;
  }

  // recordings 目录下带时间戳的文件名（ab_年月日_时分秒_毫秒.wav）；
  // 同一毫秒内再录时追加序号，保证不重名。
  String _newPath(Directory dir) {
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    String three(int v) => v.toString().padLeft(3, '0');
    final base = 'ab_${t.year}${two(t.month)}${two(t.day)}'
        '_${two(t.hour)}${two(t.minute)}${two(t.second)}_${three(t.millisecond)}';
    var path = '${dir.path}${Platform.pathSeparator}$base.wav';
    var n = 2;
    while (File(path).existsSync()) {
      path = '${dir.path}${Platform.pathSeparator}${base}_$n.wav';
      n++;
    }
    return path;
  }

  /// 读取一条录音供回放：解析 WAV，双声道先逐帧平均混成单声道，再线性
  /// 插值重采样到 44100Hz——引擎（SoundEngine）固定按 44100 单声道播放
  /// PCM，48kHz 数据直接播会变调。返回 16 位单声道 PCM 与采样率（恒
  /// 44100）。
  Future<({Int16List samples, int sampleRate})> readForPlayback(
      String path) async {
    final bytes = await File(path).readAsBytes();
    final (rate, channels, data) = _parseWav(bytes);
    // 注意：sublistView 的范围参数按源数据的元素单位解释，对 Uint8List
    // 就是字节，因此这里不传范围参数（_parseWav 已把 data 截成偶数字节）。
    final mono =
        _toMono(Int16List.sublistView(data), channels);
    return (samples: _resample(mono, rate, 44100), sampleRate: 44100);
  }

  // 解析 WAV：返回（采样率，声道数，data 块字节）。只认 16 位线性 PCM，
  // 其余格式抛 FormatException。
  (int, int, Uint8List) _parseWav(Uint8List bytes) {
    final bd = ByteData.sublistView(bytes);
    String four(int off) => String.fromCharCodes(bytes.sublist(off, off + 4));
    if (bytes.length < 44 || four(0) != 'RIFF' || four(8) != 'WAVE') {
      throw FormatException('不是 WAV 文件');
    }
    int rate = 0;
    int channels = 0;
    Uint8List? data;
    var i = 12;
    while (i + 8 <= bytes.length) {
      final id = four(i);
      final size = bd.getUint32(i + 4, Endian.little);
      if (id == 'fmt ') {
        if (size < 16 ||
            bd.getUint16(i + 8, Endian.little) != 1 ||
            bd.getUint16(i + 22, Endian.little) != 16) {
          throw FormatException('只支持 16 位 PCM WAV');
        }
        channels = bd.getUint16(i + 10, Endian.little);
        rate = bd.getUint32(i + 12, Endian.little);
      } else if (id == 'data') {
        final end = i + 8 + size;
        data = Uint8List.sublistView(
            bytes, i + 8, end > bytes.length ? bytes.length : end);
      }
      i += 8 + size + (size.isOdd ? 1 : 0); // 块按 2 字节对齐
    }
    if (rate <= 0 || channels <= 0 || data == null) {
      throw FormatException('WAV 头不完整');
    }
    if (data.lengthInBytes.isOdd) {
      // data 块长度为奇数（损坏文件）：截掉最后半样本，保证 16 位对齐。
      data = Uint8List.sublistView(data, 0, data.lengthInBytes - 1);
    }
    return (rate, channels, data);
  }

  // 多声道逐帧平均混成单声道；单声道原样返回。
  Int16List _toMono(Int16List s, int channels) {
    if (channels == 1) return s;
    final frames = s.length ~/ channels;
    final out = Int16List(frames);
    for (var i = 0; i < frames; i++) {
      var sum = 0;
      for (var c = 0; c < channels; c++) {
        sum += s[i * channels + c];
      }
      out[i] = (sum / channels).round();
    }
    return out;
  }

  // 线性插值重采样（48k → 44.1k，回听对比够用）。
  Int16List _resample(Int16List s, int srcRate, int dstRate) {
    if (srcRate == dstRate) return s;
    final n = (s.length * dstRate / srcRate).round();
    final out = Int16List(n);
    final step = srcRate / dstRate;
    for (var i = 0; i < n; i++) {
      final pos = i * step;
      final j = pos.floor();
      final k = j + 1 < s.length ? j + 1 : j;
      final frac = pos - j;
      out[i] = (s[j] * (1 - frac) + s[k] * frac).round();
    }
    return out;
  }

  /// 列出目录下的录音草稿（.wav），按时间从新到旧（文件名带时间戳，
  /// 名字倒序即从新到旧），每条带文件与时长。目录不存在返回空表；
  /// 读不出有效头的文件（写了一半等）跳过；数据长度为 0 的空文件
  /// （异常退出残留）不算有效录音，也跳过（见 [pruneOld]）。
  Future<List<AbRecording>> listRecordings(String directory) async {
    final dir = Directory(directory);
    if (!dir.existsSync()) return const [];
    final out = <AbRecording>[];
    for (final f in _wavFiles(dir)) {
      final info = _headerInfo(f);
      // data 块长为 0 的空文件不算有效录音（2026-12-14 走查缺陷 5b）。
      if (info != null && info.$3 > 0) {
        out.add(AbRecording(f, info.$2, info.$1));
      }
    }
    return out;
  }

  // 目录下的 .wav 文件（名字倒序 = 从新到旧）。
  List<File> _wavFiles(Directory dir) => dir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.toLowerCase().endsWith('.wav'))
      .toList()
    ..sort((a, b) => b.path.compareTo(a.path));

  // 从文件头读（采样率，时长毫秒，data 块长）；读不出有效头返回 null。
  (int, int, int)? _headerInfo(File f) {
    RandomAccessFile raf;
    try {
      raf = f.openSync();
    } catch (_) {
      return null;
    }
    try {
      final len = raf.lengthSync();
      if (len < 44) return null;
      final head = raf.readSync(44);
      if (String.fromCharCodes(head.sublist(0, 4)) != 'RIFF') return null;
      final bd = ByteData.sublistView(head);
      final rate = bd.getUint32(24, Endian.little);
      final byteRate = bd.getUint32(28, Endian.little);
      final dataLen = bd.getUint32(40, Endian.little);
      if (rate <= 0 || byteRate <= 0 || dataLen > len - 44) return null;
      return (rate, (dataLen / byteRate * 1000).round(), dataLen);
    } catch (_) {
      return null;
    } finally {
      raf.closeSync();
    }
  }

  /// 只保留目录里最近 [keep] 条（默认 3）录音，超出的从最旧开始删除。
  /// 数据长度为 0 的空文件（异常退出残留）不算有效录音、不占名额，
  /// 清理时顺手删掉。单个文件删除失败（被占用等）跳过，不中断其余删除。
  Future<void> pruneOld(String directory, {int keep = 3}) async {
    final dir = Directory(directory);
    if (!dir.existsSync()) return;
    var kept = 0;
    for (final f in _wavFiles(dir)) {
      final info = _headerInfo(f);
      if (info == null) continue; // 读不出有效头（写了一半等）：不动
      if (info.$3 <= 0) {
        try {
          await f.delete();
        } catch (_) {}
        continue;
      }
      kept++;
      if (kept > keep) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
  }

  /// 删除单条录音文件。文件已不存在时静默返回。
  Future<void> deleteRecording(String path) async {
    final f = File(path);
    if (f.existsSync()) await f.delete();
  }
}
