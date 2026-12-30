import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
// AudioSource/SoundHandle 类型来自 soloud 包（sound_engine 未重导出）。
import 'package:flutter_soloud/flutter_soloud.dart';

import '../core/music/note.dart';
import '../core/score/score_ir.dart';
import 'play_metronome.dart';
import 'sample_bank.dart';
import 'score_player.dart' show ScorePlayback;
import 'synth.dart' show click;
import 'sound_engine.dart';

/// 实时采样播放（制谱基准 真录钢弦音色）：不走离线渲染，事件按绝对拍排好，
/// 前瞻 ticker 分批经 scheduleAt 钉到 soloud 引擎时钟——采样精确、
/// 重移调 scale 出生原子生效，ticker 抖动不影响时值（只决定入队时机）。
///
/// 公开面与 ScorePlayer 同构（ScorePlayback）：页面采样优先，
/// play 返回 false（采样缺失/无可发音符）时降级离线 KS 渲染。
///
/// 暂停语义与 PCM 路径的差异（备案）：PCM 路径 soloud 冻结在暂停点精确
/// 续播；采样路径引擎时钟不停，暂停 = 切掉现场声部 + 冻结时间轴，
/// 恢复时从暂停点继续调度后续音符（被切声部不续响）。
class SampleScorePlayer implements ScorePlayback {
  SampleScorePlayer(this._sound, this._bank, {this.onEnded});
  final SoundEngine _sound;
  final SteelSampleBank _bank;

  /// 曲终回调：tick 检测时间轴越过时长时触发（同 ScorePlayer）。
  final void Function()? onEnded;

  /// 本轮事件（绝对时刻升序）。src 预载回填后调度零 await。
  final List<_PendingEvent> _pending = [];

  /// 已入队未收割的句柄（预调度中 + 余振中）。
  final List<SoundHandle> _voices = [];

  // —— 曲谱播放音量（2026-12-07 用户需求）——
  // 只作用于曲谱页发出的声音（音符 + 打点），不动节拍器页、调音器
  // 参考音，更不动系统音量。实现：每个音入队时乘以总音量；播放中调整
  // 时立即改写已在响/已排队的声部（按句柄记下各自的原始音量）。
  double _volume = 1.0;

  /// 曲谱播放音量 0–1（1 = 原始响度）。
  @override
  double get volume => _volume;

  @override
  set volume(double v) {
    final c = v.clamp(0.0, 1.0).toDouble();
    if ((c - _volume).abs() < 1e-9) return;
    _volume = c;
    // 已在响/已排队的声部立即跟随（不必等下一批入队）。
    for (final h in [..._voices, ..._tickVoices]) {
      _sound.setVoiceVolume(h, (_voiceBase[h.hashCode] ?? 1.0) * _volume);
    }
  }

  /// 各声部的原始音量（句柄 hashCode → 该音自身的音量：力度/渐变/打点
  /// 各不相同），总音量 = 原始音量 × _volume。
  final Map<int, double> _voiceBase = {};


  Timer? _timer;

  /// 位置刷新 ticker（2026-11-24 播放头卡顿自检）：主 tick 50ms 承担
  /// 调度/同弦打断——跟随针以 20fps 跳动=用户感知"卡顿错觉"。16ms
  /// 独立轻刷（仅 positionSeconds），播放头 60fps 平滑。
  Timer? _posTimer;
  Duration _t0 = Duration.zero; // 时间轴零点（引擎时钟）
  int _pointer = 0;
  int _gen = 0; // 代际：预载 await 期间被 stop 时放弃起播
  bool _playing = false;
  bool _paused = false;
  double _pausedAt = 0;

  /// 未播放时的 seek 记忆：play 后从该处起播（点音起播用）。
  double? _pendingSeek;
  @override
  double? get pendingSeek => _pendingSeek;

  // —— 跟练三件套（2026-11-01 走查定案：变速 + AB 循环；多音轨指弹用不上）——

  /// 速度倍率（1.0 = 原速）。事件时间轴（_pending.time）始终是**原速秒**
  ///（= 谱面秒，下同），调度/位置读数按 rate 换算：engine 时刻 =
  /// t0 + time/rate，位置 = (now-t0)×rate。变速即重锚时间轴（保持当前
  /// 谱面位置无缝续走）。
  double _rate = 1.0;
  @override
  double get rate => _rate;
  @override
  set rate(double r) => setRate(r);

  /// AB 循环区间（谱面秒，null = 未设；不随变速漂移）。pos ≥ b 时重锚回 a。
  @override
  double? loopA;
  @override
  double? loopB;

  // —— 渐进提速（2026-11-23 跟练）：AB 循环每 3 遍 rate +5% 直到 1.0
  // 自动停——把「练熟就手动提一点速」自动化（Anytune 验证过的跟练
  // 王牌）。计数在循环边界（pos ≥ b）；setRate 递归 onTick 用守卫防
  // 计数双计（见 onTick AB 分支注释）。
  bool _progOn = false;
  int _progCount = 0;
  bool _inLoopBoundary = false;
  static const int _progEvery = 3;
  static const double _progStep = 0.05;
  @override
  bool get progressiveOn => _progOn;
  @override
  set progressiveOn(bool v) {
    _progOn = v;
    _progCount = 0;
    // 开启时若已是原速 → **主动降速起步**（0.75，用户实测反馈"点击后
    // 速度没有变化"——渐进语义 = 从慢练爬升，不是在原速原地计数）。
    // 已在慢速（<1.0）则保持当前速度爬升。正在播放且 AB 成段时只换
    // 速率——重锚交给下面的 restartLoopFromA 统一做（先按当前位置重锚
    // 会排入一批立刻被切的音）。
    if (v && _rate >= 1.0 - 1e-9) {
      final a = loopA, b = loopB;
      final restarting = _playing && !_paused && a != null && b != null && b > a;
      if (restarting) {
        _rate = 0.75;
      } else {
        setRate(0.75);
      }
    }
    // 开启渐进 = 从 A 点重新开始循环练习（2026-12-03 用户需求：此前只把
    // 速度降下来、从当前位置接着播；用户期望"打点 → A 段循环提速"）。
    if (v) restartLoopFromA();
  }

  /// 回到 A 点重新开始循环：打点开着时先按当前速度打一小节预备拍。
  /// 正在播放且 AB 成段才做（未播放：起播时自然从 A 开始；暂停中见
  /// resume 的 fromLoopStart）。
  @override
  void restartLoopFromA() {
    if (!_playing || _paused) return;
    _jumpToLoopStart();
  }

  /// 回到 [seconds] 重新开始（没设 AB 段时的"整曲重播"）：暂停中先恢复
  /// 播放，再直接从该点重来——不先按暂停点重排，那会排入一批立刻被切
  /// 的音。
  @override
  void restartFrom(double seconds) {
    if (!_playing) return;
    // 暂停中：与 resume 同一套恢复步骤（解除暂停、保持设备运行、重来
    // 之后重启两个计时器），只是起点由调用方给。
    final resuming = _paused;
    if (resuming) {
      _paused = false;
      _sound.setDeviceKeepAlive(true);
    }
    // "本次播放的第一次回 A"标记与从该点起播时一致：起播点在 AB 段内
    // 才算第一次。整曲重播后第一次回到 A 点仍打预备拍（除非开了循环间
    // 预备拍）。
    final a = loopA, b = loopB;
    _loopCountInDone = a != null && b != null && seconds >= a && seconds < b;
    _restartAt(seconds, asLoopStart: false);
    if (resuming) _startTimers();
  }

  /// 回到 A 点（调用方保证正在播放、未暂停、AB 成段）。
  void _jumpToLoopStart() {
    final a = loopA, b = loopB;
    if (a == null || b == null || b <= a) return;
    _restartAt(a, asLoopStart: true);
  }

  /// 回到 [startRaw]（调用方保证正在播放、未暂停）：打点开着且音源就绪
  /// 时先按当前速度打一小节预备拍，否则直接从该点续播。
  ///
  /// [asLoopStart]：这次算不算"本次播放的第一次回 A"（回 A 点算；之后
  /// 回 A 不再补预备拍，除非开了循环间预备拍）。
  void _restartAt(double startRaw, {required bool asLoopStart}) {
    final fullSec = _tickPerBar * _tickMusicBeatSeconds;
    if (tickMode.hasVisual && fullSec > 0) {
      if (asLoopStart) _loopCountInDone = true;
      _beginCountIn(startRaw, fullSec);
    } else {
      _reanchor(startRaw, keepPause: false);
    }
  }

