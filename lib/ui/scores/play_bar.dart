import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/material.dart';

import '../theme.dart';

/// 播放控制条（v1：播放/暂停/停止 + 进度；变速/AB/多轨为 M5）。
/// 进度条可拖动定位（2026-11-01 走查）：拖动中只更新视觉（_dragValue），
/// 松手才 seek——避免拖动过程连续触发现场声部切换的爆音。
class PlayBar extends StatefulWidget {
  const PlayBar(
      {super.key,
      required this.playing,
      required this.paused,
      required this.positionSeconds,
      required this.durationSeconds,
      required this.onToggle,
      required this.onStop,
      required this.onSeek,
      required this.rate,
      required this.onRateChanged,
      this.loopA,
      this.loopB,
      required this.onLoopA,
      required this.onLoopB,
      this.progressiveOn,
      this.onToggleProgressive,
      this.busy = false,
      this.metronomeOn = false,
      this.onToggleMetronome,
      this.tickBeat,
      this.tickPerBar});
  final bool playing;

  /// 暂停中（playing 仍为真）：主按钮显示 play（恢复语义）。
  final bool paused;
  final double positionSeconds;
  final double durationSeconds;

  /// 播放/暂停切换（主按钮）。
  final VoidCallback onToggle;

  /// 停止（小按钮）：归零回开头（暂停≠归零）；暂停态也可停。
  final VoidCallback onStop;

  /// 拖动定位（松手回调，参数为目标秒；未播放时调用方负责起播）。
  final void Function(double seconds) onSeek;

  /// 速度倍率与回调（2026-11-01 跟练：变速播放）。
  final double rate;
  final void Function(double rate) onRateChanged;

  /// AB 循环：A=当前位打起点、B=当前位打终点；再点同钮清除。
  final double? loopA;
  final double? loopB;

  /// 渐进提速开关（2026-11-23）：AB 已设才可用；开启后每 3 遍 +5%
  /// 直到原速自动停（播放器内部逻辑）。null = 不显示（无播放器能力）。
  final bool? progressiveOn;
  final VoidCallback? onToggleProgressive;
  final VoidCallback onLoopA;
  final VoidCallback onLoopB;

  /// 渲染/加载忙碌（真实谱 0.3-1s，Task 15 备案）：按钮换 16×16 spinner
  /// 并禁点（onPressed: null），视觉与交互一致。
  final bool busy;

  /// 播放打点（2026-12-01 跟练）：开关状态与回调。开关是"下次播放的
  /// 偏好"，未播放时也显示（12-02 用户实测：未播放时开关消失不合理）。
  final bool metronomeOn;
  final VoidCallback? onToggleMetronome;

  /// 视觉打点（形态 A·灯排）：当前拍在小节内的位（0 基；-1 无；-2 =
  /// count-in 预备中全闪）与每小节拍数。null = 不显示灯排。
  final ValueNotifier<int>? tickBeat;
  final ValueNotifier<int>? tickPerBar;

  @override
  State<PlayBar> createState() => _PlayBarState();
}

class _PlayBarState extends State<PlayBar> {
  /// 拖动中的临时值（0-1 比例）：非空时进度条显示它而非实时 position，
  /// 50ms tick 的回拉被压制；松手 seek 后清空回归实时。
  double? _dragRatio;

