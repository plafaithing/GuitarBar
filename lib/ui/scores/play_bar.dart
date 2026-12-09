import 'package:flutter/material.dart';

import '../../audio/play_metronome.dart';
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
      this.tickMode = TickMode.off,
      this.onToggleTickMode,
      this.tickBeat,
      this.tickPerBar,
      this.volume,
      this.onVolumeChanged});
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

  /// 播放打点模式（2026-12-01 跟练；12-07 改三选）与循环切换回调。模式
  /// 是"下次播放的偏好"，未播放时也显示（12-02 用户实测：未播放时开关
  /// 消失不合理）。
  final TickMode tickMode;
  final VoidCallback? onToggleTickMode;

  /// 视觉打点（形态 A·灯排）：当前拍在小节内的位（0 基；-1 无；-2 =
  /// count-in 预备中全闪）与每小节拍数。null = 不显示灯排。
  final ValueNotifier<int>? tickBeat;
  final ValueNotifier<int>? tickPerBar;

  /// 曲谱播放音量（0–1）与调整回调（2026-12-08 用户需求：放在曲谱页里，
  /// 随时可调，不必切到设置页）。null = 不显示音量按钮。
  final double? volume;
  final ValueChanged<double>? onVolumeChanged;

  @override
  State<PlayBar> createState() => _PlayBarState();
}

class _PlayBarState extends State<PlayBar> {
  /// 拖动中的临时值（0-1 比例）：非空时进度条显示它而非实时 position，
  /// 50ms tick 的回拉被压制；松手 seek 后清空回归实时。
  double? _dragRatio;

  /// 音量按钮的位置锚点：竖向滑杆从它正上方弹出。
  final _volumeKey = GlobalKey();

  OverlayEntry? _volumeEntry;

  @override
  void dispose() {
    _closeVolume();
    super.dispose();
  }

  void _closeVolume() {
    _volumeEntry?.remove();
    _volumeEntry = null;
  }

  /// 音量滑杆（2026-12-08 用户需求，参照常见视频播放器的音量键）：点
  /// 音量按钮，在按钮**正上方**弹出一条竖向滑杆——浮层实现，不占播放
  /// 条的位置；拖动即时生效，点别处关闭。
  void _toggleVolume() {
    if (_volumeEntry != null) {
      _closeVolume();
      return;
    }
    final overlay = Overlay.of(context);
    final overlayBox = overlay.context.findRenderObject() as RenderBox;
    final button = _volumeKey.currentContext!.findRenderObject() as RenderBox;
    final origin = button.localToGlobal(Offset.zero, ancestor: overlayBox);
    // 面板底边停在播放条上沿之上（留一点间隙），不压在播放条上。
    final barTop = (context.findRenderObject() as RenderBox)
        .localToGlobal(Offset.zero, ancestor: overlayBox)
        .dy;
    final p = context.palette;
    // 按色板本身判断深浅：与配色直接同源。
    final dark = identical(p, darkPalette);
    const width = 36.0;
    const height = 116.0;
    _volumeEntry = OverlayEntry(
      builder: (context) => Stack(children: [
        // 透明的全屏层：点 anywhere 关闭滑杆。
        Positioned.fill(
          child: GestureDetector(
              behavior: HitTestBehavior.opaque, onTap: _closeVolume),
        ),
        // 音量面板（2026-12-09 用户："当前音量条我都看不到了"，参照常见
        // 视频播放器的音量面板重做）：不透明的面板底 + 描边 + 投影，能从
        // 页面背景里分出来；顶部居中显示当前音量（百分数，不带 % 号），
        // 下面是竖向滑杆。未填充的轨道必须用与面板反差大的颜色——系统
        // 滑杆的默认色与面板底色几乎相同，音量低时大半条轨道看不见。
        Positioned(
          left: origin.dx + button.size.width / 2 - width / 2,
          // 窗口很矮、放不下整块面板时，贴着屏幕上沿显示（不跑到屏幕外）。
          top: barTop < height + 12 ? 6 : barTop - height - 6,
          width: width,
          height: height,
          child: Material(
            type: MaterialType.transparency,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: p.surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.controlBorder),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black.withValues(alpha: dark ? 0.5 : 0.18),
                      blurRadius: 12,
                      offset: const Offset(0, 4)),
                ],
              ),
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: _VolumeSlider(
                  value: widget.volume ?? 0,
                  color: p.dataHue,
                  // 未填充轨道：暗色主题用接近白色的墨色，浅色主题用中灰。
                  // 未填充轨道：暗色主题用接近白色的墨色，浅色主题用中灰。
                  // 必须是不透明色——带透明度时叠在面板上会变暗。
                  trackColor: dark ? p.ink : p.muted,
                  onChanged: widget.onVolumeChanged ?? (_) {},
                ),
              ),
            ),
          ),
        ),
      ]),
    );
    overlay.insert(_volumeEntry!);
  }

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
          // 曲谱播放音量（2026-12-08 用户需求：在曲谱页里随时可调）：点
          // 按钮在它正上方弹出竖向滑杆，拖动即时生效，点别处关闭。
          if (w.volume != null)
            IconButton(
                key: _volumeKey,
                tooltip: '曲谱播放音量 ${(w.volume! * 100).round()}%（点击调整）',
                visualDensity: VisualDensity.compact,
                onPressed: w.onVolumeChanged == null ? null : _toggleVolume,
                icon: Icon(
                    w.volume! <= 0
                        ? Icons.volume_off
                        : w.volume! < 0.5
                            ? Icons.volume_down
                            : Icons.volume_up,
                    size: 20,
                    color: p.muted)),
          // 播放打点三选（2026-12-07 用户需求：原开/关改三态，同一个
          // 按钮循环切换，不新增控件）：关 → 仅视觉 → 声音+视觉。
          // 图标：关 = 空心节拍器（灰）；仅视觉 = 眼睛（亮）；声音+视觉
          // = 实心节拍器（亮）。恒显示（未播放也可先选好）。
          if (w.onToggleTickMode != null)
            IconButton(
                tooltip: switch (w.tickMode) {
                  TickMode.off => '播放打点：关（点击切换为仅视觉）',
                  TickMode.visual => '播放打点：仅视觉（点击切换为声音+视觉）',
                  TickMode.full => '播放打点：声音+视觉（点击关闭）',
                },
                visualDensity: VisualDensity.compact,
                onPressed: w.onToggleTickMode,
                icon: Icon(
                    switch (w.tickMode) {
                      TickMode.off => Icons.av_timer_outlined,
                      TickMode.visual => Icons.visibility_outlined,
                      TickMode.full => Icons.av_timer,
                    },
                    size: 20,
                    color: w.tickMode == TickMode.off
                        ? p.muted
                        : p.dataHue)),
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

