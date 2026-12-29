import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:record/record.dart';

import 'ios_audio_session.dart';
import 'pitch_detector.dart';

/// 滑窗累积器：每新增 hopSamples 个样本，吐出一个末尾 windowSamples 大小的窗口
class PitchWindower {
  PitchWindower({required this.windowSamples, required this.hopSamples})
      : assert(hopSamples > 0 && windowSamples >= hopSamples);
  final int windowSamples;
  final int hopSamples;

  final List<double> _buf = [];
  int _sinceLast = 0;

  List<List<double>> add(Iterable<double> samples) {
    final out = <List<double>>[];
    for (final s in samples) {
      _buf.add(s);
      _sinceLast++;
      if (_sinceLast >= hopSamples) {
        _sinceLast = 0;
        if (_buf.length >= windowSamples) {
          out.add(List.of(_buf.sublist(_buf.length - windowSamples)));
        }
      }
    }
    if (_buf.length > windowSamples * 4) {
      _buf.removeRange(0, _buf.length - windowSamples);
    }
    return out;
  }
}

/// 窗口 RMS（有效值），供音量门槛使用。
double windowRms(List<double> w) {
  if (w.isEmpty) return 0;
  var sum = 0.0;
  for (final v in w) {
    sum += v * v;
  }
  return math.sqrt(sum / w.length);
}

/// 未唤醒时的起音门槛下限（≈ -54 dBFS）：窗口电平达到它才开始做音高
/// 检测，挡住安静房间里的底噪和电脑风扇声。
///
/// 它只是下限：实际门槛还取决于实测的底噪，见 [rmsNoiseRatio]。
///
/// 这台机器的麦克风阵列电平偏低（旧门限 0.005 曾把琴声整体挡掉，后来
/// 下调到 0.0005）。起音门槛若偏高，表现为拨弦后没有反应，先看诊断行
/// 里的 rms、底噪和门槛实测值再调这些常量。
const rmsAttackGate = 0.0020;

/// 已唤醒后的保持门槛下限（≈ -64 dBFS）：只要电平不低于它，就持续追踪
/// 琴弦的余振；连续超过 2 个窗口都低于它才回到未唤醒。两道门槛一高一低
///（带滞回），余音衰减时不会在一半一半之间来回跳。
const rmsReleaseGate = 0.0006;

/// 连续超过多少个窗口低于保持门槛才回到未唤醒。
const _releaseWindows = 2;

/// 唤醒门槛至少是实测底噪的这么多倍（≈ +11 dB）。
///
/// 采集通道不同，整条链路的电平差别很大：录音插件那条通道的琴声只有
/// 千分之几，而原始信号通道在同一台机器上的环境底噪就有 0.02 左右，
/// 固定门槛在那里会把底噪一直当成琴声。所以门槛按底噪走，固定值只作
/// 为下限。
const rmsNoiseRatio = 3.5;

/// 底噪估计每个窗口的上浮比例（0.05%）：噪声水平升高时，约一分多钟后
/// 门槛跟上去；持续时间再长的琴声也不会把底噪估计顶起来。
const _noiseDrift = 1.0005;

/// 音量闸（带滞回）：逐个窗口喂入 RMS，回答"现在要不要做音高检测"。
///
/// 门槛跟着底噪走：底噪估计取见过的最低窗口电平，并按 [_noiseDrift]
/// 缓慢上浮；唤醒门槛不低于 [attack]、保持门槛不低于 [release]。
/// 未唤醒时要达到唤醒门槛才唤醒；唤醒后不低于保持门槛就一直保持，
/// 连续超过 [releaseWindows] 个窗口低于保持门槛才回到未唤醒。
class RmsGate {
  RmsGate(
      {this.attack = rmsAttackGate,
      this.release = rmsReleaseGate,
      this.releaseWindows = _releaseWindows,
      this.noiseRatio = rmsNoiseRatio});

  /// 唤醒门槛的下限。
  final double attack;

  /// 保持门槛的下限；保持门槛与唤醒门槛保持和这两个下限相同的比例。
  final double release;