  /// 速度下拉（2026-11-10 用户需求：**播放中实时变速**——0.25-2.0 八档
  /// 精调；KS 降级路径在 detail page 里重渲染接续）。
  ///
  /// 渐进提速开启期间（2026-12-02 用户需求）：速度由渐进接管（逐档自动
  /// 上升），下拉**置灰、不可选**，直到渐进关闭。此时显示**实际**速度
  /// ——渐进档位（如 0.85x）不在固定八档里，下拉只能显示 1.0x，会误导。
  ///
  /// 当前速度不在固定八档里时（如渐进提速中途关闭后停在 0.8x）：把它
  /// 作为一项加进下拉，显示**实际**速度——此前回落显示 1.0x，与实际
  /// 播放速度不符（2026-12-03 用户实测）。选了别的档位后这一项即消失。
  Widget _speedDropdown(
      BuildContext context, PlayBar w, GuitarBarPalette p) {
    const rates = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];
    var options = rates;
    if (!rates.contains(w.rate)) {
      options = [...rates, w.rate]..sort();
    }
    final muted = p.muted.withValues(alpha: 0.5);
    if (w.progressiveOn ?? false) {
      // 与下拉态同构（同字号文字 + 同尺寸箭头），宽度随速度文字而定。
      return Row(mainAxisSize: MainAxisSize.min, children: [
        Text('${w.rate.toStringAsFixed(2)}x',
            style: TextStyle(fontSize: 12, color: muted)),
        Icon(Icons.arrow_drop_down, color: muted),
      ]);
    }
    return DropdownButton<double>(
      value: w.rate,
      underline: const SizedBox.shrink(),
      isDense: true,
      dropdownColor: p.panel,
      borderRadius: BorderRadius.circular(10),
      items: [
        for (final r in options)
          DropdownMenuItem(
              value: r,
              child: Text(rates.contains(r) ? '${r}x' : '${r.toStringAsFixed(2)}x',
                  style: TextStyle(
                      fontSize: 12,
                      color: r == w.rate ? p.dataHue : p.muted))),
      ],
      // 播放中可选（实时变速——sample_player 在线重锚；不再禁用）。
      onChanged: (v) => w.onRateChanged(v!),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final w = widget;
    final liveRatio = w.durationSeconds == 0
        ? 0.0
        : (w.positionSeconds / w.durationSeconds).clamp(0.0, 1.0);
    // 固定一行高（2026-10-31 走查修复：bottomSheet 槽的宽松约束下
    // Container 会被拉满可用高度盖住谱面——Scaffold 实测三形态复现；
    // IconButton 48 + padding 16 = 64）。
    return SizedBox(
      height: 72,
      child: Container(
        decoration: BoxDecoration(
          // 底板（2026-12-02 用户实测调整）：打点灯排加入后播放条元素变
          // 多，全透明（2026-11-12 定案）让控件与谱面混在一起看不清——
          // 恢复半透明 panel 底（85%），与曲谱可分辨、又不至于全实。
          // 历史备案：11-12 去底板是因 bottomSheet 的 Material 包裹画出
          // 色块（主源在 detail page，已去除）；本卡自身加半透明不复现。
          color: p.panel.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(12),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(children: [
          IconButton(
              onPressed: w.busy ? null : w.onToggle,
              icon: w.busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(w.playing && !w.paused ? Icons.pause : Icons.play_arrow,
                      color: p.ink)),
          // 小停止按钮：未播放无可停，禁点。
          IconButton(
              iconSize: 20,
              onPressed: (!w.playing || w.busy) ? null : w.onStop,
              icon: Icon(Icons.stop, color: p.ink)),
          Expanded(
            child: Slider(
              value: _dragRatio ?? liveRatio,
              onChanged: w.busy || w.durationSeconds == 0
                  ? null
                  : (v) => setState(() => _dragRatio = v),
              onChangeEnd: (v) {
                w.onSeek(v * w.durationSeconds);
                setState(() => _dragRatio = null);
              },
              activeColor: p.dataHue,
            ),
          ),
          // 速度（2026-11-01 跟练三件套）：变速播放，慢练主用。
          _speedDropdown(context, w, p),
          // AB 循环：A 打起点、B 打终点，两钮同亮 = 循环中；点亮的再点清除。
          IconButton(
              tooltip: 'A 点（循环起点）',
              visualDensity: VisualDensity.compact,
              onPressed: w.onLoopA,
              icon: Text('A',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: w.loopA != null ? p.dataHue : p.muted))),
          IconButton(
              tooltip: 'B 点（循环终点）',
              visualDensity: VisualDensity.compact,
              onPressed: w.onLoopB,
              icon: Text('B',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: w.loopB != null ? p.dataHue : p.muted))),
          // 渐进提速（2026-11-23 跟练）：AB 已设才可开启——开启时自动降
          // 0.75 起步、每 3 遍 +5% 到原速自动停；**开启中图标位显示当
          // 前速度数字**（实时变化可见——用户实测"没感觉"的修正）。
          // 渐进开着时按钮必须保持可点：AB 被清除后若按钮变灰，渐进关
          // 不掉、倍速下拉又被它锁住（12-03 用户实测）。
          if (w.progressiveOn != null)
            IconButton(
                tooltip: '渐进提速：AB 循环每 3 遍 +5%，到原速自动停'
                    '（开启时自动降 0.75 起步）',
                visualDensity: VisualDensity.compact,
                onPressed:
                    ((w.loopA != null && w.loopB != null) || (w.progressiveOn ?? false))
                        ? w.onToggleProgressive
                        : null,
                icon: (w.progressiveOn ?? false)
                    ? Text(w.rate.toStringAsFixed(2),
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: p.dataHue,
                            fontFeatures: const [FontFeature.tabularFigures()]))
                    : Icon(Icons.speed,
                        size: 20,
                        color: (w.loopA != null && w.loopB != null)
                            ? p.muted
                            : p.muted.withValues(alpha: 0.4))),
          // 播放打点开关（2026-12-01）：默认开，恒显示（未播放也可先选好）。
          if (w.onToggleMetronome != null)
            IconButton(
                tooltip: '播放打点（节拍随谱面拍号/变速跟随）',
                visualDensity: VisualDensity.compact,
                onPressed: w.onToggleMetronome,
                icon: Icon(
                    w.metronomeOn
                        ? Icons.av_timer
                        : Icons.av_timer_outlined,
                    size: 20,
                    color: w.metronomeOn ? p.dataHue : p.muted)),
          // 视觉打点灯排（形态 A，用户定稿）：每拍亮一灯——小节首拍红
          //（重音）其余黄（强拍）；count-in 预备中全闪。
          if (w.tickBeat != null && w.tickPerBar != null)
            _BeatLights(
                tickBeat: w.tickBeat!, tickPerBar: w.tickPerBar!),
          Text(
            '${w.positionSeconds.toStringAsFixed(1)}/${w.durationSeconds.toStringAsFixed(1)}s',
            style: TextStyle(
                fontSize: 12,
                color: p.muted,
                fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ]),
      ),
    );
  }
}