/// 竖向音量滑杆（浮层里用）：顶部是当前音量的数字，下面把一条系统滑杆
/// 旋转 90°，下端是小音量。拖动中用本地值即时显示（浮层不会随播放条的
/// 重建而刷新），每次变化都通知 [onChanged]。
///
/// 尺寸与配色（用户 2026-12-09 实测定）：圆钮默认半径 10，缩到 6（小
/// 40%）；不再整体缩放滑杆（整体缩到 80% 时圆钮比轨道还细、轨道更短）。
/// [trackColor] 是未填充轨道的颜色，由面板按主题给出，保证与面板底色
/// 反差明显。
class _VolumeSlider extends StatefulWidget {
  const _VolumeSlider(
      {required this.value,
      required this.color,
      required this.trackColor,
      required this.onChanged});
  final double value;

  /// 数据色：已填充的轨道和圆钮。
  final Color color;

  /// 未填充轨道的颜色。
  final Color trackColor;
  final ValueChanged<double> onChanged;

  @override
  State<_VolumeSlider> createState() => _VolumeSliderState();
}

class _VolumeSliderState extends State<_VolumeSlider> {
  late double _value = widget.value;

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      // 占满面板宽度并居中：数字较宽（如 100）时也不偏到一边。
      SizedBox(
        width: double.infinity,
        child: Text('${(_value * 100).round()}',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.labelMedium!.copyWith(
                color: context.palette.ink, fontWeight: FontWeight.w600)),
      ),
      const SizedBox(height: 4),
      Expanded(
        child: RotatedBox(
          quarterTurns: 3, // 左端（小音量）转到下方
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 4,
              activeTrackColor: widget.color,
              inactiveTrackColor: widget.trackColor,
              thumbColor: widget.color,
              // 圆钮不带投影描边（参考样式是纯色圆点，与下方已填充的轨道
              // 连成一体）。
              thumbShape: const RoundSliderThumbShape(
                  enabledThumbRadius: 6,
                  disabledThumbRadius: 6,
                  elevation: 0,
                  pressedElevation: 0),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
              overlayColor: widget.color.withValues(alpha: 0.12),
              // 音量数字已显示在上方，拖动时不再弹出系统气泡。
              showValueIndicator: ShowValueIndicator.never,
            ),
            child: Slider(
              // 不额外留空：轨道尽量占满面板（两端按圆钮半径留出即可）。
              padding: EdgeInsets.zero,
              value: _value,
              onChanged: (v) {
                setState(() => _value = v);
                widget.onChanged(v);
              },
            ),
          ),
        ),
      ),
    ]);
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