  final int releaseWindows;

  /// 唤醒门槛至少是底噪估计的多少倍。
  final double noiseRatio;

  bool _awake = false;
  int _quiet = 0;
  double _floor = double.infinity;

  bool get awake => _awake;

  /// 底噪估计（还没有数据时为 0）。
  double get noiseFloor => _floor.isFinite ? _floor : 0;

  /// 当前的唤醒门槛（还没有底噪数据时就是下限）。
  double get attackLevel =>
      _floor.isFinite ? math.max(attack, _floor * noiseRatio) : attack;

  /// 当前的保持门槛。
  double get releaseLevel => math.max(release, attackLevel * release / attack);

  /// 喂入一个窗口的电平，返回喂完之后是否处于唤醒状态。
  bool feed(double rms) {
    // 全零的数字静音不当作底噪：有的设备刚打开时先送出一小段全零数据，
    // 拿它当底噪，门槛会一直压在最低，之后的底噪就全被当成琴声。
    if (rms > 0 && rms < _floor) {
      _floor = rms;
    } else if (_floor.isFinite && rms >= _floor) {
      _floor *= _noiseDrift;
    }
    if (rms >= attackLevel) {
      _awake = true;
      _quiet = 0;
    } else if (_awake) {
      _quiet = rms < releaseLevel ? _quiet + 1 : 0;
      if (_quiet > releaseWindows) _awake = false;
    }
    return _awake;
  }

  /// 回到未唤醒（重新打开录音流时用）。底噪估计留着：它反映的是环境。
  void reset() {
    _awake = false;
    _quiet = 0;
  }
}

/// 订阅麦克风（record 包，16-bit 单声道 PCM），产出最新的音高估计（或
/// null：电平不够 / 没检测到周期性）。
///
/// 错误契约：录音流错误会原样转发（onError）、底层设备自行结束时会收到 done；
/// 本流为单订阅流，只能 listen 一次。调用方 listen 需提供 onError/onDone。
///
/// 已知问题：Realtek SST 阵列在 44100/1 配置下可能挂起采集线程（进程无法
/// 终止），故候选表 48k 优先以规避该配置。
/// 全局唯一采集流（单例，同 SoundEngine.I 模式）——窗口关闭停机序列
/// 需要跨页面引用同一实例。
class MicPitchStream {
  MicPitchStream._();
  static final MicPitchStream I = MicPitchStream._();

  final AudioRecorder _rec = AudioRecorder();

  // 原生 WASAPI 采集通道（仅 Windows runner 注册；原始信号模式优先，
  // 绕过系统麦克风降噪/音频增强）。不可用或打开失败时回退 record 流程。
  static const EventChannel _wasapiChannel = EventChannel('guitarbar/wasapi_capture');
  StreamSubscription<dynamic>? _wasapiSub;
  bool _wasapiReady = false;
  bool _wasapiFloat = true;
  int _wasapiChannels = 1;
  int _wasapiRate = 0;
  Completer<bool>? _wasapiOpen; // true = 格式事件已收到并就绪
  bool _fallingBack = false;

  /// 测试接缝：非空时用它替代录音插件的原生流（并跳过权限检查）——
  /// 测试环境没有录音插件的平台通道，也必须能验证 record 回退路径。
  @visibleForTesting
  Future<Stream<Uint8List>> Function(RecordConfig config)?
      recordStreamForTest;

  /// 测试接缝：非空时用它替代录音插件的权限检查（调音页权限拒绝/恢复路径）。
  @visibleForTesting
  Future<bool> Function()? hasPermissionForTest;

  /// 测试接缝：非空时用它替代录音插件的设备枚举（设备拔出/列表变化路径）。
  @visibleForTesting
  Future<List<InputDevice>> Function()? listDevicesForTest;

  PitchWindower _windower =
      PitchWindower(windowSamples: 4096, hopSamples: 2048);
  StreamSubscription<Uint8List>? _rawSub;
  StreamController<PitchEstimate?>? _out;
  // 同步忙标志：守卫住 hasPermission/startStream 两次 await 间的重入
  // （Task 11 节拍器同款先例）。
  bool _busy = false;

