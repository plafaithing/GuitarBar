// 试听测试替身（GuitarBar-Guitar-Audio.md）：记录音源文件、弦号、目标
// MIDI、倍率、发声顺序/延迟、停止事件与降级次数。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:guitarbar/audio/guitar_audition.dart';
import 'package:guitarbar/audio/sample_tuning.dart';

class FakeAuditionPlayer implements AuditionPlayer {
  final List<String> assetRequests = [];
  final List<String> oggLoads = [];
  final List<({String sample, double scale, double volume, Duration delay})>
      plays = [];
  final List<int> stopped = [];
  final List<String> disposed = [];
  int pcmLoads = 0;
  bool engineDown = false;
  final Set<String> failFiles = {};
  final Map<String, Completer<void>> gates = {};
  final Set<int> _alive = {};
  int _nextVoice = 1;
  int _nextPcm = 1;

  Future<Uint8List> loadAsset(String path) async {
    assetRequests.add(path);
    final name = path.split('/').last;
    final gate = gates[name];
    if (gate != null) await gate.future;
    return Uint8List(0);
  }

  /// 正在发声的声部自然结束（测 isSounding 结束后的恢复）。
  void finishAll() => _alive.clear();

  int get aliveCount => _alive.length;

  @override
  Future<void> prepare() async {
    if (engineDown) throw StateError('引擎不可用');
  }

  @override
  Future<AuditionSample> loadOgg(String key, Uint8List bytes) async {
    oggLoads.add(key);
    final gate = gates[key];
    if (gate != null) await gate.future;
    if (failFiles.contains(key)) throw StateError('解码失败');
    return AuditionSample('ogg:$key');
  }

  @override
  Future<AuditionSample> loadPcm(Int16List pcm) async {
    pcmLoads++;
    return AuditionSample('pcm:${_nextPcm++}');
  }

  @override
  AuditionVoice play(AuditionSample source,
      {double scale = 1, double volume = 1}) {
    plays.add((
      sample: source.raw as String,
      scale: scale,
      volume: volume,
      delay: Duration.zero
    ));
    final v = _nextVoice++;
    _alive.add(v);
    return AuditionVoice(v);
  }

  @override
  AuditionVoice playAfter(AuditionSample source,
      {required Duration delay, double scale = 1, double volume = 1}) {
    plays.add((
      sample: source.raw as String,
      scale: scale,
      volume: volume,
      delay: delay
    ));
    final v = _nextVoice++;
    _alive.add(v);
    return AuditionVoice(v);
  }

  @override
  Duration now() => Duration.zero;

  @override
  void holdDevice() {}

  @override
  void releaseDevice() {}

  @override
  Future<void> stop(AuditionVoice voice) async {
    stopped.add(voice.id);
    _alive.remove(voice.id);
  }

  @override
  void setVolume(AuditionVoice voice, double volume) {}

  @override
  bool isAlive(AuditionVoice voice) => _alive.contains(voice.id);

  @override
  Future<void> disposeSource(AuditionSample source) async {
    disposed.add(source.raw as String);
  }
}

GuitarAudition fakeAudition(FakeAuditionPlayer player) =>
    GuitarAudition(player: player, assetLoader: player.loadAsset);

/// 采样文件名里的弦号（6 = 最粗弦；pcm 合成音源返回 null）。
int? sampleStringOf(String sample) {
  final m = RegExp(r'-(\d)[A-G]#?\d+-\d{3}-none-none\.ogg$').firstMatch(sample);
  return m == null ? null : int.parse(m.group(1)!);
}

/// 采样文件名末尾三位数字 = 采样自身的 MIDI（pcm 合成音源返回 null）。
int? sampleMidiOf(String sample) {
  final m = RegExp(r'-(\d{3})-none-none\.ogg$').firstMatch(sample);
  return m == null ? null : int.parse(m.group(1)!);
}

/// 替身记录的采样名 `ogg:<file>` → 采样文件名（pcm 合成音源返回 null）。
String? sampleFileOf(String sample) {
  if (sampleMidiOf(sample) == null) return null;
  return sample.startsWith('ogg:') ? sample.substring(4) : sample;
}

/// 采样 [sample] 的实测音准倍率校正（按替身记录的采样文件名）。
double sampleCorrectionOf(String sample) =>
    sampleSpeedCorrection(sampleFileOf(sample)!);

/// 发声的相对目标音高（采样 MIDI × 移调 × A4 换算，除去采样实测音准校正，
/// 校正只抵消采样自身偏差、不改变目标音高）。
double soundingMidiOf(
    ({String sample, double scale, double volume, Duration delay}) p,
    double a4) {
  final file = sampleFileOf(p.sample);
  if (file == null) throw StateError('不是采样音源：${p.sample}');
  final midi = sampleMidiOf(file)!;
  return midi +
      12 * math.log(p.scale * 440 / a4 / sampleSpeedCorrection(file)) / math.ln2;
}

/// 换算后的实际频率。
double soundingHzOf(
    ({String sample, double scale, double volume, Duration delay}) p,
    double a4) {
  final midi = soundingMidiOf(p, a4);
  return a4 * math.pow(2, (midi - 69) / 12).toDouble();
}