/// 视觉打点灯排（形态 A，用户定稿）：每拍一灯——小节首拍红（重音）、
/// 其余黄（强拍）；count-in 预备中全闪（呼吸感由闪烁节奏天然给出）。
/// 数据源 = 播放器的 tickBeat/tickPerBar（按播放位置每帧反查，与声音
/// 同步）。
class _BeatLights extends StatelessWidget {
  const _BeatLights({required this.tickBeat, required this.tickPerBar});
  final ValueNotifier<int> tickBeat;
  final ValueNotifier<int> tickPerBar;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return ValueListenableBuilder<int>(
        valueListenable: tickPerBar,
        builder: (context, perBar, _) => ValueListenableBuilder<int>(
            valueListenable: tickBeat,
            builder: (context, beat, _) {
              final lights = perBar.clamp(1, 8);
              return Row(mainAxisSize: MainAxisSize.min, children: [
                for (var i = 0; i < lights; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: _Dot(
                        color: beat == -2
                            ? p.dataHue // 预备中：全闪
                            : beat == i
                                ? (i == 0 ? const Color(0xFFE05B4B) : p.dataHue)
                                : null,
                        down: beat == -2 || (beat == i && i == 0)),
                  ),
              ]);
            }));
  }
}

class _Dot extends StatelessWidget {
  const _Dot({required this.color, required this.down});
  final Color? color; // null = 熄灭
  final bool down;

  @override
  Widget build(BuildContext context) {
    final lit = color != null;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 60),
      width: down ? 12 : 10,
      height: down ? 12 : 10,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: lit ? color : Colors.transparent,
        border: Border.all(color: lit ? color! : Colors.transparent, width: 1),
        boxShadow: lit
            ? [BoxShadow(color: color!.withValues(alpha: 0.55), blurRadius: 6)]
            : const [],
      ),
    );
  }
}
