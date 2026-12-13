import 'dart:math' as math;

import '../core/music/note.dart';
import 'pitch_detector.dart';

/// 调音器的三种状态。
enum TunerPhase {
  /// 没有可显示的音。
  idle,

  /// 正在实时检测。
  active,

  /// 声音断了，但还保留着最后一次的读数。
  hold,
}

/// 调音器某一刻的显示依据，由 [TunerTracker] 产出。
class TunerSnapshot {
  const TunerSnapshot._({
    required this.phase,
    required this.targetNote,
    required this.targetStringIndex,
    required this.targetCents,
    required this.deviationCents,
    required this.inTuneConfirmed,
    required this.justConfirmed,
  });

  static const idle = TunerSnapshot._(
    phase: TunerPhase.idle,
    targetNote: null,
    targetStringIndex: -1,
    targetCents: 0,
    deviationCents: 0,
    inTuneConfirmed: false,
    justConfirmed: false,
  );

  final TunerPhase phase;

  /// 当前显示的音；空闲时为 null。
  final Note? targetNote;

  /// 吉他模式下认定的弦（从 0 起，低音弦在前）；半音模式或空闲时为 -1。
  final int targetStringIndex;

  /// 指针的目标位置（音分，限制在 ±50 以内）。
  final double targetCents;

  /// 实际偏差（音分，整数，不限制范围）。
  final int deviationCents;

  /// 是否已确认调准（在到位窗口里稳住了足够长的时间）。
  final bool inTuneConfirmed;

  /// 这一帧是否刚刚进入确认状态（用来触发一次性的到位提示）。
  final bool justConfirmed;

  /// 按值比较：内容和上一份相同就相等。界面用它判断"有没有变化"，没有
  /// 变化就不刷新（麦克风在没有声音时每 43ms 送来一帧空的输入）。
  @override
  bool operator ==(Object other) =>
      other is TunerSnapshot &&
      other.phase == phase &&
      other.targetNote == targetNote &&
      other.targetStringIndex == targetStringIndex &&
      other.targetCents == targetCents &&
      other.deviationCents == deviationCents &&
      other.inTuneConfirmed == inTuneConfirmed &&
      other.justConfirmed == justConfirmed;

  @override
  int get hashCode => Object.hash(phase, targetNote, targetStringIndex, targetCents,
      deviationCents, inTuneConfirmed, justConfirmed);
}

/// 把一串带噪声的音高估计变成稳定的读数（纯 Dart，不依赖界面和硬件）。
///
/// 逐帧处理，按顺序做五件事：
/// 1. 起音瞬态：刚开始发声的头两帧偏高，不采用；
/// 2. 可信度与八度跳变：不可信的帧、孤立的八度泛音帧不采用；
/// 3. 5 帧中值 + 指数平均：抹平单帧抖动；
/// 4. 认弦滞后：换到另一个音要连续 3 帧一致，单帧泛音不会把显示带到
///    别的弦上；
/// 5. 断音保持：没有有效帧时读数原样保留 [holdMs]，之后才回到空闲。
class TunerTracker {
  TunerTracker({this.holdMs = 950, this.confirmMs = 240});

  /// 断音后读数保留多久（毫秒）。
  final int holdMs;

  /// 在到位窗口里连续稳住多久（毫秒）才确认调准。
  final int confirmMs;

  /// 可信度低于它的帧不采用。
  static const confidenceGate = 0.78;

  /// 中值窗口的帧数。
  static const _windowSize = 5;

  /// 起音时丢弃的帧数（约 85ms）。
  static const _attackFrames = 2;

  /// 有效帧中断超过它（毫秒）之后的发声算重新起音。
  static const _onsetGapMs = 400;

  /// 换音要连续多少帧一致。
  static const _lockFrames = 3;

  /// 到位窗口：偏差不超过它（音分）算在窗口里；确认之后要偏出 7 音分
  /// 才退出（滞回，避免在临界值上来回闪）。
  static const inTuneCents = 5.0;
  static const _inTuneExitCents = 7.0;

  /// 同一个音上偏差跳变超过它（音分）时清空平滑历史，让读数立刻跟上。
  static const _resetJumpCents = 150.0;