  /// 监听会话号：每次开始监听加一，用来作废上一次监听迟到的异步工作。
  int _session = 0;

  /// 两道音量门槛的状态（见 [RmsGate]）。
  final _gate = RmsGate();

  /// 实测的底噪估计与当前的唤醒门槛（诊断行显示）。
  double get noiseFloor => _gate.noiseFloor;
  double get attackLevel => _gate.attackLevel;

  /// 隔直滤波器的状态（见 [_feedWindows]）。
  double _dcX = 0;
  double _dcY = 0;

  /// 原生通道刚打开时还要丢弃的帧数（见 [_handleWasapiChunk]）。
  int _wasapiSkipFrames = 0;

  /// 诊断字段（调音页 debug 行用）：本次监听会话收到的 chunk 计数。
  int chunkCount = 0;

  /// 当前实际使用的采集通道与模式：'wasapi-raw'（原生原始信号）、
  /// 'wasapi'（原生普通共享流）、'record'（录音插件），未监听为空串。
  String captureMode = '';

  /// 当前采集的采样率（两条通道统一维护）。
  int sampleRate = 0;

  /// 本次监听以来，音量闸从"未唤醒"变成"唤醒"的次数。
  int gateWakes = 0;

  /// 其中唤醒后 3 个静音窗口之内就回到"未唤醒"的次数（声音刚起来就被
  /// 掐断的特征，供引导提示判断疑似系统降噪拦截）。
  int shortWakes = 0;

  /// 唤醒后连续处于唤醒状态的窗口数（含唤醒窗本身）。
  int _awakeRun = 0;

  /// 最近一个窗口的 RMS 实时值。
  double lastRms = 0;

  /// 当前录音设备显示名（调用方在 start 前赋值）。
  String? currentDeviceName;

  /// 采集格式候选轮换表 (sampleRate, channels)：
  /// 48000/1 优先——Realtek SST 阵列原生格式；44100/1 配置已在用户机器上
  /// 实测挂起音频驱动线程（进程僵尸化无法终止），从首试起规避该配置。
  /// 某些组合 MediaFoundation 打开成功但只产数字静音（chunks 流动而 rms 恒 0），
  /// 按表轮换直到 rms>0 并锁定。
  static const _formatCandidates = [
    (48000, 1),
    (48000, 2),
    (44100, 1),
    (16000, 1),
    (96000, 1),
    (44100, 2),
  ];
  int _formatIndex = 0;
  bool _formatLocked = false;
  bool _rotating = false;
  int _zeroWindows = 0;
  String? _deviceId;

  /// 当前采集格式文本（诊断行显示）。
  String currentFormatText = '';

  /// 连续全静音（rms==0）窗口计数（诊断行显示）。
  int get zeroWindows => _zeroWindows;

  /// 最近一个 chunk 的前 16 字节 hex：全 00 = 真数字静音；非零乱值 = 格式误读。
  String lastChunkHex = '';

  /// 累计出窗数（诊断）：音高流事件链是否活着的直接指标——
  /// chunks 在涨而 windowCount 恒 0 = 「chunk → 窗口器」之间断链。
  int windowCount = 0;

  /// 最近一个 chunk 的样本数（lengthInBytes ~/ 2）。
  int lastChunkSamples = 0;

  /// 最近一次出窗的窗口样本数（应为 windowSamples=4096）。
  int lastWindowSamples = 0;

  /// 回调内最近一次异常（Error/Exception 一并捕获；诊断行显示）。
  /// 历史教训：Error（如对已关闭控制器 add 的 StateError）不进 onError、
  /// 页面 catch Exception 也接不住，静默飞走导致整条音高流假死。
  String callbackErr = '';

  /// [callbackErr] 对应堆栈前 300 字符。
  String callbackErrSt = '';

  /// 系统输入设备列表（供调音页设备选择器）。
  Future<List<InputDevice>> listDevices() =>
      listDevicesForTest?.call() ?? _rec.listInputDevices();

