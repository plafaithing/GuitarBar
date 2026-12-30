import 'dart:typed_data';

import 'package:flutter_soloud/flutter_soloud.dart';

import 'synth.dart';
import 'diag_log.dart';
import 'ios_audio_session.dart';

/// flutter_soloud 门面：全应用唯一音频入口。接口保持稳定，
/// 将来若要换回其他音频栈，只需重写本类。
class SoundEngine {
  SoundEngine._();
  static final SoundEngine I = SoundEngine._();

  Future<void>? _initFuture;
  int _counter = 0;

  /// Future 备忘录：并发调用共享同一次初始化，失败后允许重试
  Future<void> init() => _initFuture ??= _doInit();

  Future<void> _doInit() async {
    try {
      // iOS：会话必须在引擎初始化（内部即启动输出设备）之前配好并激活，
      // 否则设备对着未激活的会话空转，不出声也不报错。
      await activateAudioSession();
      await SoLoud.instance.init(sampleRate: 44100, channels: Channels.mono);
    } catch (_) {
      _initFuture = null; // 允许重试
      rethrow;
    }
    // 设备自动启动失败后的重试（2026-12-09）：设备空闲自停后，引擎靠
    // "排入声部 / 保持运行时自动重启"恢复；重启失败时只发事件，不出声也
    // 不报错，引擎时钟冻结，采样播放的时间轴随之停住。按引擎文档给的
    // 恢复方式隔 300ms 再启动一次；仍失败就等下次起播（起播时显式启动，
    // 失败会提示用户）。
    SoLoud.instance.audioDeviceStartFailures.listen((_) async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      try {
        await activateAudioSession();
        await SoLoud.instance.startAudioDevice();
      } catch (_) {}
    });
  }

  /// 原始 16-bit 单声道 PCM → 加载为可播放音源
  Future<AudioSource> loadPcm(Int16List samples) async {
    await init();
    return SoLoud.instance.loadMem(
        'gen-${_counter++}', wrapWav(samples),
        mode: LoadMode.memory);
  }

  SoundHandle play(AudioSource src, {bool loop = false}) =>
      SoLoud.instance.play(src, looping: loop);

  /// 立即发声并指定相对速度（第 19 个成员，试听移调用）：移调倍率直接
  /// 交给 soloud 的 play(scale)，不经调度、延迟最低。
  SoundHandle playScaled(AudioSource src, {double scale = 1, double volume = 1}) =>
      SoLoud.instance.play(src, volume: volume, scale: scale);

  Duration position(SoundHandle h) => SoLoud.instance.getPosition(h);

  Future<void> stop(SoundHandle h) => SoLoud.instance.stop(h);

  Future<void> disposeSource(AudioSource src) =>
      SoLoud.instance.disposeSource(src);

  /// 关机清理（门面第 7 个成员，冻结接口的追加）：拆除 soloud 引擎——
  /// 引擎拆除即停止全部活动句柄与音源（未持句柄登记簿，一步到位）。
  /// 重复调用安全（未初始化时 deinit 抛错，此处吞掉）。
  /// deinit 为同步 void 调用（非 Future）。
  Future<void> shutdown() async {
    try {
      SoLoud.instance.deinit();
    } catch (_) {}
  }

  /// 曲终检测：句柄是否仍挂在活动声音上（自然播完即失效）。
  /// 冻结接口的追加（门面第 8 个成员，先例见 shutdown）：ScorePlayer 的
  /// 50ms tick 用它区分"播放中/曲终"，替代位置启发式。
  bool getIsValidVoiceHandle(SoundHandle h) =>
      SoLoud.instance.getIsValidVoiceHandle(h);

  /// 暂停/恢复句柄（第 9 个成员，照冻结接口追加先例）。soloud 语义：
  /// true=暂停（position 冻结在暂停点，句柄仍有效）、false=从暂停点继续。
  /// flutter_soloud 5.2.1 签名：void setPause(SoundHandle, bool)。
  void setPause(SoundHandle h, bool paused) =>
      SoLoud.instance.setPause(h, paused);

  /// ogg 等压缩音频字节 → 可播放音源（第 10 个成员，制谱基准 采样库用）。
  /// loadMem 原生解码 ogg 容器（非 RAW PCM）；mode=memory 全量驻留防寻址卡顿。
  Future<AudioSource> loadOgg(String key, Uint8List bytes) async {
    await init();
    return SoLoud.instance.loadMem(key, bytes, mode: LoadMode.memory);
  }

  /// 引擎时钟（第 11 个成员）：playScheduled 的绝对时基。设备停摆时冻结，
  /// 预调度声音的偏移量在设备恢复后保持不变。
  Duration engineNow() => SoLoud.instance.getEngineTime();

  /// 绝对引擎时刻起播（第 12 个成员）：采样精确的节奏性调度；scale =
  /// **播放速率**（soloud playScheduled.scale——变速播放的声部速率，
  /// 2026-11-10 实时变速修复：此前恒 1.0 只用于移调，0.5x/0.25x 无效
  /// 根因；重移调叠加 = 移调值 × 变速率）。atTime 已过则尽快起播。
  /// duration 非空时到点自动停（闷音短音用）；[volume] 0-1。
  SoundHandle scheduleAt(
    AudioSource src, {
    required Duration atTime,
    double scale = 1,
    Duration? duration,
    double volume = 1,
  }) =>
      SoLoud.instance.playScheduled(src, atTime,
          volume: volume, scale: scale, duration: duration ?? Duration.zero);

  /// 已调度声部的实时变速（2026-11-10 实时变速：soloud setRelativePlaySpeed
  /// ——播放中改速率不停顿、音高随速率变（采样变速自然变调，制谱基准 采样
  /// 变速同此行为）。失败静默（句柄失效非致命）。
  void setVoiceSpeed(SoundHandle h, double speed) {
    try {
      SoLoud.instance.setRelativePlaySpeed(h, speed.clamp(0.05, 8.0));
    } catch (_) {}
  }

  /// 活跃声部上限（第 13 个成员，默认 16）：逐音采样 + 自然衰减会并发
  /// 叠加多条余振，16 不够（KS 路径是单条 PCM 流无此约束）。
  void setMaxActiveVoiceCount(int count) =>
      SoLoud.instance.setMaxActiveVoiceCount(count);

  /// 句柄内定位（第 14 个成员，进度条拖动/点音起播用）：KS 路径 PCM 流
  /// 直接跳位；暂停中 seek 后 position 冻结在新位置。
  void seek(SoundHandle h, Duration time) => SoLoud.instance.seek(h, time);

  /// 激活音源的 PitchShift 滤镜（第 15 个成员，滑音音效用）：激活是
  /// source 级一次性；shift 参数按句柄独立设置（未设句柄默认 1.0 = 不移调，
  /// 非滑音 voice 无感）。
  void activatePitchShift(AudioSource src) {
    try {
      src.filters.pitchShiftFilter.activate();
    } catch (_) {}
  }

  /// 设置某句柄的 PitchShift 值（1.0 = 不移调；滑音 ramp 用）。
  void setPitchShift(AudioSource src, SoundHandle h, double v) {
    try {
      src.filters.pitchShiftFilter
          .shift(soundHandle: h)
          .value = v.clamp(0.0, 3.0);
    } catch (_) {}
  }

  /// 设置某句柄的实时音量（第 16 个成员，FadeIn/FadeOut 音量渐变用；
  /// 0-1，clamp 防越界；失败静默——渐变失败维持调度时音量，不致命）。
  void setVoiceVolume(SoundHandle h, double v) {
    try {
      SoLoud.instance.setVolume(h, v.clamp(0.0, 1.0));
    } catch (_) {}
  }

  /// 播放期间保持输出设备运行（第 17 个成员，2026-12-09）：soloud 默认在
  /// 最后一个声部结束约 500ms 后自动停掉输出设备，**引擎时钟随之冻结**。
  /// 采样播放器的时间轴（预备拍、休止、曲终判定）全靠这个时钟推进，
  /// 所以播放中打开（设备一直运行、静音混音），暂停/停止/曲终关闭
  /// （恢复 soloud 默认的空闲自动停）。
  void setDeviceKeepAlive(bool on) {
    _keepAlive = on;
    _applyIdleTimeout();
  }

  /// 显式启动输出设备（第 18 个成员；已在运行则无操作）。失败抛出
  /// [OutputDeviceStartFailure]——调用方据此提示用户，而不是停在"看起来
  /// 在播放、实际无声"的状态。
  Future<void> startDevice() async {
    // 本进程里第一个用到引擎的功能（例如一打开应用就进节拍器）：引擎还
    // 没初始化时直接启动设备会失败，先初始化（已初始化则立即返回）。
    // iOS：录音插件停止时会把共享会话停掉，起播前重新激活。
    final sw = Stopwatch()..start();
    try {
      await init();
      await activateAudioSession();
      await SoLoud.instance.startAudioDevice();
      DiagLog.I.log('device:ready', {'ms': sw.elapsedMilliseconds});
    } catch (_) {
      DiagLog.I.log('device:failed', {'ms': sw.elapsedMilliseconds});
      throw const OutputDeviceStartFailure();
    }
  }

  /// 输出设备是否正在运行（引擎已初始化且设备已启动）。
  bool get deviceRunning {
    try {
      return SoLoud.instance.getAudioDeviceState() == AudioDeviceState.started;
    } catch (_) {
      return false;
    }
  }
}