  /// 与当前频率相差整八度（上下各留这么大的容差，音分）的帧算八度跳变。
  static const _octaveToleranceCents = 80.0;

  /// 手动锁弦时，只认目标弦上下这么多个音分以内的声音。
  static const _lockedRangeCents = 400.0;

  TunerPhase _phase = TunerPhase.idle;
  Note? _note;
  int _stringIndex = -1;
  double _emaCents = 0;
  final List<double> _window = [];
  double? _filteredFreq;
  int _lastValidMs = 0;
  bool _onset = false;
  int _attackSkipped = 0;
  int _octaveStreak = 0;
  int _candidateMidi = -1;
  int _candidateString = -1;
  int _candidateStreak = 0;
  int? _inWindowSince;
  bool _confirmed = false;
  bool _justConfirmed = false;

  /// 回到空闲（换调弦、换模式、关麦克风时调用）。
  void reset() {
    _phase = TunerPhase.idle;
    _note = null;
    _stringIndex = -1;
    _emaCents = 0;
    _window.clear();
    _filteredFreq = null;
    _onset = false;
    _attackSkipped = 0;
    _octaveStreak = 0;
    _candidateStreak = 0;
    _inWindowSince = null;
    _confirmed = false;
  }

  /// 处理一帧。[raw] 是这一帧的音高估计（null = 没有声音）。[strings] 是
  /// 吉他模式各弦的音（从低到高）；[lockedString] 非空时是手动锁定的弦。
  TunerSnapshot feed(PitchEstimate? raw,
      {required int nowMs,
      required List<Note> strings,
      required double a4,
      required bool isChromatic,
      int? lockedString}) {
    _justConfirmed = false;
    if (raw == null || raw.confidence < confidenceGate) {
      _onNoSignal(nowMs);
      return _snapshot();
    }

    // 1. 起音瞬态：刚开始发声（空闲之后，或中断超过 400ms 之后）的头两帧
    //    不采用，但算作"有声音"。
    if (_phase == TunerPhase.idle || nowMs - _lastValidMs > _onsetGapMs) {
      // 重新起音：到位确认要重新稳住，不能把中断前在范围内的那段时间
      // 接着算。
      if (!_onset) _inWindowSince = null;
      _onset = true;
    }
    if (_onset) {
      if (_attackSkipped < _attackFrames) {
        _attackSkipped++;
        _lastValidMs = nowMs;
        return _snapshot();
      }
      _onset = false;
      _attackSkipped = 0;
    }

    // 2. 八度跳变：与当前频率相差整数个八度的孤立帧（1–2 帧）不采用。
    //    高八度、两个八度的泛音都算。
    final current = _filteredFreq;
    if (_phase == TunerPhase.active && current != null && _isOctaveJump(raw.freq, current)) {
      if (_octaveStreak < 2) {
        _octaveStreak++;
        _lastValidMs = nowMs;
        return _snapshot();
      }
    }
    _octaveStreak = 0;

    // 这一帧相对哪个音来量偏差。
    Note note;
    int stringIndex;
    double cents;
    if (lockedString != null && !isChromatic && lockedString < strings.length) {
      note = strings[lockedString];
      stringIndex = lockedString;
      cents = _centsOf(raw.freq, note.frequency(a4));
      if (cents.abs() > _lockedRangeCents) {
        _onNoSignal(nowMs); // 弹的不是目标弦附近的音
        return _snapshot();
      }
    } else if (isChromatic) {
      note = Note((69 + 12 * math.log(raw.freq / a4) / math.ln2).round());
      stringIndex = -1;
      cents = _centsOf(raw.freq, note.frequency(a4));
    } else {
      stringIndex = _nearestString(raw.freq, strings, a4);
      if (stringIndex < 0) {
        _onNoSignal(nowMs);
        return _snapshot();
      }
      note = strings[stringIndex];
      cents = _centsOf(raw.freq, note.frequency(a4));
    }

    // 4. 认弦滞后：已经显示着一个音时，换到别的音要连续 3 帧一致。
    final changed = _note == null || note.midi != _note!.midi || stringIndex != _stringIndex;
    if (changed && _phase != TunerPhase.idle) {
      if (note.midi == _candidateMidi && stringIndex == _candidateString) {
        _candidateStreak++;
      } else {
        _candidateMidi = note.midi;
        _candidateString = stringIndex;
        _candidateStreak = 1;
      }
      if (_candidateStreak < _lockFrames) {
        _lastValidMs = nowMs; // 有声音，只是还不肯换弦
        return _snapshot();
      }
    }
    _candidateStreak = 0;

    _lastValidMs = nowMs;
    _phase = TunerPhase.active;
    _note = note;
    _stringIndex = stringIndex;
    // 换了音，或同一个音上偏差猛地跳变：旧的平滑历史不再参考，读数直接
    // 从这一帧起步。只是断音一下再回来的，读数从保留值平滑过渡过去。
    final restart = changed || (cents - _emaCents).abs() > _resetJumpCents;
    if (restart) _window.clear();
    if (changed) {
      // 换了音：到位确认从头算起。只是断音一下再回来则不打断确认计时。
      _inWindowSince = null;
      _confirmed = false;
    }

    // 3. 5 帧中值，再对音分做指数平均。
    _window.add(raw.freq);
    if (_window.length > _windowSize) _window.removeAt(0);
    final sorted = [..._window]..sort();
    final median = sorted[sorted.length ~/ 2];
    _filteredFreq = median;
    final medianCents = _centsOf(median, note.frequency(a4));
    // 常规权重 0.30；已在准音状态且这一帧的偏差仍在窗口里时降到 0.20，
    // 调准后指针更稳（滤掉余振毛刺）。
    final alpha = _confirmed && medianCents.abs() < inTuneCents ? 0.20 : 0.30;
    _emaCents = restart ? medianCents : _emaCents * (1 - alpha) + medianCents * alpha;

    // 到位确认：在窗口里稳住 confirmMs 才算数；确认后偏出 7 音分才退出。
    final abs = _emaCents.abs();
    if (!_confirmed) {
      if (abs <= inTuneCents) {
        _inWindowSince ??= nowMs;
        if (nowMs - _inWindowSince! >= confirmMs) {
          _confirmed = true;
          _justConfirmed = true;
        }
      } else {
        _inWindowSince = null;
      }
    } else if (abs > _inTuneExitCents) {
      _confirmed = false;
      _inWindowSince = null;
    }
    return _snapshot();
  }