  Future<Stream<PitchEstimate?>> start({String? deviceId}) async {
    if (_busy || _rawSub != null || _wasapiSub != null) {
      throw StateError('已在监听中');
    }
    _busy = true;
    _deviceId = deviceId;
    // 会话号：每次开始监听加一。各处异步等待回来之后用它核对"还是不是
    // 同一次监听"，停止或重新开始之后，旧会话迟到的工作一律作废。
    final session = ++_session;
    try {
      final permitted = hasPermissionForTest != null
          ? await hasPermissionForTest!()
          : recordStreamForTest != null || await _rec.hasPermission();
      if (!permitted) {
        throw StateError('麦克风权限被拒绝');
      }
      _out ??= StreamController<PitchEstimate?>();
      _resetSession();
      // Windows 上优先走原生 WASAPI 原始信号模式通道（治本：绕过系统
      // 降噪）；原生通道不存在（测试环境/旧构建）、打开失败或超时都
      // 回退到 record 流程，行为与此前一致。
      var native = false;
      if (Platform.isWindows) {
        native = await _openWasapi(session);
      }
      if (!native && session == _session) {
        await _openRaw(session);
      }
      noteRecorderStarted();
      return _out!.stream;
    } catch (_) {
      _busy = false;
      rethrow;
    }
  }

  /// 重置本次监听会话的累计诊断状态（两条通道共用）。
  void _resetSession() {
    chunkCount = 0;
    lastRms = 0;
    _zeroWindows = 0;
    lastChunkHex = '';
    windowCount = 0;
    lastChunkSamples = 0;
    lastWindowSamples = 0;
    callbackErr = '';
    callbackErrSt = '';
    gateWakes = 0;
    shortWakes = 0;
    _awakeRun = 0;
    captureMode = '';
    sampleRate = 0;
    _formatIndex = 0;
    _formatLocked = false;
    _rotating = false;
    _gate.reset();
  }

  /// 按当前轮换表格式打开底层录音流并接到 [_out]（页面流跨轮换持续有效）。
  /// [session] 是发起这次打开的监听会话号：等待期间监听被停止或重新
  /// 开始过，就不再接入，也不留下没人监听的采集流。
  Future<void> _openRaw(int session) async {
    if (session != _session || _out == null) return;
    final (rate, ch) = _formatCandidates[_formatIndex];
    currentFormatText = '${rate}Hz/${ch}ch';
    captureMode = 'record';
    sampleRate = rate;
    chunkCount = 0;
    lastRms = 0;
    _zeroWindows = 0;
    lastChunkHex = '';
    windowCount = 0;
    lastChunkSamples = 0;
    lastWindowSamples = 0;
    callbackErr = '';
    callbackErrSt = '';
    _gate.reset();
    _windower = PitchWindower(windowSamples: 4096, hopSamples: 2048);
    _resetDc();
    _wasapiSkipFrames = 0;
    final raw = recordStreamForTest != null
        ? await recordStreamForTest!(RecordConfig(
            encoder: AudioEncoder.pcm16bits,
            sampleRate: rate,
            numChannels: ch,
            device: _deviceId == null
                ? null
                : InputDevice(id: _deviceId!, label: '')))
        : await _rec.startStream(RecordConfig(
            encoder: AudioEncoder.pcm16bits,
            sampleRate: rate,
            numChannels: ch,
            // 平台端只消费 device.id；label 为必填字段，UI 不读它，传空串占位。
            device: _deviceId == null
                ? null
                : InputDevice(id: _deviceId!, label: '')));
    if (_out == null) {
      // 等待打开期间监听被停止：这次打开作废。把刚打开的录音关掉，不留
      // 一条没人监听的采集流。
      await _rec.stop();
      return;
    }
    if (session != _session) return; // 已经是另一次监听：录音交给它处理
    _rawSub = raw.listen((chunk) {
      try {
        chunkCount++;
        lastChunkSamples = chunk.lengthInBytes ~/ 2;
        lastChunkHex = chunk
            .take(16)
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(' ');
        // ByteData.getInt16 不要求 2 字节对齐——record 的 chunk 是大缓冲
        // 子视图，offsetInBytes 可为奇数；Int16List.view 对奇偏移创建即抛
        // RangeError（真凶：该块样本全丢、音高流假死）。
        final bd = ByteData.sublistView(chunk);
        final doubles = ch == 1
            ? [
                for (var i = 0; i < chunk.lengthInBytes ~/ 2; i++)
                  bd.getInt16(i * 2, Endian.little) / 32768.0
              ]
            : [
                for (var i = 0; i + ch * 2 <= chunk.lengthInBytes; i += ch * 2)
                  bd.getInt16(i, Endian.little) / 32768.0
              ];
        _feedWindows(doubles, rate);
        if (!_formatLocked && !_rotating && _zeroWindows >= 15) {
          // 约 0.7s 纯数字静音：当前格式无效，自动换下一格式（页面流不断）。
          _rotating = true;
          unawaited(_rotateFormat().whenComplete(() => _rotating = false));
        }
      } catch (e, st) {
        // Error 与 Exception 一并显形；不 rethrow——单块异常不中断后续块
        // （下一块数据自会验证），但真相进诊断行，不再静默飞走。
        callbackErr = e.toString();
        callbackErrSt =
            st.toString().substring(0, st.toString().length.clamp(0, 300));
      }
    }, onError: (Object e) => _out?.addError(e), onDone: () {
      // 设备端自行结束（拔麦/权限收回）：清状态允许重启，否则永久变砖。
      // _out 置空与 stop() 对齐——否则后续 _out!.add 对已关闭控制器抛
      // StateError（Error 子类），每个窗口全炸且无人接住，音高流假死。
      _rawSub = null;
      _busy = false;
      _out?.close();
      _out = null;
    });
  }

