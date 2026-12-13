// 调音器状态滤波器（TunerTracker）：设计文档的 TT-01 至 TT-08，外加半音
// 模式、手动锁弦和 reset。输入按每帧 43ms 回放。
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/audio/pitch_detector.dart';
import 'package:guitarbar/audio/tuner_tracker.dart';
import 'package:guitarbar/core/music/note.dart';

const _stepMs = 43;

final _standard = [for (final s in ['E2', 'A2', 'D3', 'G3', 'B3', 'E4']) Note.parse(s)];

/// 「音名 + 偏差音分」换算成一帧音高估计。
PitchEstimate _est(Note note, double cents, {double confidence = 0.9}) =>
    PitchEstimate(
        freq: note.frequency(440) * math.pow(2, cents / 1200).toDouble(),
        confidence: confidence);

/// 回放装置：每喂一帧时钟前进 43ms，并记下最后一次的输出。
class _Rig {
  int now = 0;
  final tracker = TunerTracker();
  TunerSnapshot last = TunerSnapshot.idle;

  TunerSnapshot feed(PitchEstimate? e,
      {bool isChromatic = false, int? lockedString, List<Note>? strings}) {
    now += _stepMs;
    last = tracker.feed(e,
        nowMs: now,
        strings: strings ?? _standard,
        a4: 440,
        isChromatic: isChromatic,
        lockedString: lockedString);
    return last;
  }

  /// 连续喂 [frames] 帧没有声音。
  TunerSnapshot silence([int frames = 1]) {
    for (var i = 0; i < frames; i++) {
      feed(null);
    }
    return last;
  }

  /// 喂到稳定显示 [note]（含起音被丢弃的头两帧）。
  TunerSnapshot settle(Note note, double cents, {int frames = 6}) {
    for (var i = 0; i < frames; i++) {
      feed(_est(note, cents));
    }
    return last;
  }
}

