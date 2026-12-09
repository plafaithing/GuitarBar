/// 曲谱播放打点（2026-12-01 跟练）。
///
/// 打点完全派生自谱面结构（主流制谱软件同款）：
/// - **每小节打点拍数 = 音乐拍**（非四分拍）：4/4→4、3/4→3、6/8→2、
///   9/8→3、12/8→4、2/2→2——denominator ≥ 8 按"分子/3"归组（复合拍），
///   否则按分子；重音恒在小节第 1 拍。
/// - 时间轴与音符同源：反复展开序（expandMeasures）逐小节铺，拍位秒
///   换算含延长记号顺延（fermata 停顿中 tick 与音符一起等）。
/// - **变速跟随免费**：tick 时刻是原速秒（事件轴），播放器变速只重锚
///   不重排——rate 变了打点频率自动同步变化（跟练渐进提速）。
library;

import '../core/score/score_ir.dart';

/// 一个打点：[time] = 原速秒（事件轴，与音符事件同轴）；[downbeat] =
/// 小节首拍（重音，高音 tick）；[beatInBar] = 小节内拍位（0 基，视觉
/// 灯排按它点亮对应灯）。
class TickPoint {
  final double time;
  final bool downbeat;
  final int beatInBar;
  const TickPoint(this.time, this.downbeat, {this.beatInBar = 0});
}

/// 播放打点模式（2026-12-07 用户需求：原"开/关"改三选，同一个按钮
/// 循环切换，不新增控件）。
enum TickMode {
  /// 关：没有预备拍、没有灯排、没有打点声。
  off,

  /// 仅视觉：有预备拍节律（灯排闪烁指示）与灯排，但不出声。
  visual,

  /// 声音 + 视觉（默认，与 12-01 定稿的行为一致）。
  full;

  /// 循环到下一档：关 → 仅视觉 → 声音+视觉 → 关。
  TickMode get next => TickMode.values[(index + 1) % TickMode.values.length];

  /// 是否出打点声。
  bool get hasTicks => this == TickMode.full;

  /// 是否有视觉打点（灯排 + 预备拍闪烁）。
  bool get hasVisual => this != TickMode.off;

  /// 存进设置表的值（兼容 12-01 的旧开关：当时 '1' = 开、'0' = 关）。
  String get toStorage => switch (this) {
        TickMode.off => '0',
        TickMode.visual => 'visual',
        TickMode.full => '1',
      };

  /// 从设置表读回；缺省或坏值 = 声音+视觉。
  static TickMode fromStorage(String? v) => switch (v) {
        '0' => TickMode.off,
        'visual' => TickMode.visual,
        _ => TickMode.full,
      };
}

/// 每小节的音乐拍数（打点口径）。
///
/// 6/8 的四分拍数是 3（时间轴口径，measureQuarterBeats），但打点打 2 拍
/// （每拍 = 附点四分）——复合拍按"分子/3"归组，其余按分子。
int metronomeBeatsPerBar(String timeSignature) {
  final parts = timeSignature.split('/');
  final n = int.tryParse(parts[0]) ?? 4;
  final d = int.tryParse(parts.length > 1 ? parts[1] : '4') ?? 4;
  if (d >= 8) return (n / 3).round();
  return n;
}

/// 构建打点时间轴。
///
/// [order] = 反复展开序的小节下标；[starts] = 展开序各元素起始拍（四分
/// 拍，与播放器 _buildAxis 同源）；[beatsOfMeasures] = 各小节四分拍数
/// （小节级拍号）；[beatSeconds] = 四分拍长（60/tempo）；[fermatas] =
/// 各小节延长记号（beat: 小节内四分拍位，length: 顺延四分拍数）——
/// 打点与音符同规则顺延（停顿中 tick 与音符一起等）。
///
/// count-in（起播/循环间预备拍）不在此列：预备拍位于起播点**之前**、
/// 且每次起播点不同，由播放器在调度层单独计算（见 SamplePlayer）。
List<TickPoint> buildTickTimeline({
  required List<MeasureIr> measures,
  required String globalSignature,
  required List<int> order,
  required List<double> starts,
  required List<double> beatsOfMeasures,
  required double beatSeconds,
}) {
  final out = <TickPoint>[];
  for (var k = 0; k < order.length; k++) {
    final m = measures[order[k]];
    // null = 继承全曲拍号（MeasureIr.timeSignature 契约）——不可当 4/4。
    final sig = m.timeSignature ?? globalSignature;
    final perBar = metronomeBeatsPerBar(sig);
    // 小节时长（四分拍）与音乐拍的换算：一个音乐拍 = 小节四分拍数/拍数。
    final barQuarters = beatsOfMeasures[order[k]];
    if (barQuarters <= 0 || perBar <= 0) continue;
    // 小节内各拍的四分拍位（延长记号表按四分拍位记录）。
    final quarterPerMusicBeat = barQuarters / perBar;
    for (var b = 0; b < perBar; b++) {
      final quarterBeat = starts[k] + b * quarterPerMusicBeat;
      // 延长记号顺延（与 startSecondsForBeat 同规则：落在停顿位及其后
      // 的拍顺延 extra——逐段累加，tick 与音符同拍同秒）。
      var extra = 0.0;
      for (final fm in m.fermatas) {
        if (quarterBeat >= fm.beat - 1e-9) extra += fm.length;
      }
      out.add(TickPoint((quarterBeat + extra) * beatSeconds, b == 0,
          beatInBar: b));
    }
  }
  return out;
}