  /// 恢复 / 重播共用的收尾：重启调度与位置刷新两个计时器。
  void _startTimers() {
    _timer = Timer.periodic(const Duration(milliseconds: 50), (_) => onTick());
    _posTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (_playing && !_paused) {
        _publishPosition();
        _updateTickBeat();
        _advanceSlides();
        _advanceVolumeRamps();
      }
    });
  }

  @override
  void Function(double newRate)? onAutoRate; // 渐进每档回调（UI 提示）

  // 反复展开（2026-11-02 制谱基准 复刻）：播放序元素起始拍 + 对应线性小节，
  // 播放头反查谱面位置用。
  final List<double> playbackOrderStarts = [];
  final List<int> playbackOrderMeasures = [];
  // 四分拍口径（2026-11-19 Prologue 根治：score_ir.measureQuarterBeats
  // 唯一事实源——X/8 拍号此前按分子计拍，小节时长 2x、每小节末空白）。
  double _beatsPerBar = 4;
  // 各小节实际四分拍数（2026-11-10 pickup 修复；下标=线性小节号）。
  List<double> _beatsOfMeasures = const [];
  double _beatSeconds = 0;

  /// 展开时间轴拍位 → 线性谱面拍位（播放头定位）。无展开结构时 null
  ///（调用方走原式）。
  @override
  double? linearBeatAt(double playBeat) {
    if (playbackOrderMeasures.isEmpty) return null;
    var k = playbackOrderStarts.length - 1;
    while (k > 0 && playbackOrderStarts[k] > playBeat + 1e-9) {
      k--;
    }
    final mIdx = playbackOrderMeasures[k];
    // 小节级拍数（pickup 修复：返回线性拍按各小节实际宽度累计）。
    final barBeats =
        _beatsOfMeasures.length > mIdx && mIdx >= 0
            ? _beatsOfMeasures[mIdx]
            : _beatsPerBar;
    final inMeasure =
        (playBeat - playbackOrderStarts[k]).clamp(0.0, barBeats);
    // 线性谱面拍位 = 线性小节序 × 基准拍数 + 小节内偏移（近似映射，
    // 供 TabView 播放头；1/4 pickup 小节按 1 拍计）。
    var linearBars = 0.0;
    for (var i = 0; i < mIdx; i++) {
      linearBars += _beatsOfMeasures.length > i
          ? _beatsOfMeasures[i]
          : _beatsPerBar;
    }
    return linearBars + inMeasure;
  }

  /// 线性小节+拍位 → 展开轴起播秒（点音起播；精确到点击音符——2026-11-03
  /// 走查修正：小节首次遍次起点 + 小节内拍偏移，原小节粒度版本停止后
  /// 点音总是回小节开头）。含延长记号顺延——否则有延长号的谱里点后面
  /// 的音起播会偏早"之前所有顺延之和"（2026-11-27 补）。
  @override
  double? startSecondsForBeat(int measureIndex, double beat) {
    if (playbackOrderMeasures.isEmpty || _beatSeconds == 0) return null;
    final k = playbackOrderMeasures.indexOf(measureIndex);
    if (k < 0) return null;
    final playBeat = playbackOrderStarts[k] + beat;
    var extra = 0.0;
    for (final p in _pauses) {
      // 延长位**之后**的音才顺延（延长位上的音准时响，制谱基准 语义）。
      if (p.from < playBeat - 1e-9) extra += p.extra;
    }
    return (playBeat + extra) * _beatSeconds;
  }

  /// 延长记号停顿表（展开轴，_buildAxis 填充，按 from 升序）：音频
  /// 时间轴上 [from] 拍**之后**的事件整体顺延 [extra] 拍——[from] 拍上的
  /// 音（延长记号所标记的音）准时发声并被拉长，制谱基准 同款语义（2026-11-27
  /// 修正：此前连延长位上的音本身也顺延，停顿落在被标记音**之前**——
  /// 月下之恋 m60 末音 / m62 终止和弦都是"响之前先卡一下"）。
  /// 秒 ↔ 拍的换算必须带上这张表，否则播放头每过一个延长号就超前
  /// [extra] 拍（2026-11-27 用户实测"指针比发音快一到两个音，越到后面
  /// 越明显"根因；11-25 的轴对齐插桩只看开头 40 个 tick、中间没有延长
  /// 号，误判零漂移）。
  final List<({double from, double extra})> _pauses = [];

  /// 播放轴秒 → 展开拍位（延长记号顺延的逆映射）：先按"拍位 × 拍长"
  /// 折算，再逐个停顿回扣——已越过整个停顿的扣掉顺延；正处在停顿中的
  /// （延长音还在响 / 延长位静默，后面的音尚未发声）停在**延长位拍位**
  /// [from]——不是"前一个发声的音"：延长位上无音时（月下之恋 m57，
  /// 延长号在 2.25 拍、该小节声音只到 2.0）指针已走过 2.0 的位置，停
  /// 回前音 = 指针往回跳再跳回（2026-11-27 用户实测"m57 指针突然往回
  /// 显示再前进"）；停在 from 前后都连续（延长位有音时 from 就是那个
  /// 音的拍位）。
  @override
  double playBeatAt(double seconds) {
    if (_beatSeconds <= 0) return 0;
    var t = seconds / _beatSeconds;
    for (final p in _pauses) {
      if (t > p.from + p.extra + 1e-9) {
        t -= p.extra;
      } else if (t > p.from) {
        return p.from;
      } else {
        break;
      }
    }
    return t;
  }

  /// 活动滑音 ramp（handle → PitchShift 逐 tick 推进）。
  final List<_SlideRamp> _slides = [];
  final List<_VolumeRamp> _volumeRamps = [];

  /// 滑音 ramp 推进（pitchShift 保时长只变音高）。步进粒度 16ms
  /// （2026-11-24 用户实测"7 音发音不对"嫌疑修复：原挂 50ms 主 tick，
  /// tick 忙时滑音卡顿不连贯——移到位置刷新器每拍三次，与调度主
  /// tick 解耦；steps 计算同步按 16ms 折算，见调度处 clamp）。
  void _advanceSlides() {
    if (_slides.isEmpty) return;
    _slides.removeWhere((s) {
      // 句柄已失效（播完/被切）：直接清除。
      if (!_sound.getIsValidVoiceHandle(s.handle)) return true;
      s.step++;
      if (s.pingpong) {
        // 揉弦往复（三角波循环）：from→to→from 循环推进，音结束才清。
        final cycle = s.steps * 2;
        final t = (s.step % cycle) / s.steps; // 0..2
        final v = t <= 1 ? t : 2 - t; // 三角 0..1..0
        _sound.setPitchShift(
            s.src, s.handle, s.from + (s.to - s.from) * v);
        return false;
      }
      final t = s.step / s.steps;
      final v = s.from + (s.to - s.from) * t;
      _sound.setPitchShift(s.src, s.handle, v);
      return s.step >= s.steps; // ramp 完成后保持终值到 voice 自然结束
    });
  }

  /// 音量 ramp 推进（FadeIn/FadeOut；16ms 步进，到位即移除）。
  void _advanceVolumeRamps() {
    if (_volumeRamps.isEmpty) return;
    final now = _sound.engineNow();
    _volumeRamps.removeWhere((r) {
      if (r.startAt > now) return false; // 未到起坡时刻（泛音 grace 延迟淡出）
      r.step++;
      final t = (r.step / r.steps).clamp(0.0, 1.0);
      final base = r.from + (r.to - r.from) * t;
      _voiceBase[r.handle.hashCode] = base;
      _sound.setVoiceVolume(r.handle, base * _volume);
      return r.step >= r.steps;
    });
  }

  // 测试观察口（快放柔和淡出 ramp 的存在性与步数断言用；ramp 推进由
  // 16ms posTimer 驱动，测试里不可控——同 onTick 直测先例）。
  @visibleForTesting
  int get volumeRampCount => _volumeRamps.length;
  @visibleForTesting
  int get lastVolumeRampSteps =>
      _volumeRamps.isEmpty ? 0 : _volumeRamps.last.steps;

  /// 变速：播放/暂停中重锚时间轴保持当前**谱面位置**；未播放直接生效。
  /// 位置轴 = 谱面秒（2026-12-02 根治，与页面层/KS 路径同口径）：rate 只
  /// 决定谱面秒走多快——AB 点、点音起播、播放头都不随变速漂移，变速瞬间
  /// 音乐位置连续（此前位置 = 流逝秒÷rate、重锚又按 位置×rate 取事件，
  /// 两条公式互相矛盾：0.75x 下回 A 实际落在 A×0.75、每个重锚点后先静音
  /// 位置×(1-rate) 秒——渐进提速"无声音、片段反复"的真根因）。
  /// 声部播放速率与倍速彻底分开——scale 只传移调值 e.speed（2026-12-14
  /// 规格 2.1 变速不变调：重锚切掉的声部按原音高重排，不存在"变速改变
  /// 发声音高"；倍速只缩放 atTime 与时长）。KS 降级路径用 setVoiceSpeed
  /// 缩放时长 + PitchShift 反向补偿音高（见 ScorePlayer._applyRate）。
  void setRate(double r) {
    _progCount = 0; // 手动变速接管：渐进计数清零（重新练熟起点）
    // 先算再设：位置按旧零点读，必须在 _t0 重排前算。**暂停中引擎时钟
    // 仍在走**，_positionSeconds() 会把暂停时长算进去（续播点被推到曲
    // 外、恢复即曲终——dsh 终测实锤）——暂停态读暂停点。
    final pos = !_playing
        ? (_pendingSeek ?? 0)
        : _paused
            ? _pausedAt
            : _positionSeconds();
    // 预备中变速（起播/AB 回跳的 count-in 尚未结束）：预备拍按新速从此
    // 刻重铺，音乐仍从起播点开始——预备的作用是给**新速度**一个拍速
    // 参照；此时位置停在起播点，按它重锚会让音乐跳过预备立即起播。
    // 暂停中不重铺（恢复时直接从暂停点续播）。
    final countStart = _countInUntilRaw ?? 0.0;
    final countLen = _playing && !_paused && _inCountIn()
        ? countStart - _countInFromRaw!
        : 0.0;
    _rate = r.clamp(0.25, 3.0);
    // 手动调整到 ≥1.0：渐进停止增加（用户语义；渐进自身提到 1.0 也
    // 走此路径同样停）。
    if (_rate >= 1.0 - 1e-9) _progOn = false;
    if (_playing) {
      if (countLen > 0) {
        _beginCountIn(countStart, countLen);
      } else {
        _reanchor(pos, keepPause: _paused);
      }
    }
  }

  /// 时间轴重锚：当前**谱面位置** [pos]（秒）不变，零点/指针重排——谱面
  /// 秒 pos 的音此刻发声（at = _t0 + pos/rate = now）。
  /// [keepPause] 暂停中只重排暂停点（恢复时按新零点续走）。
  /// [t0OffsetSec] 零点真实秒推迟量（预备拍用，见 _beginCountIn：必须在
  /// 内部递归 onTick 调度之前生效，否则音乐会被排进预备区间）。
  void _reanchor(double pos,
      {required bool keepPause, double t0OffsetSec = 0}) {
    _killVoices(); // 现场 + 预调度声部全切（重排后重调度）
    _clearCountIn(); // 重锚 = 不在预备中（需要预备的调用方随后重铺）
    if (keepPause) {
      _pausedAt = pos;
      // 暂停态 seek 播放头即时跟随（2026-11-04 用户实测实锤：点音定位
      // 后 positionSeconds 留在旧暂停点——用户暂停时机常在小节边界附近，
      // 看上去就是"跳到前一小节最后位置"；恢复播放前的 UI 全错）。
      positionSeconds.value = pos;
    } else {
      // 谱面秒 pos 此刻发声：_t0 = now - pos/rate（再按需推迟）。
      _t0 = _sound.engineNow() -
          Duration(microseconds: (pos / _rate * 1e6).round()) +
          Duration(microseconds: (t0OffsetSec * 1e6).round());
    }
    while (_pointer > 0 && _pending[_pointer - 1].time >= pos - 1e-9) {
      _pointer--;
    }
    while (_pointer < _pending.length &&
        _pending[_pointer].time < pos - 1e-9) {
      _pointer++;
    }
    // 打点指针同款重定位（打点与音符同轴：变速/seek 后不漏拍不重响）。
    while (_tickPointer > 0 &&
        _tickTimeline.isNotEmpty &&
        _tickTimeline[_tickPointer - 1].time >= pos - 1e-9) {
      _tickPointer--;
    }
    while (_tickPointer < _tickTimeline.length &&
        _tickTimeline[_tickPointer].time < pos - 1e-9) {
      _tickPointer++;
    }
    if (!keepPause) {
      onTick(); // 立即调度 pos 起的音（不等 50ms tick）
      if (_playing) _publishPosition();
    }
  }

  /// 进入预备（起播 count-in / AB 回跳 / 预备中变速重铺）：音乐从谱面
  /// [startRaw] 起，之前先打一小节预备拍——零点推迟 lenRaw/rate **真实
  /// 秒**（拍距随 rate 缩放，与音乐一致；lenRaw = 预备的谱面秒长度），
  /// 预备拍落在 [now, now+lenRaw/rate)、全在未来；预备拍不占谱面时间轴
  /// （A 点靠前也不会把拍挤到过去）。
  void _beginCountIn(double startRaw, double lenRaw) {
    _countInEndingFired = false; // 重铺（变速等）后重新武装收尾回调
    _reanchor(startRaw, keepPause: false, t0OffsetSec: lenRaw / _rate);
    _scheduleCountIn(startRaw);
    _publishPosition();
  }

  /// 预备区间（谱面秒）：[起播点 − 预备长, 起播点)。null = 不在预备。
  bool _inCountIn() =>
      _countInUntilRaw != null && _rawNow() < _countInUntilRaw! - 1e-9;

  void _clearCountIn() {
    _countInFromRaw = null;
    _countInUntilRaw = null;
  }

  /// 事件轴（谱面秒）上的当前位置——at(谱面秒) = _t0 + 谱面秒/rate 的逆。
  /// 预备中落在起播点之前（可为负），不钳 0：调度窗口与预备判定用它。
  double _rawNow() =>
      (_sound.engineNow().inMicroseconds - _t0.inMicroseconds) /
          1e6 *
          _rate;

  /// 播放头发布（UI 契约：恒 ≥ 0）：预备中停在**音乐起播点**（预备拍
  /// 不占谱面时间轴，灯排全闪表示预备中），其余时刻 = 当前谱面秒。
  /// 返回发布值（调用方按需封顶）。
  double _publishPosition() {
    final until = _countInUntilRaw;
    if (until != null) {
      // 预备拍临近结束：通知一次宿主（干录静音要抢在 A 点第一个音之前）。
      // 已越过边界仍未触发过时照发（刷新器被拖延的兜底）。
      final remaining = until - _rawNow();
      if (remaining < _countInEndLead &&
          !_countInEndingFired &&
          _playing &&
          !_paused) {
        _countInEndingFired = true;
        onCountInEnding?.call();
      }
    }
    final shown = until != null && _rawNow() < until - 1e-9
        ? until
        : _positionSeconds();
    positionSeconds.value = shown;
    return shown;
  }

  @override
  double durationSeconds = 0;
  @override
  final ValueNotifier<double> positionSeconds = ValueNotifier(0);

  @override
  bool get playing => _playing;
  @override
  bool get paused => _paused;

  /// 前瞻调度窗口：每次 tick 把窗口内的事件全部钉到引擎时钟。
  /// 2.0（2026-11-24 用户实测"第一小节后半天没反应"）：窗口 0.5s 时
  /// tick 被 GC/内存压力拖超 0.5s 即断流（KS 路径单流无此弱点）——
  /// 加宽到 2s，tick 卡 1.5s 内不断流；事件全部预载驻内存，提前钉零
  /// 成本。voice 并发相应增大（上限 128 已配套）。
  static const _horizonSeconds = 2.0;

  /// 闷音 x 兜底（打板采样装载失败退回闷音拨弦时）：与 KS 路径同款 0.3s
  /// 截短。打板采样本身自然播完不截短。
  static const _mutedSeconds = 0.3;

  /// 解析 IR → 预载本曲触到的采样 → 开始调度。返回 false 表示采样路径
  /// 不可用（资源缺失/引擎不可用/无可发音符），调用方降级 KS。
  /// 预载耗时 ~0.1-0.5s（首次，之后缓存命中）：调用方负责忙碌反馈。
  /// 最近一次 sample→KS 降级原因（UI 提示用；null = 未降级/未播过）。
  String? lastFailReason;

  Future<bool> play(ScoreIr ir, {double? startAt}) async {
    if (_playing) return true;
    // 插针根治（2026-11-25 三轮实锤）：play 内部的 await stop() 会执行
    // "停止=回开头，清未生效的 seek 记忆"——startAt 写在 stop **之后**
    // 才不被自家 stop 清掉（写在 stop 前 = 三轮"插针后播放从头"的真凶）。
    await stop();
    if (startAt != null) {
      _pendingSeek = startAt;
    }
    final ok = await _startPreloaded(ir);
    // 起播失败（降级 KS）时清掉起播记忆：页面已把起播点显式带给 KS，
    // 这份记忆若残留，停止后会被当成"插针"（12-03 复核探针实锤：预载
    // 失败后，没有新插针时下一次起播仍从旧位置开始）。
    if (!ok) _pendingSeek = null;
    return ok;
  }

  /// play 的主体（停止清理与起播记忆写入之后）。
  Future<bool> _startPreloaded(ScoreIr ir) async {
    final gen = _gen;
    try {
      if (!_collectEvents(ir)) {
        lastFailReason = '无可发音符（_collectEvents 返回 false）';
        debugPrint('[sample] 降级 KS：$lastFailReason');
        return false;
      }
    } catch (e, st) {
      lastFailReason = '解析异常 $e';
      debugPrint('[sample] 降级 KS：_collectEvents 异常 $e\n$st');
      return false; // 调弦解析失败等坏 IR：整曲降级 KS
    }
    for (final e in _pending) {
      // 死音 x（V1.4 规格 3.2）：改播拇指拍弦闷音采样——播放速率 1.0
      // 不移调、自然播完不截短（见 onTick 调度处 deadSlap 分支），音量
      // 仍走死音力度比例（_collectEvents 的 0.7 层）。装载失败退回下方
      // 闷音拨弦原路径（0.3s 截短），播放不中断。
      if (e.muted) {
        final perc = await _bank.loadDeadSlap();
        if (gen != _gen) return false; // 预载期间被 stop：放弃起播
        if (perc != null) {
          e.src = perc;
          e.speed = 1.0; // 打板采样按录音原速发声，不随品位移调
          e.deadSlap = true;
          continue;
        }
      }
      var src = await _bank.load(e.file);
      if (gen != _gen) return false; // 预载期间被 stop：放弃起播
      if (src == null) {
        // **单采样失败兜底**（2026-11-23 用户实证：泛音 ogg 解码失败
        // 曾把整曲打回 KS 合成音色——数据层扫描全绿后实锤为运行时解
        // 码问题）：回退同弦普通拨弦采样（最近品 speed 移调近似），
        // 音色略偏但播放继续——不为一枚采样放弃整曲真采样。
        final fb = SteelSampleBank.resolve(
            string: e.string,
            fret: 0,
            soundingMidi: e.soundingMidi,
            technique: null,
            downstroke: false,
            harmonicOffset: null);
        if (fb != null) {
          src = await _bank.load(fb.file);
          if (src != null) {
            debugPrint('[sample] 单采样兜底 ${e.file} → ${fb.file}');
            e.file = fb.file;
            e.speed = fb.speed;
          }
        }
      }
      if (src == null) {
        lastFailReason = _bank.lastLoadError != null
            ? '采样加载失败 ${e.file}：${_bank.lastLoadError}'
            : '采样加载失败 ${e.file}';
        debugPrint('[sample] 降级 KS：$lastFailReason');
        return false; // 连兜底都缺：系统性问题才整曲降级
      }
      e.src = src;
    }

    // PitchShift 滤镜只激活在真正用到的音源上（滑音 / 揉弦 / 弯音 / 颤音
    // 交替粒）。滤镜一旦激活，该音源的每个声部每帧都要跑一次拉伸器
    // （shift=1.0 也不跳过）——全曲激活在 iPad 上把音频线程压到打点发毛。
    // slideEndSpeed 由 _attachSlideTargets 稍后回填，这里按 slide 标志取。
    final needShift = <AudioSource>{
      for (final e in _pending)
        if (e.src != null &&
            (e.slide ||
                e.vibrato ||
                e.pitchFixed != null ||
                e.pitchFrom != null ||
                e.pitchTo != null))
          e.src!,
    };
    for (final s in needShift) {
      _sound.activatePitchShift(s);
    }

    // 128（2026-11-24 用户实测 Flower 三连音"闷住"）：真采样每音一个
    // voice 且余振 2s——三连音密集段 × 多弦并发轻松破 64，soloud 超限
    // 新音直接不出声。上限翻倍余量；同弦打断（制谱基准 同款：新拨停旧振）
    // 是治本方案，待办。
    _sound.setMaxActiveVoiceCount(128);
    // 打点音源预载（节拍器页同款 click）：count-in 调度前必须就绪。
    await _loadTickSources();
    // 输出设备先于时间轴启动，并在整段播放期间保持运行（2026-12-09
    // 用户实测"点击播放没响应"）：输出设备平时空闲自停、引擎时钟随之
    // 冻结（见 SoundEngine.setDeviceKeepAlive），此前起播全靠"排入的第一
    // 个声部"顺带把设备拉起来——起播瞬间没有声部可排时（仅视觉档的预备
    // 拍不出声、关打点后的长休止、暂停后恢复），设备不起、时钟不走，
    // 播放停在原地。设备起不来则抛出，由页面提示；启动期间被 stop（页面
    // 已关闭）则以 false 返回，页面据此不再降级到合成音色。
    await _sound.startDevice();
    if (gen != _gen) return false;
    _sound.setDeviceKeepAlive(true);
    // 未播放时的 seek 记忆（点音起播）：音乐起播点（谱面秒），指针跳过
    // 起点之前的事件。
    // AB 已设且起播点在 B 之后：起播后第一拍就会回到 A——直接从 A 起播
    //（那一小节预备拍就是这次播放的"第一次"）。不在 B 之后再铺一层起播
    // 预备拍：它会被紧接着的回跳改写零点，落进 A 之后的音乐中间（复核
    // 探针实锤的幽灵打点）。
    var rawSeek = _pendingSeek ?? 0;
    _pendingSeek = null;
    final a0 = loopA, b0 = loopB;
    if (a0 != null && b0 != null && rawSeek >= b0) rawSeek = a0;
    // 起播点在循环段 [A, B) 内：起播预备拍就是这次播放的"第一次"。
    _loopCountInDone = a0 != null && b0 != null && rawSeek >= a0 && rawSeek < b0;
    _playing = true;
    _paused = false;
    _pausedAt = 0;
    // 起播 count-in（2026-12-01）：音乐起播点前打一小节预备拍（点音
    // 起播/从头播都给，主流制谱软件同款）；打点关闭/音源缺失则直接
    // 从起播点开播。**预备拍必须排在音乐之前**——2026-12-01 用户实测
    // "第一小节直接被略过去"的根因是零点符号写反让音乐从预备段之后起。
    // 打点关闭/仅视觉/声音+视觉三态（2026-12-07）：只要视觉开着就有
    // 起播预备拍的节律；是否出声由 _scheduleTick 按模式决定。
    final (countFrom, _) = _countInTicks(rawSeek);
    final countLen = rawSeek - countFrom;
    if (tickMode.hasVisual && countLen > 0) {
      _beginCountIn(rawSeek, countLen);
    } else {
      _reanchor(rawSeek, keepPause: false);
    }
    // （_reanchor / _beginCountIn 内部已立即调度开头的音，不等首个 tick。）
    _timer = Timer.periodic(const Duration(milliseconds: 50), (_) => onTick());
    _posTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (_playing && !_paused) {
        _publishPosition();
        _updateTickBeat();
        _advanceSlides(); // 滑音/揉弦 ramp 16ms 平滑（50ms 主 tick 卡顿致滑音卡）
        _advanceVolumeRamps();
      }
    });
    return true;
  }

  /// 预建时间轴（停止态定位用，2026-11-27）：曲谱打开时调用——不必先
  /// play，`startSecondsForBeat / playBeatAt / linearBeatAt` 就能给出与
  /// 播放一致的位置（此前"从未播放过"时轴表为空，点音插针回落到页面层
  /// 的线性换算，有延长记号的谱会偏早"顺延之和"）。非 6 弦谱不建表
  ///（采样路径不可用，与 _collectEvents 的门一致）。
  void prepare(ScoreIr ir) {
    if (ir.tuning.length != 6) return;
    _buildAxis(ir);
  }

  /// 时间轴表是否已建（prepare/play 之后为真）：页面层选"秒 ↔ 拍换算
  /// 用哪个播放器"的判据——停止态下活动播放器是 KS（无表、线性轴），
  /// 而采样轴含延长记号顺延，两轴在延长号谱上不等价；换算必须与**将来
  /// 实际发声**的采样轴同源（采样优先策略）。
  bool get timelineReady => _beatSeconds > 0;

  /// 展开轴表：全曲/各小节四分拍数、拍长、反复展开序及各元素起始拍、
  /// 延长记号停顿表。play（_collectEvents）与 prepare 共用——**秒 ↔ 拍
  /// 的换算只认这套表**。
  void _buildAxis(ScoreIr ir) {
    // 全曲/小节级四分拍数（2026-11-19 Prologue 根治：6/8 = 3 四分拍，
    // 按分子计拍此前小节时长 2x——score_ir.measureQuarterBeats 唯一
    // 事实源）。
    final globalBeats = measureQuarterBeats(ir.timeSignature);
    _beatsPerBar = globalBeats;
    // 各小节实际四分拍数（2026-11-10 Flower 1/4 pickup 修复：小节级
    // 拍号参与，展开时间轴累计不再按全局拍数错位）。
    _beatsOfMeasures = [
      for (final m in ir.tracks.first.measures)
        measureQuarterBeats(m.timeSignature, fallback: globalBeats)
    ];
    _beatSeconds = 60.0 / ir.tempo;
    final measures = ir.tracks.first.measures;
    final order = expandMeasures(measures);
    // 展开序各元素起始拍（播放头反查用）：逐元素按其**小节实际拍数**
    // 累计（pickup 1/4 小节只占 1 拍）。
    final starts = <double>[];
    var acc = 0.0;
    for (var k = 0; k < order.length; k++) {
      starts.add(acc);
      acc += _beatsOfMeasures[order[k]].toDouble();
    }
    playbackOrderStarts
      ..clear()
      ..addAll(starts);
    playbackOrderMeasures
      ..clear()
      ..addAll(order);
    // 延长记号停顿表：延长位 [from] 上的音准时响（制谱基准 语义），其后的
    // 音顺延 [extra]；停顿中指针停 [from]（playBeatAt）。
    _pauses.clear();
    for (var k = 0; k < order.length; k++) {
      final m = measures[order[k]];
      for (final fm in m.fermatas) {
        _pauses.add((from: starts[k] + fm.beat, extra: fm.length));
      }
    }
    _pauses.sort((a, b) => a.from.compareTo(b.from));
  }

  /// IR → 事件 + 时长。失败（调弦解析/空事件）返回 false。
  /// 播放按 **反复展开序列**（expandMeasures，2026-11-02 制谱基准 复刻）：
  /// 曲内反复跳回、结尾按遍数走向；时间轴 = 展开序累计拍位。
  bool _collectEvents(ScoreIr ir) {
    _pending.clear();
    if (ir.tuning.length != 6) return false; // 钢弦采样库按 6 弦录制
    final tunings = [for (final s in ir.tuning) Note.parse(s)];
    _buildAxis(ir);
    final beatSeconds = _beatSeconds;
    final measures = ir.tracks.first.measures;
    final order = playbackOrderMeasures;
    final starts = playbackOrderStarts;
    var endBeat = 0.0;
    // 交替拨弦（2026-11-01 技法音效）：同弦出音轮换 Up/Down 层。
    final strokeFlip = <int, bool>{};
    // tie 链尾查表（2026-11-19 Prologue 修复：sample 路径 tieEnd 此前
    // 直接跳过不延长链首音——KS 路径有"时长累计回链首"，sample 没有
    // → 押尾持续低音类长音被截断在链首时值、repeat 末小节听感无声
    // （用户"指针到了不响、返回才响"实测：m28 三个 tie 音无新事件）。
    // 同弦最近发声事件 = 链首（gp3/4 拍级 tie 同弦链语义）。
    final lastEventOfString = <int, _PendingEvent>{};
    for (var k = 0; k < order.length; k++) {
      final m = measures[order[k]];
      final baseBeat = starts[k]; // 小节级拍数累计（pickup 修复）
      for (final n in m.notes) {
          if (n.tieEnd) {
            // tie 续接端不出音（时长累计回链首——KS 路径同款）。
            final head = lastEventOfString[n.string];
            if (head != null) {
              head.noteSeconds += n.duration * beatSeconds;
            }
            continue;
          }
          // 弦号映射与渲染器同款：string 1（最细）→ tunings[5]；
          // 发声 MIDI 按通道语义（渲染器同款 capoApplied 公式）：
          // gpx=绝对品（+capo）、AI=夹后品（已含不补）。
          final capoShift = ir.capoApplied ? 0 : ir.capo;
          final soundingMidi =
              tunings[6 - n.string].midi + capoShift + n.fret;
          final down = !(strokeFlip[n.string] ?? false);
          strokeFlip[n.string] = down;
          final r = SteelSampleBank.resolve(
              string: n.string,
              fret: n.fret,
              soundingMidi: soundingMidi,
              technique: n.technique,
              downstroke: down,
              // 泛音偏移交给采样库（强制真泛音采样 + speed 移调，
              // 2026-11-07：原 pitchFixed 移调叠加拨弦采样，音色与弹奏
              // 无差——用户实测反馈根因）。
              harmonicOffset: n.harmonicOffset);
          if (r == null) continue; // 弦号越界的坏数据：跳过该音
          // 展开序拍位（反复第二遍的同一小节播在后续时间轴上）。
          final absBeat = baseBeat + n.beat;
          // 采样时长 = 音符时值 + 极短余振（0.08s，2026-10-31 二轮收窄：
          // 0.15s 在 82bpm 快速指弹中仍叠出"抢拍"感）。
          var noteSeconds = n.duration * beatSeconds + 0.08;
          // 力度（2026-11-01 技法音效，制谱基准 无独立采样靠力度近似——其
          // 内部同为采样+处理）：击勾端弱击 0.75、闷音暗弱 0.7。
          var volume = (n.hopoEnd || n.hopoStart)
              ? 0.75
              : (n.technique == 'x' ? 0.7 : 1.0);
          // 符号播放映射（2026-11-04 制谱基准 对照补完）：
          // - Ghost 幽灵音 = 极弱（制谱基准 ~0.3-0.5 力度带）
          // - Accent 重音 = 强调（在 Dynamic/Velocity 基础上再抬）
          if (n.ghost) volume *= 0.4;
          if (n.accent) volume *= 1.15;
          // 装饰泛音音量穿透（2026-11-25 LSA `<12>^2` 被主音音头掩蔽：
          // grace 90ms 与主音起音间隔仅 17ms 人耳难分——泛音采样无慢
          // 起音（起音 0ms 实锤），时长方向已实证无效，音量是唯一杠杆。
          // ×1.4 穿透主音音头，短闪可闻）。
          if (n.grace && n.harmonicOffset != null) volume *= 1.4;
          // 时值截短（制谱基准 同款发声行为）：
          // - Staccato 断音 = 时值减半（留空拍感）
          // - Grace 装饰音 = 快速一闪（~60ms；2026-11-19 改钳制口径：
          //   GP3/4/5 装饰音 IR 时值已是 64 分级短值 0.0625 拍=50ms，
          //   ×0.12 只剩 6ms 几乎无声；gpif beat 级 grace 时值较长。
          //   两种来源统一钳到 60ms 一闪，与 制谱基准 装饰听感一致）
          if (n.staccato) noteSeconds *= 0.5;
          // Grace 装饰音钳制（2026-11-25 LSA 三轮实测定案）：泛音采样
          // 起音 0ms（快）但 90ms 截停仍"听不到"——soloud duration 到
          // 点硬停对短高频泛音的听感损耗实测显著；150ms 给足音色建立，
          // 与主音起播（107ms）轻叠 43ms（泛音已入衰减段，混感可接受）
          // ——可闻性优先。普通拨弦 grace 维持 60ms。
          if (n.grace) {
            noteSeconds = math.min(
                noteSeconds, n.harmonicOffset != null ? 0.15 : 0.06);
          }
          // Dynamic 力度映射（2026-11-02 制谱基准 播放复刻）：力度记号影响
          // 发声音量（制谱基准 同款——ff 到 pp 的 MIDI 力度带）。
          volume *= _dynamicVolume(n.dynamicMark);
          // Note Velocity（MIDI 0-127）：线性映射夹 0.35-1.0。
          if (n.velocity != null) {
            volume *= ((n.velocity! / 127.0) * 0.65 + 0.35)
                .clamp(0.35, 1.0);
          }
          // 震音拨（2026-11-02 制谱基准 播放复刻）：该音符时值内按 32 分
          //（0.125 拍）快速重复发声（首音满时值，其余短音衰减）。
          if (n.tremolo && n.duration > 0.15) {
            const step = 0.125;
            var t = n.beat;
            var k = 0;
            while (t < n.beat + n.duration - 1e-9) {
              final seg = k == 0 ? step : step; // 等长 32 分颗粒
              _pending.add(_PendingEvent(
                  time: (baseBeat + t) * beatSeconds,
                  file: r.file,
                  speed: r.speed,
                  muted: n.technique == 'x',
                  noteSeconds: seg * beatSeconds + 0.08,
                  volume: volume * (k == 0 ? 1.0 : 0.8),
                  slide: false,
                  string: n.string,
                  absBeat: baseBeat + t,
                  fixedDur: true,
                  soundingMidi: soundingMidi));
              t += seg;
              k++;
            }
            final e2 = baseBeat + n.beat + n.duration;
            if (e2 > endBeat) endBeat = e2;
            continue;
          }
          // 颤音 Trill（2026-11-04 制谱基准 对照补完）：32 分与上方大二度
          //（2 半音，制谱基准 默认交替音程）快速交替——奇数粒固定移调
          //（PitchShift 恒定，非 ramp）。曲库样本无 Trill 数据（探针
          // 实锤），交替音程/速度按 制谱基准 默认，待真实谱校准。
          if (n.trill && n.duration > 0.15) {
            const step = 0.125;
            var t = n.beat;
            var k = 0;
            while (t < n.beat + n.duration - 1e-9) {
              final e = _PendingEvent(
                  time: (baseBeat + t) * beatSeconds,
                  file: r.file,
                  speed: r.speed,
                  muted: n.technique == 'x',
                  noteSeconds: step * beatSeconds + 0.08,
                  volume: volume * (k.isEven ? 1.0 : 0.85),
                  slide: false,
                  string: n.string,
                  absBeat: baseBeat + t,
                  fixedDur: true,
                  soundingMidi: soundingMidi);
              if (k.isOdd) e.pitchFixed = 2.0; // 交替粒 +2 半音
              _pending.add(e);
              t += step;
              k++;
            }
            final e3 = baseBeat + n.beat + n.duration;
            if (e3 > endBeat) endBeat = e3;
            continue;
          }
          _pending.add(_PendingEvent(
              time: absBeat * beatSeconds,
              file: r.file,
              speed: r.speed,
              muted: n.technique == 'x',
              noteSeconds: noteSeconds,
              volume: volume,
              slide: n.slide != null,
              graceHarm: n.grace && n.harmonicOffset != null,
              string: n.string,
              absBeat: absBeat,
              soundingMidi: soundingMidi,
              arpeggio: n.arpeggio,
              brush: n.brush,
              vibrato: n.vibrato,
              fade: n.fadding,
              // 技法短值（不随 2026-11-24"普通音完整衰减"放满）：staccato、
              // deco（GP3/4/5 装饰音合成的普通音——2026-11-19 用户决策
              // "时值自然一闪"；11-24 改完整衰减时清单漏了它，装饰音与
              // 本体同拍叠响满 2s = 长鸣回归，11-27 补回）、非泛音 grace。
              fixedDur: n.staccato ||
                  n.deco ||
                  (n.grace && n.harmonicOffset == null)));
          // tie 链首登记（Prologue 修复：tieEnd 时长累计目标）。
          lastEventOfString[n.string] = _pending.last;
          // 弯音/摇把（2026-11-04 制谱基准 补完）：bend 曲线首尾优先，
          // 否则拍级摇把 origin→destination。首尾相等（全 0 占位）不挂。
          // 泛音不走 pitchFixed（2026-11-07：音高由泛音采样的 speed 全权
          // 移调——resolve(harmonicOffset) 已覆盖，叠加会双重移调）。
          {
            final pFrom = n.bend != null && n.bend!.isNotEmpty
                ? n.bend!.first.value
                : (n.whammy != null ? n.whammy![0] : null);
            final pTo = n.bend != null && n.bend!.isNotEmpty
                ? n.bend!.last.value
                : (n.whammy != null ? n.whammy![1] : null);
            if (pFrom != null &&
                pTo != null &&
                (pFrom - pTo).abs() > 1e-6) {
              _pending.last.pitchFrom = pFrom;
              _pending.last.pitchTo = pTo;
            }
          }
          final e = absBeat + n.duration;
          if (e > endBeat) endBeat = e;
        }
      // failed 小节：不出音但拍位照占（展开轴连续，静音小节）。
    }
    if (_pending.isEmpty) return false;
    // 延长记号顺延（2026-11-07 制谱基准 对照补完，月下之恋 8 处真值）：
    // 含 Fermata 的小节，拍位 ≥ offset 的事件（含后续小节——absBeat
    // 单调）time 顺延 length 拍；多记号逐个累计。排序前改 time。
    // 延长记号顺延（2026-11-07 制谱基准 对照补完，月下之恋真值）：延长位上
    // 的音准时响，其**后**的事件（含后续小节——absBeat 单调）time 顺延
    // length 拍。停顿表由 _buildAxis 建（prepare 与 play 同源）。
    var fermataExtra = 0.0;
    for (final p in _pauses) {
      final extra = p.extra * beatSeconds;
      for (final e in _pending) {
        if (e.absBeat > p.from + 1e-9) e.time += extra;
      }
      fermataExtra += extra;
    }
    // 构造序号（add 序全序化——同 time 翻转防护，dsh 三轮 P1）。
    for (var i = 0; i < _pending.length; i++) {
      _pending[i].seq = i;
    }
    _pending.sort((a, b) => a.time != b.time
        ? a.time.compareTo(b.time)
        : a.seq.compareTo(b.seq));
    // 余振自适应（2026-11-19 Prologue 全曲每小节末 1.5-2.5s 空白根治）：
    // 拨弦音长 = 时值 + 0.08s 截停在慢速段掐掉延音（2026-10-31 防快谱
    // 抢拍收窄的副作用——快谱对、慢谱断）。修：noteSeconds 补齐到
    // **同弦下一事件**（衔接不断）或自然衰减上限 1.2s（真实吉他拨弦
    // 衰减量级）——快谱音距小则余振小（不叠不抢）、慢谱小节末长空
    // 段余振 1.2s（延音连续）。muted/tremolo/trill 的既有短值不覆盖
    // （natural > 原值才补）。
    for (var i = 0; i < _pending.length; i++) {
      final e = _pending[i];
      var nextSame = double.infinity;
      for (var j = i + 1; j < _pending.length; j++) {
        if (_pending[j].string == e.string) {
          nextSame = _pending[j].time;
          break;
        }
      }
      final natural =
          math.min(2.0, nextSame - e.time).clamp(0.0, double.infinity);
      // 刻意短时值（断音/装饰/震音/颤音颗粒）不补齐（dsh 终审 P1-2：
      // 注释声称的"既有短值不覆盖"仅指 natural 更小的情形——孤立短音
      // 后静默 ≥1.2s 时 natural 反超，技法语义被吞）。
      // 制谱基准 Sus 采样行为对齐（2026-11-24 用户实测 Flower 三连音"闷住"
      // 根因修复）：真采样按音符时值+0.08s 截停把延音尾巴全砍（三连音
      // 每音仅 0.25s，起音刚过就掐——KS 合成衰减快无此感）→ 改为
      // 制谱基准 同款：普通音**不按时值截停**，音长 = 同弦下一音打断点或
      // 采样自然衰减（采样 2s 全长）；fixedDur（staccato/grace/tremolo/
      // trill 粒）保留技法短值。
      if (!e.fixedDur) {
        e.noteSeconds = natural;
      }
    }
    _staggerArpeggios();
    _attachSlideTargets();
    // 时长含尾音（与渲染器同款 1.2s）：末音采样自然衰减不受限，
    // 越线余振由下一轮 play/stop 收割（见 stop）。延长记号的总顺延秒
    // 同步计入。位置/时长都是谱面秒，与 rate 无关（12-02 位置轴统一）。
    _rawDurationSeconds = endBeat * beatSeconds + fermataExtra;
    // 时长 = 谱面秒 + 1.2s 尾音，与 rate 无关（位置轴同口径）。
    durationSeconds = _rawDurationSeconds + 1.2;
    _lastIr = ir;
    _buildTicks(ir); // 播放打点时间轴（与音符同轴；metronomeOn 关时空）
    return true;
  }

  /// 谱面总时长（不含 1.2 尾音）：duration = _raw + 1.2。
  double _rawDurationSeconds = 0;

  // —— 播放打点（2026-12-01 跟练，主流制谱软件同款）——
  // 打点与音符同一事件轴（原速秒）：变速只重锚不重排 → 打点频率随
  // rate 自动同步变化（渐进提速跟随免费）。KS 降级路径无打点（离线
  // 渲染混音待补）。
  /// 播放打点模式（2026-12-07 三选，取代原布尔开关；同一个按钮循环
  /// 切换）：关 / 仅视觉 / 声音+视觉。默认声音+视觉（用户 12-01 定稿）。
  TickMode tickMode = TickMode.full;

  /// 是否有视觉打点（灯排、预备拍节律）——"关"以外的两档都有。原代码
  /// 里 metronomeOn 的用法都是这个含义，保留名字少改调用点。
  bool get metronomeOn => tickMode.hasVisual;
  bool countInOnLoops = true; // AB 循环回 A 前给一小节预备拍
  /// 开关关（countInOnLoops=false）时：每次开始播放后只在**第一次**回到 A
  /// 时打一小节，之后回 A 直接续播（用户口径"只有第一次打点多一小节，
  /// 其余循环没有"——"第一次"指第一次回到 A）。本标记 = 这次播放已经
  /// 打过；从循环段内起播时，起播那一小节就是"第一次"。
  bool _loopCountInDone = false;
  List<TickPoint> _tickTimeline = const [];
  int _tickPointer = 0;
  /// 视觉打点（播放条灯排）：当前拍在小节内的位（0 基；-1 无；-2 =
  /// count-in 预备中——灯排全闪）。按**播放位置**每帧反查（见
  /// _updateTickBeat），与听觉同步。
  final ValueNotifier<int> tickBeat = ValueNotifier(-1);
  /// 当前小节打点拍数（灯排个数；随拍号变化的小节在铺轨时更新）。
  final ValueNotifier<int> tickPerBar = ValueNotifier(4);
  AudioSource? _tickDownSrc; // 小节首拍重音（高音 tick）
  AudioSource? _tickSrc; // 其余强拍
  bool _ticksLoaded = false; // tick 音源就绪（metronomeOn 时随 play 预载）
  /// 已排入的打点句柄（前瞻窗内 + 预备拍）：关打点时即时切掉——即关即停。
  final List<SoundHandle> _tickVoices = [];
  /// 预备区间（谱面秒；null = 无）：[起播点 − 预备长, 起播点)——"预备中"
  /// 判定与灯排全闪用。播放头在预备中停在起播点。
  double? _countInFromRaw;
  double? _countInUntilRaw;

  /// 预备拍是否进行中（起播/回跳的 count-in 铺轨后到音乐起播前）。
  /// AB 干录宿主以它为准衔接"预备拍何时结束"，不再自己估墙钟。
  bool get inCountIn => _inCountIn();

  /// 预备拍临近结束（剩 [_countInEndLead] 秒内，音乐即将从起播点开始）
  /// 时触发一次：宿主抢在 A 点第一个音出声之前完成静音等动作（干录）。
  /// 预备拍重铺（变速）后重新武装；无预备拍/被取消不触发。
  void Function()? onCountInEnding;
  bool _countInEndingFired = false;

  /// 预备拍收尾回调的提前量：宽过位置刷新周期（16ms），让宿主的静音
  /// 动作稳稳落在音乐起播之前；远小于最小音乐拍长，不会截掉预备拍
  /// 的最后一响。
  static const _countInEndLead = 0.05;
  /// 上次铺轨的 IR（播放中打开打点时重建时间轴用）。
  ScoreIr? _lastIr;

  /// 全曲打点口径（音乐拍）：小节级拍号有差异的谱，统一按全曲**最常见**
  /// 的小节拍号（并列取先出现的那种）。
  double _tickPerBar = 4;
  double _tickMusicBeatSeconds = 0;

  /// 铺打点时间轴（_buildAxis 之后调用）：反复展开序逐小节，重音在小节
  /// 第 1 拍，延长记号顺延与音符同规则。
  void _buildTicks(ScoreIr ir) {
    _tickTimeline = const [];
    _tickPointer = 0;
    _tickPerBar = 4;
    _tickMusicBeatSeconds = 0;
    if (!metronomeOn || _beatsOfMeasures.isEmpty) return;
    _tickTimeline = buildTickTimeline(
        measures: ir.tracks.first.measures,
        globalSignature: ir.timeSignature,
        order: playbackOrderMeasures,
        starts: playbackOrderStarts,
        beatsOfMeasures: _beatsOfMeasures,
        beatSeconds: _beatSeconds);
    if (_tickTimeline.isEmpty) return;
    // 口径取全曲占时最长的小节拍号，不能取第一小节：弱起的谱（第一小节
    // 1/4、其余 4/4）按第一小节算，全曲只剩一拍——灯排只有一盏红点、
    // 预备拍只打一声（2026-12-11 用户反馈）。占时按四分拍数累计（不是
    // 数小节个数）：只有一小节完整的弱起练习曲也取完整小节的拍号。按
    // 拍号统计而不是按拍数：12/8 和 4/4 都是 4 拍，但音乐拍长不同。
    final measures = ir.tracks.first.measures;
    String sigOf(int k) =>
        measures[k].timeSignature ?? ir.timeSignature;
    final weight = <String, double>{};
    for (var k = 0; k < measures.length; k++) {
      weight[sigOf(k)] = (weight[sigOf(k)] ?? 0) + _beatsOfMeasures[k];
    }
    final signature = weight.entries
        .reduce((a, b) => b.value > a.value ? b : a)
        .key;
    final perBar = metronomeBeatsPerBar(signature);
    // 音乐拍长用这种拍号的小节来换算（四分拍数 ÷ 每小节音乐拍数）。
    var model = 0;
    for (var k = 0; k < measures.length; k++) {
      if (sigOf(k) == signature) {
        model = k;
        break;
      }
    }
    _tickPerBar = perBar.toDouble();
    _tickMusicBeatSeconds =
        _beatsOfMeasures[model] / perBar * _beatSeconds;
    tickPerBar.value = perBar;
  }

  /// 起播点 [startRaw]（事件轴原速秒）之前的一小节预备拍。返回
  /// (预备区间起点, 逐拍时刻——时间升序)。
  /// 拍型：按"往回数到小节首拍"重音——即预备拍的最后一拍若是小节首拍
  /// 则为重音，其余强拍（与正常打点同款听感）。
  (double, List<TickPoint>) _countInTicks(double startRaw) {
    if (!metronomeOn || _tickMusicBeatSeconds <= 0) {
      return (startRaw, const []);
    }
    final n = _tickPerBar.round().clamp(1, 16);
    final beatSec = _tickMusicBeatSeconds;
    var t = startRaw;
    final ticks = <TickPoint>[];
    // 从起播点往回铺 n 拍；第 i 拍（自后往前数）是否落在小节首拍：
    // 起播点本身在小节内的拍位 off = (startRaw/beatSec) mod perBar ——
    // 精确算需要展开轴；简化为"最后一拍重音"（预告即将开始，主流
    // count-in 常见做法是整小节按重音规律，此简化听感等价）。
    for (var i = 0; i < n; i++) {
      t -= beatSec;
      ticks.add(TickPoint(t, i == n - 1));
    }
    final out = ticks.reversed.toList(); // 时间升序
    return (startRaw - n * beatSec, out);
  }

  /// 一次性铺（scheduleAt）count-in 的全部 tick——一小节 ≤16 拍，无前瞻
  /// 必要。零点由调用方（_beginCountIn）推迟到位，预备拍 at = _t0 +
  /// 谱面秒/rate 落在 [now, now + 一小节/rate)：首拍立即、拍距与音乐一致、
  /// 全在未来。音乐本身由 _pending 常规调度，count-in 只多打前面的拍。
  void _scheduleCountIn(double startRaw) {
    final (_, ticks) = _countInTicks(startRaw);
    if (ticks.isEmpty) return;
    _countInFromRaw = ticks.first.time;
    _countInUntilRaw = startRaw;
    for (final tp in ticks) {
      final src = tp.downbeat ? _tickDownSrc : _tickSrc;
      if (src == null) return; // 音源未就绪（理论不可达：play 已预载）
      _scheduleTick(src, tp.time);
    }
  }

  /// 打点入队（句柄记入 _tickVoices，关打点时即时切）。仅视觉模式不
  /// 出声——直接跳过。单次失败不抛。
  void _scheduleTick(AudioSource src, double rawTime) {
    if (!tickMode.hasTicks) return;
    try {
      final h = _sound.scheduleAt(src,
          atTime:
              _t0 + Duration(microseconds: (rawTime / _rate * 1e6).round()),
          duration: Duration.zero,
          volume: _volume);
      _voiceBase[h.hashCode] = 1.0;
      _tickVoices.add(h);
    } catch (_) {
      // tick 调度失败不影响音符播放
    }
  }

  /// 切掉已排入的打点（关打点即关即停）。
  void _stopTickVoices() {
    _stopVoices(_tickVoices);
    _tickVoices.clear();
  }

  /// 视觉打点反查（posTimer 每帧）：按**播放位置**（非调度序号——调度
  /// 是 2s 前瞻，直接用会领先声音 2 秒，复核实证）在打点时间轴上定位
  /// 当前拍。二分查找（timeline 有序，每帧 log n）。
  void _updateTickBeat() {
    if (!metronomeOn || _tickTimeline.isEmpty) {
      tickBeat.value = -1;
      return;
    }
    // 预备中（按未钳位的谱面位置判，A 点在曲首时同样成立）：全闪。
    if (_inCountIn()) {
      tickBeat.value = -2;
      return;
    }
    final rawPos = _positionSeconds();
    if (rawPos < _tickTimeline.first.time - 1e-9) {
      tickBeat.value = -1; // 尚未到第一个打点（AB 重锚回退段）
      return;
    }
    var lo = 0, hi = _tickTimeline.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (_tickTimeline[mid].time <= rawPos + 1e-9) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    tickBeat.value = _tickTimeline[lo].beatInBar;
  }

  /// 播放中切换打点模式（UI 即时生效）。三档之间的切换按"视觉是否
  /// 开 / 声音是否开"分别处理：
  /// - 视觉关→开：重建时间轴（关态不铺轨）；
  /// - 声音关→开：预载打点音源；
  /// - 声音开→关：已排入的打点（前瞻窗内 + 预备拍）即时切掉；
  /// - 视觉开→关：灯排熄灭。
  /// 视觉或声音由关变开时，打点指针都拉回当前位置：不出声的档位下指针
  /// 每帧快进到前瞻窗口沿，不拉回的话接下来的拍（最多一个窗口）不响。
  Future<void> setTickMode(TickMode mode) async {
    final was = tickMode;
    if (was == mode) return;
    tickMode = mode;
    if (!_playing || _lastIr == null) return;
    if (!was.hasVisual && mode.hasVisual) {
      _buildTicks(_lastIr!); // 视觉已开 → 正常铺轨
    }
    if ((!was.hasVisual && mode.hasVisual) ||
        (!was.hasTicks && mode.hasTicks)) {
      // 指针定位到当前位置之后的第一个打点（不重放已过的拍）；预备中
      // = 起播点之后（预备不补铺，音乐照常从起播点开始）。
      final rawPos = _inCountIn() ? _countInUntilRaw! : _positionSeconds();
      _tickPointer = 0;
      while (_tickPointer < _tickTimeline.length &&
          _tickTimeline[_tickPointer].time < rawPos - 1e-9) {
        _tickPointer++;
      }
    }
    if (mode.hasTicks && !_ticksLoaded) await _loadTickSources();
    if (was.hasTicks && !mode.hasTicks) _stopTickVoices();
    if (!mode.hasVisual) tickBeat.value = -1;
  }

  /// tick 音源预载（play 内、音符采样之后）：节拍器页同款合成 click。
  /// 仅视觉模式不需要音源。
  Future<void> _loadTickSources() async {
    if (_ticksLoaded) return;
    _tickDownSrc = null;
    _tickSrc = null;
    if (!tickMode.hasTicks) return;
    _tickDownSrc = await _sound.loadPcm(click(0));
    _tickSrc = await _sound.loadPcm(click(1));
    _ticksLoaded = _tickDownSrc != null && _tickSrc != null;
  }

  /// Dynamic 力度记号 → 发声音量系数（制谱基准 MIDI 力度带惯例）。无记号
  /// 维持原音量 1.0（GP 默认力度=f）；显示层已画行底力度字，此处是发声
  /// 映射。
  static double _dynamicVolume(String? mark) {
    switch (mark) {
      case 'pp':
        return 0.45;
      case 'p':
        return 0.55;
      case 'mp':
        return 0.68;
      case 'mf':
        return 0.85;
      case 'f':
        return 0.92;
      case 'ff':
        return 1.0;
      default:
        return 1.0;
    }
  }

  /// 琶音/扫弦依次发声（2026-11-02 三期待办，制谱基准 行为复刻）：不是
  /// 全部同响，而是按方向依次弹出对应琴弦。
  ///
  /// **方向口径（2026-12-07 定案）**：IR 的 arpeggio / brush 的 'up'|'down'
  /// = 六线谱上箭头的朝向 = 扫过琴弦的走向（高音弦在谱面上方）——'up' =
  /// 从低音弦（6）扫向高音弦（1），即口语里的"向下扫弦"；'down' 反之。
  /// 此前扫弦按动作名称理解（'down' → 6 弦先响），与显示口径相反，所有
  /// 曲谱的扫弦都被反向播放（Promise/Distance/Flower 的向下扫弦全是 4…1
  /// 弦先响）。琶音每弦错开 30ms、扫弦 15ms（事件轴原速秒；制谱基准
  /// 听感 20-40ms 量级）。Beat 级标注挂该拍全部音 → 同 absBeat 的事件为一群。
  void _staggerArpeggios() {
    const step = 0.03;
    const brushStep = 0.015; // 扫弦比琶音更快依次（制谱基准 听感惯例）
    var i = 0;
    while (i < _pending.length) {
      final e = _pending[i];
      if (e.arpeggio == null && e.brush == null) {
        i++;
        continue;
      }
      // 弦序（与 IR 的方向定义一致）：'up' = 箭头朝上 = 向下扫（文件
      // 里的 Down）→ 低音弦先响；'down' = 向上扫 → 高音弦先响。
      final lowToHigh = (e.arpeggio ?? e.brush) == 'up';
      final stepBeat = e.arpeggio != null ? step : brushStep;
      var j = i;
      while (j < _pending.length &&
          _pending[j].absBeat == e.absBeat &&
          (_pending[j].arpeggio != null || _pending[j].brush != null)) {
        j++;
      }
      final group = _pending.sublist(i, j)
        ..sort((a, b) => lowToHigh
            ? b.string.compareTo(a.string) // 6 弦先响 → string 降序
            : a.string.compareTo(b.string)); // 1 弦先响
      for (var k = 0; k < group.length; k++) {
        group[k].time += k * stepBeat;
      }
      i = j;
    }
  }

  /// 滑音接线（2026-11-01 技法音效）：slide 起音事件补终点速度——
  /// **播放序**（排序后的 _pending）中同弦下一个出音事件的 speed。
  /// 起音按起点音高起播（scale = 起点 speed），起播后 PitchShift 逐
  /// tick 从 1.0 ramp 到 终/起 比率，音高连续滑向终点（pitchShift 保
  /// 时长）。展开序下第二遍的滑音同样自然接线。
  void _attachSlideTargets() {
    for (var i = 0; i < _pending.length; i++) {
      final e = _pending[i];
      if (!e.slide) continue;
      for (var j = i + 1; j < _pending.length; j++) {
        if (_pending[j].string == e.string) {
          e.slideEndSpeed = _pending[j].speed;
          break;
        }
      }
    }
  }

  /// 50ms tick 一步。公开为可直测（Timer 周期在测试里难控）。
  @visibleForTesting
  void onTick() {
    if (!_playing || _paused) return;
    final pos = _positionSeconds();
    // AB 循环（2026-11-01 跟练）：越 B 点重锚回 A（A/B 均设才生效）。
    // 渐进提速在边界计数（每 3 遍 +5%）；回 A 的重锚内部会递归 onTick
    //（此刻 pos 仍 ≥ b 会再进本分支）——_inLoopBoundary 守卫防计数双计。
    final a = loopA, b = loopB;
    if (a != null && b != null && b > a && pos >= b && !_inLoopBoundary) {
      _inLoopBoundary = true;
      try {
        if (_progOn && _rate < 1.0 - 1e-9) {
          _progCount++;
          if (_progCount >= _progEvery) {
            _progCount = 0;
            final next = (_rate + _progStep).clamp(0.25, 1.0).toDouble();
            // 只换速率，不在这里重锚：下方回 A 会统一重锚（先按 B 点
            // 重锚会排入一批立刻被切的音）。
            _rate = next;
            onAutoRate?.call(next); // UI 提示「渐进提速至 x.xx」
            if (next >= 1.0 - 1e-9) _progOn = false; // 达原速自动停
          }
        } else {
          _progCount = 0; // 未开渐进 / 已到原速：计数不累计
        }
      } finally {
        _inLoopBoundary = false;
      }
      // 循环间预备拍（2026-12-01 用户需求，主流制谱软件同款）：回 A 前
      // 打一小节（与起播 count-in 同构，见 _beginCountIn：预备拍铺在
      // [now, now+一小节/rate)、音乐从 A 点紧随其后——A 点的音不会被排进
      // 预备区间，也不会把指针回卷到 A 之前）。设置页开关关 = 每次开始
      // 播放后只在第一次回到 A 时打（12-02 用户口径）；打点关闭则直接
      // 从 A 续播。
      final fullSec = _tickPerBar * _tickMusicBeatSeconds;
      final countIn = countInOnLoops || !_loopCountInDone;
      if (countIn && tickMode.hasVisual && fullSec > 0) {
        _loopCountInDone = true;
        _beginCountIn(a, fullSec);
      } else {
        _reanchor(a, keepPause: false);
      }
      return;
    }
    // 前瞻调度：窗口内事件全部钉到引擎时钟（谱面秒 → engine 时刻 =
    // _t0 + 谱面秒/rate）。窗口 = 未来 _horizonSeconds **真实秒**对应的
    // 谱面范围（预备中按未钳位的谱面位置算：音乐入窗才排）。
    final rawHorizon = _rawNow() + _horizonSeconds * _rate;
    // 打点并行调度（与音符同轴同窗口）：tick 无移调/时长语义，恒
    // duration zero + 满音量。metronomeOn 运行中被关掉 → 指针快进到
    // 窗口（不再响）；重新打开 → 指针已快进到当前，之后的拍继续响。
    if (!tickMode.hasTicks) {
      while (_tickPointer < _tickTimeline.length &&
          _tickTimeline[_tickPointer].time <= rawHorizon) {
        _tickPointer++;
      }
    } else {
      while (_tickPointer < _tickTimeline.length &&
          _tickTimeline[_tickPointer].time <= rawHorizon) {
        final tp = _tickTimeline[_tickPointer];
        _tickPointer++;
        // tickBeat（灯排）不在此更新——调度是 2s 前瞻，直接用会领先声
        // 音 2 秒（复核实证）；灯排由 posTimer 按**播放位置**反查（见
        // _updateTickBeat），与听觉同步。
        final src = tp.downbeat ? _tickDownSrc : _tickSrc;
        if (src == null) continue;
        _scheduleTick(src, tp.time);
      }
    }
    while (_pointer < _pending.length && _pending[_pointer].time <= rawHorizon) {
      final e = _pending[_pointer];
      _pointer++;
      final src = e.src;
      if (src == null) continue; // 理论不可达：play 已确保全部预载
      try {
        final h = _sound.scheduleAt(
          src,
          atTime: _t0 +
              Duration(microseconds: (e.time / _rate * 1e6).round()),
          // 声部播放速率 = 移调值（2026-12-14 规格 2.1 变速不变调）：
          // scale 只负责品位/跨采样重移调，与倍速彻底分开——旧实现乘
          // _rate，放慢时音高跟着降。倍速只缩放 atTime 与时长。
          scale: e.speed,
          // 普通音 duration=zero（完整自然衰减 2s）——制谱基准 RSE 同弦连拨
          // **叠振不断音**（2026-11-25 用户对照 制谱基准 实证：此前"新拨断
          // 旧振"打断把音截到同弦音距，哆啦A梦附点段 0.25 拍音距全吞、
          // m1-8 音距 0.5-0.75 拍听感"持续短不连贯"——撤打断，voice
          // 并发 128 承载）；fixedDur（staccato/grace/tremolo/trill 粒）
          // 保留技法短值；muted 保留闷音短截；muted + deadSlap（死音打板
          // 采样，V1.4 规格 3.2）自然播完不截短——震音/颤音粒仍按粒短值。
          duration: e.muted && !e.deadSlap
              ? Duration(milliseconds: (_mutedSeconds * 1000).round())
              : e.fixedDur
                  ? Duration(
                      microseconds: (e.noteSeconds / _rate * 1e6).round())
                  : Duration.zero,
          volume: e.volume * _volume,
        );
        _voices.add(h);
        _voiceBase[h.hashCode] = e.volume;
        if (h.isError) {
          debugPrint('[voice] 调度失败 s${e.string} '
              'time=${e.time.toStringAsFixed(3)}（voice 满或引擎异常）');
        }
        if (e.graceHarm) {
          // 泛音 grace 优雅收尾：起播 150ms 后 60ms 音量渐落（替代
          // duration 硬截停——"听到一点点就没了、直接截断的感觉"）。
          _volumeRamps.add(_VolumeRamp(
              handle: h,
              from: e.volume,
              to: 0.0,
              step: 0,
              steps: (0.06 * 1000 / 16).round(),
              startAt: _t0 +
                  Duration(
                      microseconds:
                          ((e.time + 0.15) / _rate * 1e6).round())));
        } else if (_rate > 1.1 &&
            !e.muted &&
            !e.fixedDur &&
            e.fade == null) {
          // 快放柔和收尾（2026-12-14 规格 2.1）：倍速 > 1.1 时自然余振
          // （采样全长）相对音符密度变长，密集段余振叠糊——duration 仍
          // 为 zero 不硬截停，改用音量 ramp 把听感尾长按倍率缩到
          // noteSeconds/rate 真实秒（余振在音乐时间里止于同弦下一音或
          // 2s 上限）：前半段满音量（音身不变），后半段线性淡到 0。
          // 慢速不处理：普通音 duration 恒 zero，完整自然衰减（<0.7x
          // 规格边界同样由它覆盖）。fade 技法音自带渐变、graceHarm 有
          // 专属延迟淡出，不叠加（一柄一 ramp）。
          final keep = e.noteSeconds / _rate; // 听感尾长（真实秒）
          _volumeRamps.add(_VolumeRamp(
              handle: h,
              from: e.volume,
              to: 0.0,
              step: 0,
              steps: (keep * 500 / 16).round().clamp(2, 128),
              startAt: _t0 +
                  Duration(
                      microseconds:
                          ((e.time / _rate + keep * 0.5) * 1e6).round())));
        }
        // 颤音 Trill 交替粒：固定移调（恒定 PitchShift，非 ramp）。
        // Trill 交替粒固定移调（basePitch）；其余声部恒 1.0 不移调。
        final basePitch = e.pitchFixed != null
            ? math.pow(2.0, e.pitchFixed! / 12).toDouble()
            : 1.0;
        if (basePitch != 1.0) {
          _sound.setPitchShift(src, h, basePitch);
        }
        // 揉弦：音高 ±0.4 半音三角波往复（~200ms 周期，制谱基准 木弦幅度
        // 小幅惯例），持续整个音。
        if (e.vibrato) {
          _slides.add(_SlideRamp(
              src: src,
              handle: h,
              from: math.pow(2.0, -0.4 / 12).toDouble(),
              to: math.pow(2.0, 0.4 / 12).toDouble(),
              step: 0,
              steps: 4,
              pingpong: true));
        }
        // 淡入/淡出：音量 ramp 铺满音符时值（in 0.3→v；out v→0.2）。
        if (e.fade != null) {
          _volumeRamps.add(_VolumeRamp(
              handle: h,
              from: e.fade == 'in' ? 0.3 : e.volume,
              to: e.fade == 'in' ? e.volume : 0.2,
              step: 0,
              steps: (e.noteSeconds / _rate * 1000 / 16)
                  .round()
                  .clamp(2, 20)));
        }
        // 滑音起音：注册 PitchShift ramp（终点速度接线过才 ramp）。
        if (e.pitchFrom != null && e.pitchTo != null) {
          // 弯音/摇把（2026-11-04 制谱基准 补完）：曲线铺满音符时值，
          // 50ms 步进线性推进（多点曲线 v1 以首尾两点近似——真实谱
          // 校准待遇）。半音 → PitchShift 频率比 2^(s/12)。
          final dur = (e.noteSeconds / _rate).clamp(0.1, 2.0);
          final steps = (dur * 1000 / 16).round().clamp(2, 20);
          _slides.add(_SlideRamp(
              src: src,
              handle: h,
              from: math.pow(2.0, e.pitchFrom! / 12).toDouble(),
              to: math.pow(2.0, e.pitchTo! / 12).toDouble(),
              step: 0,
              steps: steps));
        } else if (e.slide && e.slideEndSpeed != null) {
          final steps =
              ((e.noteSeconds / _rate).clamp(0.08, 0.45) * 1000 / 16)
                  .round()
                  .clamp(2, 9);
          _slides.add(_SlideRamp(
              src: src,
              handle: h,
              from: 1.0,
              to: e.slideEndSpeed! / e.speed,
              step: 0,
              steps: steps));
        }
      } catch (_) {
        // 单音调度失败不致命：跳过该音。
      }
    }
    if (pos >= durationSeconds) {
      // 曲终：状态清理；余振不切（自然衰减），下一轮 play/stop 统一收割。
      _playing = false;
      _paused = false;
      _sound.setDeviceKeepAlive(false); // 曲终：设备恢复空闲自停
      _timer?.cancel();
      _timer = null;
      _posTimer?.cancel();
      _posTimer = null;
      _clearCountIn();
      _tickVoices.clear(); // 曲终不再切声部，仅释放记账
      _voiceBase.clear();
      positionSeconds.value = 0;
      tickBeat.value = -1; // 灯排全灭（复核低11：曲终后最后一拍的灯常亮）
      onEnded?.call();
      return;
    }
    // 播放头（预备中停在起播点，见 _publishPosition）；到曲尾封顶。
    final shown = _publishPosition();
    if (shown > durationSeconds) positionSeconds.value = durationSeconds;
  }

  /// 定位（2026-11-01 走查：进度条拖动 + 点音起播）。三种态：
  /// - 播放中：切现场声部，时间轴零点重锚到 [s]，指针重排到 s 后首事件
  /// - 暂停中：同播放中重排（暂停点更新为 s，恢复即从 s 续）
  /// - 未播放：记住起点，play 后从该处起播
  @override
  Future<void> seekToSecond(double s) async {
    // 未播放（插针）：采样未 load 时 durationSeconds=0，clamp 会把
    // 插针吞成 0（2026-11-25 用户实测"插针后点播放从头"根因）——
    // 插针位置直接记，起播时由 pendingSeek 消费。
    final clamped = (_playing || _paused) && durationSeconds > 0
        ? s.clamp(0.0, durationSeconds).toDouble()
        : s.toDouble();
    if (!_playing) {
      _pendingSeek = clamped;
      return;
    }
    _reanchor(clamped, keepPause: _paused);
  }

  @override
  void pause() {
    if (!_playing || _paused) return;
    _pausedAt = positionSeconds.value;
    _killVoices();
    _timer?.cancel();
    _timer = null;
    _posTimer?.cancel();
    _posTimer = null;
    _paused = true;
    _sound.setDeviceKeepAlive(false); // 暂停：设备可空闲自停
  }

  @override
  void resume({bool fromLoopStart = false}) {
    if (!_playing || !_paused) return;
    // 从暂停点续播：零点搬到 now − 暂停点/rate（谱面秒暂停点此刻发声），
    // 指针回卷到暂停点重排被切掉的窗口内事件（音符与打点同款）。暂停
    // 发生在预备中时暂停点 = 音乐起播点（预备中播放头停在那里）→ 恢复
    // = 直接从音乐开始，不再补预备拍。
    _paused = false;
    _sound.setDeviceKeepAlive(true); // 恢复：设备随之重启并保持运行
    final a = loopA, b = loopB;
    if (fromLoopStart && a != null && b != null && b > a) {
      // 暂停期间设置/修改了 AB 两点：恢复 = 回到 A 点重新开始循环（打
      // 一小节预备拍，2026-12-03 用户确认）。直接按 A 重锚——先按暂停
      // 点重排再回 A，会排入一批立刻被切的音。
      _jumpToLoopStart();
    } else {
      _reanchor(_pausedAt, keepPause: false);
    }
    _startTimers();
  }

  @override
  Future<void> stop() async {
    _gen++;
    _timer?.cancel();
    _timer = null;
    _posTimer?.cancel();
    _posTimer = null;
    _playing = false;
    _paused = false;
    _sound.setDeviceKeepAlive(false); // 停止：设备恢复空闲自停
    _pending.clear();
    _pointer = 0;
    _pendingSeek = null; // 停止=回开头，清未生效的 seek 记忆
    _clearCountIn(); // 预备状态不跨轮残留
    positionSeconds.value = 0;
    tickBeat.value = -1; // 灯排全灭
    _killVoices();
  }

  /// 停掉一批句柄（native 立即生效，Future 仅回执）。已失效的跳过。
  void _stopVoices(Iterable<SoundHandle> voices) {
    for (final h in voices) {
      if (_sound.getIsValidVoiceHandle(h)) {
        unawaited(_sound.stop(h));
      }
    }
  }

  /// 停掉全部活动句柄（音符预调度 + 余振 + 打点）。
  void _killVoices() {
    _slides.clear(); // 滑音/揉弦 ramp 随声部全切
    _volumeRamps.clear(); // 淡入出 ramp 同切
    _stopVoices(_voices);
    _stopVoices(_tickVoices);
    _voices.clear();
    _tickVoices.clear();
    _voiceBase.clear();
  }

  /// 当前谱面秒（位置轴；播放头、AB 点、定位、曲终判定同口径）。
  /// 预备中（起播点之前）钳 0。
  double _positionSeconds() => math.max(0.0, _rawNow());
}