  void _resetDc() {
    _dcX = 0;
    _dcY = 0;
  }

  /// 解算后的单声道样本统一入口：滑窗累积 → 两道音量门槛 → 音高检测。
  /// record 与 WASAPI 两条通道共用；唤醒/短唤醒计数（诊断与引导提示用）
  /// 在这里维护。
  void _feedWindows(List<double> samples, int rate) {
    // 隔直：去掉直流偏移和缓慢漂移（对 50Hz 以上几乎没有影响）。否则
    // 偏移本身会算进音量，把音量闸的底噪估计抬高。
    for (var i = 0; i < samples.length; i++) {
      final x = samples[i];
      _dcY = x - _dcX + 0.998 * _dcY;
      _dcX = x;
      samples[i] = _dcY;
    }
    for (final w in _windower.add(samples)) {
      windowCount++;
      lastWindowSamples = w.length;
      final rms = windowRms(w);
      lastRms = rms;
      if (rms == 0) {
        _zeroWindows++;
      } else {
        _zeroWindows = 0;
        _formatLocked = true; // 有声：格式有效，停止轮换
      }
      final wasAwake = _gate.awake;
      final awake = _gate.feed(rms);
      if (awake && !wasAwake) {
        gateWakes++;
        _awakeRun = 1; // 唤醒窗本身算第 1 个
      } else if (!awake && wasAwake) {
        // 滑窗重叠（hop = 窗长一半）使任何声响都出现在相邻两个窗口：
        // 1~2 窗的短脉冲后接 3 个静音窗回睡，连续唤醒窗恰为 4。
        // ≤ 4 = 声音刚起来（3 个静音窗之内）就被掐断的特征。
        if (_awakeRun <= 4) shortWakes++;
      } else if (awake) {
        _awakeRun++;
      }
      // 两道门槛（带滞回）：没唤醒的窗口直接出 null，不做音高计算。
      // 空安全调用：设备端 done 后 _out 已置空，迟到的 chunk 不再炸。
      _out?.add(awake ? detectPitchDetailed(w, rate) : null);
    }
  }