/// 输出设备启动失败（引擎内部已含一次"重建设备再试"）。toString 即面向
/// 用户的提示，页面原样显示在"播放失败："之后。
class OutputDeviceStartFailure implements Exception {
  const OutputDeviceStartFailure();

  @override
  String toString() => '音频输出设备启动失败，请检查音频设备后重试';
}

bool _keepAlive = false;
final Set<Object> _deviceHolders = {};

/// 页面在前台时持有输出设备（[owner] 标识持有者）：设备不再空闲自停，
/// 点按发声不必每次重新拉起设备——iPad 上"设备重启 + 会话重设"是每次
/// 点按的固定延迟。持有者全部释放后恢复默认的空闲自停。引擎未初始化时
/// 静默忽略（持有只是优化，不该让页面崩）。
void holdAudioDevice(Object owner) {
  _deviceHolders.add(owner);
  _applyIdleTimeout();
}

void releaseAudioDevice(Object owner) {
  _deviceHolders.remove(owner);
  _applyIdleTimeout();
}

void _applyIdleTimeout() {
  try {
    SoLoud.instance.setAudioDeviceIdleTimeout(
        _keepAlive || _deviceHolders.isNotEmpty
            ? null
            : const Duration(milliseconds: 500));
  } catch (_) {}
}