void main() {
  final e2 = Note.parse('E2');
  final a2 = Note.parse('A2');
  final d3 = Note.parse('D3');
  final g3 = Note.parse('G3');
  final b3 = Note.parse('B3');

  test('TT-01 起音瞬态：起音偏高的头两帧不采用', () {
    final r = _Rig();
    r.feed(_est(e2, 25));
    expect(r.last.phase, TunerPhase.idle, reason: '起音第一帧不显示');
    r.feed(_est(e2, 25));
    expect(r.last.phase, TunerPhase.idle, reason: '起音第二帧也不显示');
    for (var i = 0; i < 4; i++) {
      r.feed(_est(e2, 0));
    }
    expect(r.last.phase, TunerPhase.active);
    expect(r.last.targetNote, e2);
    expect(r.last.targetCents, closeTo(0, 1.0),
        reason: '读数里不应混入起音时偏高的 25 音分');
  });

  test('TT-02 单帧毛刺与八度跳变：插入一帧高八度或别的音，显示不动', () {
    final r = _Rig();
    r.settle(a2, 0);
    // 高八度 A3。
    r.feed(_est(Note.parse('A3'), 0));
    expect(r.last.targetNote, a2);
    expect(r.last.targetCents.abs(), lessThan(2));
    r.feed(_est(a2, 0));
    // 140Hz 左右的杂波：离 D3 最近。
    r.feed(_est(d3, -82));
    expect(r.last.targetNote, a2);
    expect(r.last.targetCents.abs(), lessThan(2));
    r.feed(_est(a2, 0));
    expect(r.last.targetNote, a2);
    expect(r.last.targetStringIndex, 1);
  });

  test('TT-03 自动认弦滞后：1–2 帧别的音不换弦，连续 3 帧才换', () {
    final r = _Rig();
    r.settle(a2, 0);
    r.feed(_est(g3, 0));
    r.feed(_est(g3, 0));
    expect(r.last.targetNote, a2, reason: '两帧泛音不换弦');
    r.feed(_est(a2, 0));
    expect(r.last.targetNote, a2);

    r.feed(_est(d3, 0));
    r.feed(_est(d3, 0));
    expect(r.last.targetNote, a2, reason: '连续两帧 D3 仍不换');
    r.feed(_est(d3, 0));
    expect(r.last.targetNote, d3, reason: '连续三帧 D3 才换弦');
    expect(r.last.targetStringIndex, 2, reason: 'D3 是第 3 弦');
    r.feed(_est(d3, 0));
    expect(r.last.targetNote, d3);
  });

  test('TT-04 断音保持：没有声音的 600ms 里读数原样保留，不归零', () {
    final r = _Rig();
    r.settle(e2, -22);
    r.silence(600 ~/ _stepMs);
    expect(r.last.phase, TunerPhase.hold);
    expect(r.last.targetNote, e2);
    expect(r.last.targetCents, closeTo(-22, 1.5));
    expect(r.last.targetCents, isNot(0), reason: '断音时绝不能把读数清成 0');
  });

  test('TT-05 保持超时：超过 950ms 才回到空闲', () {
    final r = _Rig();
    r.settle(e2, -22);
    r.silence(950 ~/ _stepMs);
    expect(r.last.phase, TunerPhase.hold, reason: '950ms 以内仍然保持');
    r.silence((1050 ~/ _stepMs) - (950 ~/ _stepMs));
    expect(r.last.phase, TunerPhase.idle);
    expect(r.last.targetNote, isNull);
    expect(r.last.targetCents, 0);
  });

  test('TT-06 保持期间再弹：立刻接回检测，读数从保留值平滑移过去', () {
    final r = _Rig();
    r.settle(e2, -22);
    // 断音约 350ms（再喂下一帧时距上次有效帧 387ms，还不到重新起音的
    // 400ms 界限）。
    r.silence(350 ~/ _stepMs);
    expect(r.last.phase, TunerPhase.hold);
    r.feed(_est(e2, -5));
    expect(r.last.phase, TunerPhase.active);
    expect(r.last.targetCents, inInclusiveRange(-22, -5));
    expect(r.last.targetCents, isNot(-5.0), reason: '是平滑逼近，不是一步跳到');
    // 平滑权重降到 0.30 后收敛变慢：多喂几帧再验证到位。
    for (var i = 0; i < 10; i++) {
      r.feed(_est(e2, -5));
    }
    expect(r.last.targetCents, closeTo(-5, 0.5));
  });

  test('保持期间中断超过 400ms 再弹：按重新起音处理，头两帧不采用', () {
    final r = _Rig();
    r.settle(e2, -22);
    r.silence(450 ~/ _stepMs);
    expect(r.last.phase, TunerPhase.hold);
    r.feed(_est(e2, 30));
    expect(r.last.phase, TunerPhase.hold, reason: '重新起音的第一帧：读数仍是保留值');
    expect(r.last.targetCents, closeTo(-22, 1.5));
    r.feed(_est(e2, 30));
    expect(r.last.phase, TunerPhase.hold, reason: '第二帧同样不采用');
    r.feed(_est(e2, -5));
    expect(r.last.phase, TunerPhase.active);
  });

  test('TT-07 到位确认：在窗口里稳住 240ms 才确认，确认后偏出 7 音分才退出', () {
    final r = _Rig();
    r.feed(_est(e2, 2));
    r.feed(_est(e2, 2)); // 起音两帧被丢弃
    for (var i = 0; i < 5; i++) {
      r.feed(_est(e2, 2));
    }
    // 已连续 5 个有效帧（172ms）：还不到 240ms。
    expect(r.last.inTuneConfirmed, isFalse, reason: '稳住不足 240ms 不确认');
    r.feed(_est(e2, 2)); // 第 6 个有效帧：215ms
    expect(r.last.inTuneConfirmed, isFalse, reason: '第 6 帧时才 215ms');
    r.feed(_est(e2, 2)); // 第 7 个有效帧：258ms
    expect(r.last.inTuneConfirmed, isTrue);
    expect(r.last.justConfirmed, isTrue, reason: '只在进入确认的那一帧为真');
    r.feed(_est(e2, 2));
    expect(r.last.inTuneConfirmed, isTrue);
    expect(r.last.justConfirmed, isFalse);
    // 偏到 +6 音分：还在 7 的滞回范围内，不闪退。
    r.feed(_est(e2, 6));
    expect(r.last.inTuneConfirmed, isTrue);
    // 偏出 7 音分才退出。
    for (var i = 0; i < 6; i++) {
      r.feed(_est(e2, 12));
    }
    expect(r.last.inTuneConfirmed, isFalse);
  });

  test('窗口放宽：偏差 4.5 音分也能进入到位确认', () {
    final r = _Rig();
    for (var i = 0; i < 9; i++) {
      r.feed(_est(e2, 4.5));
    }
    expect(r.last.inTuneConfirmed, isTrue, reason: '到位窗口 5 音分：4.5 在窗口里');
  });

  test('滞回放宽：确认后偏到 6.5 音分不退出到位状态', () {
    final r = _Rig();
    r.settle(e2, 0, frames: 9); // 7 个有效帧（258ms），确认到位
    expect(r.last.inTuneConfirmed, isTrue);
    for (var i = 0; i < 8; i++) {
      r.feed(_est(e2, 6.5));
    }
    expect(r.last.inTuneConfirmed, isTrue, reason: '确认后偏出 7 音分才退出');
  });

  test('到位计时不能跨过中断：断音超过 400ms 再弹要重新稳住 240ms', () {
    final r = _Rig();
    r.settle(e2, 1, frames: 5); // 3 个有效帧（129ms），已在到位窗口里
    expect(r.last.inTuneConfirmed, isFalse);
    r.silence(450 ~/ _stepMs);
    expect(r.last.phase, TunerPhase.hold);
    for (var i = 0; i < 3; i++) {
      r.feed(_est(e2, 1)); // 头两帧是重新起音，不采用
    }
    expect(r.last.phase, TunerPhase.active);
    expect(r.last.inTuneConfirmed, isFalse,
        reason: '中断前在窗口里的时间不算，要重新稳住');
  });

  test('高两个八度的孤立泛音帧同样不采用', () {
    final r = _Rig();
    r.settle(a2, 0);
    for (var i = 0; i < 3; i++) {
      r.feed(_est(Note.parse('A4'), 0));
    }
    expect(r.last.targetNote, a2, reason: '两帧以内的泛音不参与换弦计数');
    expect(r.last.targetStringIndex, 1);
  });

  test('断音打断换弦的计数：回来后要重新连续 3 帧', () {
    final r = _Rig();
    r.settle(a2, 0);
    r.feed(_est(d3, 0));
    r.feed(_est(d3, 0));
    r.silence();
    r.feed(_est(d3, 0));
    expect(r.last.targetNote, a2, reason: '断音前的那两帧不算');
    r.feed(_est(d3, 0));
    r.feed(_est(d3, 0));
    expect(r.last.targetNote, d3);
  });

  test('TT-08 换弦：清空旧弦的平滑历史，读数立刻跟上新弦', () {
    final r = _Rig();
    r.settle(e2, -15);
    expect(r.last.targetCents, closeTo(-15, 1));
    for (var i = 0; i < 2; i++) {
      r.feed(_est(b3, 10));
    }
    expect(r.last.targetNote, e2, reason: '换弦同样要连续 3 帧');
    r.feed(_est(b3, 10));
    expect(r.last.targetNote, b3);
    expect(r.last.targetStringIndex, 4);
    expect(r.last.targetCents, closeTo(10, 1.0),
        reason: '不被旧弦的 -15 音分拖慢');
  });

  test('同一个音上偏差猛地跳变：超过 150 音分才清空平滑历史', () {
    final r = _Rig();
    r.settle(e2, -15);
    // 只跳 55 音分：属于正常波动，中值窗口把它抹掉。
    r.feed(_est(e2, 40));
    expect(r.last.targetCents, closeTo(-15, 2));
    // 跳 185 音分：立刻跟上，读数限制在 ±50，文字用不限幅的偏差。
    r.feed(_est(e2, -200));
    expect(r.last.targetCents, closeTo(-50, 1.0));
    expect(r.last.deviationCents, -200);
  });

  test('可信度不够的帧当作没有声音', () {
    final r = _Rig();
    r.settle(e2, -10);
    r.feed(_est(e2, -10, confidence: 0.5));
    expect(r.last.phase, TunerPhase.hold);
    expect(r.last.targetCents, closeTo(-10, 1));
  });

  test('半音模式：显示离频率最近的音，不认定弦', () {
    final r = _Rig();
    // 233 Hz 附近：A#3。
    final note = Note.parse('A#3');
    for (var i = 0; i < 3; i++) {
      r.feed(PitchEstimate(freq: note.frequency(440) * 1.005, confidence: 0.9),
          isChromatic: true);
    }
    expect(r.last.targetNote, note);
    expect(r.last.targetStringIndex, -1);
    expect(r.last.targetCents, closeTo(8.6, 1.0));
  });

  test('手动锁弦：只认目标弦附近的音，偏差按目标弦计算', () {
    final r = _Rig();
    for (var i = 0; i < 4; i++) {
      r.feed(_est(e2, -30), lockedString: 0);
    }
    expect(r.last.targetNote, e2);
    expect(r.last.targetStringIndex, 0);
    expect(r.last.targetCents, closeTo(-30, 1));
    // 弹的是 4 弦（D3）：不在 6 弦上下 4 个半音以内，不采用。
    r.feed(_est(d3, 0), lockedString: 0);
    expect(r.last.phase, TunerPhase.hold);
    expect(r.last.targetNote, e2);
    // 弹的是 5 弦（A2）：同样不在范围内。
    r.feed(_est(a2, 0), lockedString: 0);
    expect(r.last.phase, TunerPhase.hold);
  });

  test('reset：回到空闲', () {
    final r = _Rig();
    r.settle(e2, -10);
    r.tracker.reset();
    final s = r.tracker.feed(null,
        nowMs: r.now, strings: _standard, a4: 440, isChromatic: false);
    expect(s.phase, TunerPhase.idle);
    expect(s.targetNote, isNull);
    expect(s.targetCents, 0);
  });
}