  /// 这一帧没有可用的声音。
  void _onNoSignal(int nowMs) {
    if (_phase == TunerPhase.active) {
      _phase = TunerPhase.hold;
      // 断音期间音高可能已经变了：回来后不拿断音前的样本取中值，换音
      // 的计数（要求连续几帧）也从零开始。
      _window.clear();
      _candidateStreak = 0;
      _octaveStreak = 0;
    } else if (_phase == TunerPhase.hold && nowMs - _lastValidMs > holdMs) {
      reset();
    }
  }

  TunerSnapshot _snapshot() => TunerSnapshot._(
        phase: _phase,
        targetNote: _note,
        targetStringIndex: _stringIndex,
        targetCents: _emaCents.clamp(-50.0, 50.0),
        deviationCents: _emaCents.round(),
        inTuneConfirmed: _confirmed,
        justConfirmed: _justConfirmed,
      );

  static double _centsOf(double freq, double reference) =>
      1200 * math.log(freq / reference) / math.ln2;

  /// 与当前频率相差整数个八度（上下各留 [_octaveToleranceCents] 音分的
  /// 容差）。
  static bool _isOctaveJump(double freq, double reference) {
    final c = _centsOf(freq, reference);
    final octaves = (c / 1200).round();
    return octaves != 0 && (c - octaves * 1200).abs() <= _octaveToleranceCents;
  }

  /// 离 [freq] 最近的弦；没有弦时返回 -1。
  static int _nearestString(double freq, List<Note> strings, double a4) {
    var best = -1;
    var bestAbs = double.infinity;
    for (var i = 0; i < strings.length; i++) {
      final abs = _centsOf(freq, strings[i].frequency(a4)).abs();
      if (abs < bestAbs) {
        bestAbs = abs;
        best = i;
      }
    }
    return best;
  }
}
