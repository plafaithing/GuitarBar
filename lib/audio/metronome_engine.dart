import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_soloud/flutter_soloud.dart'
    show AudioSource, SoundHandle;

import 'sound_engine.dart';
import 'synth.dart';

class MetronomeConfig {
  final double bpm;
  final int beatsPerBar;
  final int subdivision; // 每拍细分：1 四分 / 2 八分 / 3 三连 / 4 十六分
  const MetronomeConfig(
      {required this.bpm, required this.beatsPerBar, required this.subdivision});
  double get beatSeconds => 60.0 / bpm;
  double get tickSeconds => beatSeconds / subdivision;
}

int tickKind(int tickIndex, MetronomeConfig cfg) {
  final beatInBar = (tickIndex ~/ cfg.subdivision) % cfg.beatsPerBar;
  final sub = tickIndex % cfg.subdivision;
  if (sub != 0) return 2;
  return beatInBar == 0 ? 0 : 1;
}

double bpmFromTaps(List<DateTime> taps) {
  if (taps.length < 2) return 0;
  final gaps = <double>[];
  for (var i = 1; i < taps.length; i++) {
    final g = taps[i].difference(taps[i - 1]).inMilliseconds / 1000.0;
    if (g <= 2.0) gaps.add(g);
  }
  if (gaps.isEmpty) return 0;
  gaps.sort();
  return 60.0 / gaps[gaps.length ~/ 2];
}

/// 引擎：前瞻逐拍调度（规格书 2.3）——每拍经 [SoundEngine.scheduleAt] 钉到
/// 引擎时钟（做法同 sample_player 的前瞻窗口 / 未响句柄取消）。不再烘焙
/// 整段音轨，运行中改 BPM / 拍号 / 细分 / 静音小节即时生效，声音不断。
///
/// 时间轴口径：tick = 细分粒度（拍 ÷ subdivision），tick i 钉在 _nextAt
/// （引擎时刻），逐拍累加。参数变化 = 取消未响的预调度拍 + 重锚当前拍
/// 相位（已过份额按旧时值折算，剩余按新时值走完），下一拍起全按新参数。
class MetronomeEngine {
  MetronomeEngine(this._sound);
  final SoundEngine _sound;

  MetronomeConfig _cfg =
      const MetronomeConfig(bpm: 100, beatsPerBar: 4, subdivision: 1);
  MetronomeConfig get cfg => _cfg;

  /// 运行中赋值立即生效（相位连续重排）；未运行只记值。
  set cfg(MetronomeConfig v) {
    final old = _cfg;
    _cfg = v;
    if (running &&
        (v.bpm != old.bpm ||
            v.beatsPerBar != old.beatsPerBar ||
            v.subdivision != old.subdivision)) {
      _retime(old);
    }
  }

  bool running = false;
  final ValueNotifier<int> currentTick = ValueNotifier(-1);

  /// 每 4 小节静音第 4 小节（那一小节只亮灯不出声，规格书 2.3）。
  bool _muteFourthBar = false;
  bool get muteFourthBar => _muteFourthBar;
  set muteFourthBar(bool v) {
    if (v == _muteFourthBar) return;
    _muteFourthBar = v;
    // 时值不变，只需取消未响拍并按新静音规则重铺；灯走边界游标照常亮。
    if (running) {
      final now = _sound.engineNow();
      _cancelFuture(now);
      _advanceBoundaryTo(now, _cfg.tickSeconds);
      _next = _boundary + 1;
      _nextAt = _boundaryAt +
          Duration(microseconds: (_cfg.tickSeconds * 1e6).round());
      onTick();
    }
  }

  /// 调度音量（真引擎回归测试置 0 静音跑）。
  double volume = 1;

  /// 前瞻窗口（采样播放器同款 2s）：tick 全预载驻内存，提前钉零成本；
  /// 窗口窄了 tick 被 GC 拖过即断流。
  static const _horizon = Duration(seconds: 2);

  AudioSource? _accent; // kind 0：小节首拍重音
  AudioSource? _strong; // kind 1：其余正拍
  AudioSource? _weak; // kind 2：细分弱拍

  /// 已排未响的声部（参数变化 / 停止时取消；已响的 click 60ms 自终，
  /// onTick 里随手丢弃不追踪）。
  final List<(SoundHandle, Duration)> _voices = [];

  Timer? _timer;

  // —— 时间轴游标（细分粒度）——
  int _next = 0; // 下一个待调度的 tick 序号
  Duration _nextAt = Duration.zero; // 它的引擎时刻
  int _boundary = -1; // 最近一个已到点的 tick（UI 灯用它）
  Duration _boundaryAt = Duration.zero; // 它的引擎时刻（重锚后可为虚拟边界）

  /// 正在起播（启动设备和装载音源之间有等待）：这段时间里再点开始
  /// 直接忽略；调用停止则记下来，等起播的等待结束后照办。
  bool _starting = false;
  bool _stopRequested = false;