/// 解析期事件：src 在预载后回填；调度期按 time 升序走指针。
class _PendingEvent {
  _PendingEvent(
      {required this.time,
      required this.file,
      required this.speed,
      required this.muted,
      required this.noteSeconds,
      this.volume = 1,
      this.slide = false,
      this.graceHarm = false,
      required this.string,
      required this.absBeat,
      this.arpeggio,
      this.brush,
      this.vibrato = false,
      this.fade,
      this.fixedDur = false,
      required this.soundingMidi});
  double time; // 可变：琶音依次发声的错开偏移（事件轴原速秒）
  String file; // 可写（2026-11-23 预载兜底：单采样失败回退拨弦采样）
  double speed; // 可写（同上：回退时重算移调比）
  final bool muted;
  // 死音打板采样（2026-12-14 V1.4 规格 3.2）：预载时打板采样装载成功置
  // 位——调度按"自然播完不截短"处理；false = 退回闷音拨弦（0.3s 截短）。
  bool deadSlap = false;
  double noteSeconds; // 采样时长限制（音符时值+余振；tie 链延长可写）
  final double volume; // 力度（击勾弱击/闷音暗音色的力度层用）
  final bool slide; // 滑音起音（起播后 PitchShift ramp 向终点）
  // 装饰泛音（2026-11-25 LSA 用户实测"听到一点点就没了、直接截断的
  // 感觉"）：duration=zero 完整播放 + 延迟 fade out（150ms 起 60ms
  // 淡出）替代 duration 硬截停——soloud duration 到点无渐变。
  final bool graceHarm;
  double? slideEndSpeed; // 滑音终点的重移调 speed（_attachSlideTargets 回填）
  final int string;
  final double absBeat;
  final int soundingMidi; // 发声 MIDI（预载兜底重 resolve 用）
  final String? arpeggio; // 琶音方向（'up'|'down'，依次发声用）
  final String? brush; // 扫弦方向（'up'|'down'，各弦快速依次发声）
  final bool vibrato; // 揉弦（音高往复循环 ramp）
  final String? fade; // 'in'|'out'（音量渐变 ramp）
  // 弯音/摇把（2026-11-04 制谱基准 补完）：起止半音（null = 无）。
  // bend（音级曲线首尾）优先于 whammy（拍级 origin→destination）。
  double? pitchFrom;
  double? pitchTo;
  // 颤音 Trill 交替粒的固定移调（半音；恒定 PitchShift 非 ramp）。
  double? pitchFixed;
  // 短时值刻意音（2026-11-19 dsh 终审 P1-2）：staccato/grace/tremolo/
  // trill 的时长是技法语义（断音减半/装饰一闪/等长颗粒），余振自适应
  // 不得补齐覆盖（此前孤立 staccato 被拉到 1.2s 延音、颗粒末粒同理）。
  bool fixedDur;
  // 构造序号（2026-11-19 dsh 三轮 P1）：Dart List.sort 不保证稳定——
  // 装饰音与本体同 beat → time 精确相等，翻转后余振自适应的
  // nextSame 跳过本体（被补齐 1.2s 长鸣）+ slide 接线丢目标（dsh
  // 实测 680 对中 40 次翻转）。sort 比较器同 time 时按 seq（= add
  // 序，deco 先于本体）全序确定。
  int seq = 0;
  AudioSource? src;
}

/// 滑音 ramp：handle 的 PitchShift 从 from 到 to 分 steps 步推进。
class _SlideRamp {
  _SlideRamp(
      {required this.src,
      required this.handle,
      required this.from,
      required this.to,
      required this.step,
      required this.steps,
      this.pingpong = false});
  final AudioSource src;
  final SoundHandle handle;
  final double from;
  final double to;
  int step;
  final int steps;
  // true = 揉弦往复循环（from→to→from 三角波，音结束才清）。
  final bool pingpong;
}

/// 音量 ramp（FadeIn/FadeOut）：handle 音量 from→to 分 steps 步推进。
class _VolumeRamp {
  _VolumeRamp(
      {required this.handle,
      required this.from,
      required this.to,
      required this.step,
      required this.steps,
      this.startAt = Duration.zero});
  final SoundHandle handle;
  final double from;
  final double to;
  int step;
  final int steps;
  // 起始时刻（2026-11-25 泛音 grace 延迟淡出：起播后 150ms 才开始音量
  // 下坡——duration 硬截停实测"截断感"）。
  final Duration startAt;
}