  /// 轮换到下一个采集格式；格式打不开（PlatformException）继续下一个；
  /// 表用尽停在最后一个（有界，不死循环）。
  Future<void> _rotateFormat() async {
    final session = _session;
    while (true) {
      // 监听已经停止或重新开始过：旧监听的轮换到此为止，不去动新监听
      // 的录音流和订阅。
      if (session != _session || _out == null) return;
      if (_formatIndex >= _formatCandidates.length - 1) {
        _formatLocked = true;
        return;
      }
      _formatIndex++;
      await _rawSub?.cancel();
      _rawSub = null;
      await _rec.stop();
      try {
        await _openRaw(session);
        return;
      } catch (_) {
        // 该格式打不开（任何一类错误）：继续试下一个。
      }
    }
  }

  // ---- 原生 WASAPI 采集通道（Windows）----

  /// 尝试打开原生 WASAPI 通道。返回 true 表示就绪（格式事件已到，数据
  /// 已接管）；false 表示不可用，调用方回退 record 流程。
  /// [session] 是发起这次打开的监听会话号：等待期间监听被停止或重新
  /// 开始过，这次打开就算失败，并且只收回自己建立的那一个订阅。
  Future<bool> _openWasapi(int session) async {
    final open = Completer<bool>();
    _wasapiOpen = open;
    _wasapiReady = false;
    StreamSubscription<dynamic>? sub;
    try {
      sub = _wasapiChannel
          .receiveBroadcastStream(
              {'deviceId': _deviceId ?? '', 'preferRaw': true})
          .listen(_onWasapiEvent, onError: (Object e) {
        // 原生通道不存在（MissingPluginException，测试环境/旧构建）或
        // 打开失败：回退 record。
        if (!open.isCompleted) open.complete(false);
        if (_wasapiReady) unawaited(_fallbackToRecord(session));
      }, onDone: () {
        // 原生端结束（设备拔出等）：同样回退。
        if (!open.isCompleted) open.complete(false);
        if (_wasapiReady) unawaited(_fallbackToRecord(session));
      });
      _wasapiSub = sub;
    } catch (_) {
      _wasapiOpen = null;
      return false;
    }
    var ok = false;
    try {
      // 几秒内收不到格式信息 = 通道异常，回退 record。
      ok = await open.future
          .timeout(const Duration(seconds: 4), onTimeout: () => false);
    } finally {
      if (identical(_wasapiOpen, open)) _wasapiOpen = null;
      // 只收回属于这次打开的订阅；监听已经被停止或重新开始时，它早已
      // 被停掉或换成了新监听的，不能动。
      if ((!ok || session != _session) && identical(_wasapiSub, sub)) {
        _wasapiSub = null;
        await sub.cancel();
      }
      ok = ok && session == _session && _out != null;
    }
    return ok;
  }

  /// WASAPI 通道事件：首个映射是采集格式，之后是样本字节块，出错回退。
  void _onWasapiEvent(dynamic event) {
    try {
      final open = _wasapiOpen;
      if (event is Map) {
        if (event['type'] == 'error') {
          if (open != null && !open.isCompleted) {
            open.complete(false);
          } else if (_wasapiReady) {
            unawaited(_fallbackToRecord(_session));
          }
          return;
        }
        final rate = (event['sampleRate'] as num?)?.toInt() ?? 0;
        final ch = (event['channels'] as num?)?.toInt() ?? 0;
        if (rate <= 0 || ch <= 0) {
          if (open != null && !open.isCompleted) open.complete(false);
          return;
        }
        _wasapiRate = rate;
        _wasapiChannels = ch;
        _wasapiFloat = event['format'] == 'float32';
        captureMode = event['raw'] == true ? 'wasapi-raw' : 'wasapi';
        sampleRate = rate;
        _windower = PitchWindower(windowSamples: 4096, hopSamples: 2048);
        _resetDc();
        // 通道刚打开时有一段启动过程：麦克风阵列的输出先顶到满幅度、
        // 再带着一个慢慢消退的直流偏移（本机实测，原始模式约 0.7 秒，
        // 普通模式约 1.7 秒）。这段时间的数据丢掉，不让它变成一声
        // "琴响"。
        _wasapiSkipFrames = (event['raw'] == true ? 1 : 2) * rate;
        _wasapiReady = true;
        if (open != null && !open.isCompleted) open.complete(true);
        return;
      }
      if (event is Uint8List && _wasapiReady) {
        _handleWasapiChunk(event);
      }
    } catch (e, st) {
      callbackErr = e.toString();
      callbackErrSt =
          st.toString().substring(0, st.toString().length.clamp(0, 300));
    }
  }