  Future<void> start() async {
    if (running || _starting) return;
    _starting = true;
    _stopRequested = false;
    try {
      // 设备空闲自停后引擎时钟冻结（见 SoundEngine.setDeviceKeepAlive），
      // 起播前显式启动设备并整段运行期保持——静音小节一整小节无声时没有
      // 声部把设备拉起来，时间轴会停在原地。
      await _sound.startDevice();
      _sound.setDeviceKeepAlive(true); // 播放期间设备一直运行（时钟不冻结）
      try {
        _accent = await _sound.loadPcm(click(0));
        _strong = await _sound.loadPcm(click(1));
        _weak = await _sound.loadPcm(click(2));
      } catch (_) {
        // 装载失败：已经装入的音源释放掉，设备恢复空闲自停（否则空转）。
        _release();
        rethrow;
      }
      // 等待期间页面被关掉、调用了 stop：不起播，当场清理，不留下一个
      // 没人能停的节拍器。
      if (_stopRequested) {
        _release();
        return;
      }
      running = true;
      final now = _sound.engineNow();
      _next = 0;
      _nextAt = now;
      _boundary = -1;
      _boundaryAt =
          now - Duration(microseconds: (_cfg.tickSeconds * 1e6).round());
      try {
        onTick(); // 立即铺第一窗，不等 30ms tick
        _timer =
            Timer.periodic(const Duration(milliseconds: 30), (_) => onTick());
      } catch (_) {
        running = false; // 不留下"按钮显示暂停、其实没有在走"的假运行态
        _release();
        rethrow;
      }
    } finally {
      _starting = false;
    }
  }

  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    if (_starting) {
      _stopRequested = true;
      return;
    }
    if (!running) return; // 从未起播：没有句柄/音源/设备状态要清理
    running = false;
    currentTick.value = -1;
    _release();
  }

  /// 停止或放弃起播之后的清理：取消还没响的拍、释放音源、设备恢复
  /// 空闲自停。
  void _release() {
    _cancelFuture(_sound.engineNow());
    for (final src in [_accent, _strong, _weak]) {
      if (src != null) _sound.disposeSource(src);
    }
    _accent = _strong = _weak = null;
    _sound.setDeviceKeepAlive(false);
  }

  /// 调度一步（30ms 定时器；Timer 周期在测试里难控，公开为可直测——
  /// 先例见 sample_player_test 的 onTick）。
  @visibleForTesting
  void onTick() {
    if (!running) return;
    final now = _sound.engineNow();
    final accent = _accent, strong = _strong, weak = _weak;
    if (accent == null || strong == null || weak == null) return;
    _voices.removeWhere((v) => v.$2 <= now); // 已响的自终，不再追踪
    _advanceBoundaryTo(now, _cfg.tickSeconds);
    final horizon = now + _horizon;
    final barTicks = _cfg.beatsPerBar * _cfg.subdivision;
    // 主线程卡顿后，已经错过太多的拍不补响（否则错过的拍会挤在同一
    // 时刻一起响），只把计数推进过去。晚得不多（不到半个拍距）的照常响。
    final tolerance = Duration(microseconds: (_cfg.tickSeconds * 1e6 / 2).round());
    while (_nextAt <= horizon) {
      final missed = _nextAt < now - tolerance;
      // 静音小节：整小节跳过 scheduleAt（拍号/重音计数照常推进）。
      final muted =
          missed || (_muteFourthBar && (_next ~/ barTicks) % 4 == 3);
      if (!muted) {
        final kind = tickKind(_next, _cfg);
        final src = switch (kind) { 0 => accent, 1 => strong, _ => weak };
        try {
          final h = _sound.scheduleAt(src, atTime: _nextAt, volume: volume);
          _voices.add((h, _nextAt));
        } catch (_) {
          // 单拍调度失败不致命：跳过该拍。
        }
      }
      _next++;
      _nextAt += Duration(microseconds: (_cfg.tickSeconds * 1e6).round());
    }
  }

  /// 边界游标推进到 [now]（按 [tickSeconds] 步进）并发布 UI tick。
  void _advanceBoundaryTo(Duration now, double tickSeconds) {
    final step = Duration(microseconds: (tickSeconds * 1e6).round());
    while (_boundaryAt + step <= now) {
      _boundaryAt += step;
      _boundary++;
      currentTick.value = _boundary;
    }
  }

  /// 运行中改参数：已响的拍不动（不截断正在响的 click），取消全部未响
  /// 预调度；当前拍已过份额按旧时值折算、剩余按新时值走完（相位连续，
  /// 声音不断），下一拍起全部按新参数。
  void _retime(MetronomeConfig old) {
    final now = _sound.engineNow();
    _cancelFuture(now);
    _advanceBoundaryTo(now, old.tickSeconds);
    final oldStep = Duration(microseconds: (old.tickSeconds * 1e6).round());
    final newStep = Duration(microseconds: (_cfg.tickSeconds * 1e6).round());
    final phase = (now - _boundaryAt).inMicroseconds / oldStep.inMicroseconds;
    _nextAt = now +
        Duration(
            microseconds: ((1 - phase) * newStep.inMicroseconds).round());
    // 虚拟边界保持不变式：下一拍时刻 = 边界 + 新时值。
    _boundaryAt = _nextAt - newStep;
    _next = _boundary + 1;
    onTick();
  }

  /// 取消未响的预调度声部（参数变化 / 静音切换 / 停止共用）。
  void _cancelFuture(Duration now) {
    for (final v in _voices) {
      if (v.$2 > now) unawaited(_sound.stop(v.$1));
    }
    _voices.clear();
  }
}