  /// 解算 WASAPI 通道的交错样本块（32 位浮点或 16 位整数，取第一声道，
  /// 与 record 多声道的取法一致），沿用同一套窗口/门槛/音高流程。
  void _handleWasapiChunk(Uint8List chunk) {
    chunkCount++;
    final bd = ByteData.sublistView(chunk);
    final frameBytes = _wasapiChannels * (_wasapiFloat ? 4 : 2);
    final frames = chunk.lengthInBytes ~/ frameBytes;
    // 跳过刚打开时的启动过程（见 _wasapiSkipFrames 的说明）。
    var start = 0;
    if (_wasapiSkipFrames > 0) {
      start = _wasapiSkipFrames < frames ? _wasapiSkipFrames : frames;
      _wasapiSkipFrames -= start;
      if (start >= frames) return;
    }
    final List<double> doubles;
    if (_wasapiFloat) {
      doubles = [
        for (var i = start; i < frames; i++)
          bd.getFloat32(i * frameBytes, Endian.little)
      ];
    } else {
      doubles = [
        for (var i = start; i < frames; i++)
          bd.getInt16(i * frameBytes, Endian.little) / 32768.0
      ];
    }
    _feedWindows(doubles, _wasapiRate);
  }

  /// WASAPI 通道中途出错/结束：无缝回退到 record 流程（页面流不断）。
  /// [session] 是这条通道所属的监听会话号；监听已经停止或重新开始过，
  /// 就什么也不做。
  Future<void> _fallbackToRecord(int session) async {
    if (_fallingBack || session != _session) return;
    _fallingBack = true;
    try {
      try {
        await _wasapiSub?.cancel();
      } catch (_) {}
      _wasapiSub = null;
      _wasapiReady = false;
      await _openRaw(session);
    } catch (e) {
      // 录音插件这条通道也打不开：把录音停掉、复位允许重启，并按错误
      // 契约把错误交给页面流。只对仍然有效的监听这么做。
      _rawSub = null;
      try {
        await _rec.stop();
      } catch (_) {}
      if (session != _session) return;
      _busy = false;
      _out?.addError(e);
      _out?.close();
      _out = null;
    } finally {
      _fallingBack = false;
    }
  }

  Future<void> stop() async {
    noteRecorderStopped();
    // 停止是清理路径：底层某一步（设备已拔出/平台通道异常）抛错也必须
    // 把状态清干净，否则残留 captureMode/_out 会让后续重新打开失败。
    try {
      await _wasapiSub?.cancel();
    } catch (_) {}
    _wasapiSub = null;
    _wasapiReady = false;
    try {
      await _rawSub?.cancel();
    } catch (_) {}
    _rawSub = null;
    if (recordStreamForTest == null) {
      try {
        await _rec.stop();
      } catch (_) {}
    }
    // close() 在没有监听者时可能一直不完成：停止不等它，状态立即复位。
    final out = _out;
    _out = null;
    if (out != null) {
      unawaited(out.close().catchError((Object _) {}));
    }
    _busy = false;
    _formatLocked = false;
    _rotating = false;
    _formatIndex = 0; // 重启/切设备后回到第一格式重新轮换
    _zeroWindows = 0;
    _gate.reset();
    captureMode = '';
    sampleRate = 0;
    gateWakes = 0;
    shortWakes = 0;
    _awakeRun = 0;
  }

  /// 关机清理（停机序列用）：停流并释放录音资源。
  Future<void> dispose() async {
    await _wasapiSub?.cancel();
    _wasapiSub = null;
    _wasapiReady = false;
    await _rawSub?.cancel();
    _rawSub = null;
    await _rec.dispose();
  }

  /// 关机序列别名（语义对齐 SoundEngine.shutdown）。
  Future<void> shutdown() => dispose();
}
