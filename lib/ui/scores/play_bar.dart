import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../audio/play_metronome.dart';
import '../theme.dart';

/// 灵动岛停靠角（左下 / 右下两档）。
enum PlayBarCorner { left, right }

/// 速度预设 8 档（工具翼里点速度数字原地展开）。
const playBarRatePresets = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];

/// 贴底进度线底轨色。设计稿建议的浅色 controlBorder / muted@35% 与深色
/// border 提亮，实测对页面底色只有 1.3–2.0:1，达不到同一条要求的 3:1，
/// 两套主题都用 muted（浅 4.6:1、深 7.6:1）。
Color playBarTrackColor(GuitarBarPalette p) => p.muted;

/// 工具翼内音量滑杆的未填充轨道色：必须与翼底反差明显，否则音量低时
/// 大半条轨道看不见（2026-12-09 用户实测）。
Color playBarVolumeTrackColor(GuitarBarPalette p) =>
    identical(p, darkPalette) ? p.ink.withValues(alpha: 0.7) : p.muted;

/// 速度文字：整十的百分位写一位小数（1.0x、0.5x），其余两位（0.75x）。
String _rateLabel(double r) {
  final cents = (r * 100).round();
  return cents % 10 == 0
      ? '${(cents / 100).toStringAsFixed(1)}x'
      : '${(cents / 100).toStringAsFixed(2)}x';
}

/// 秒 → `m:ss`。
String _clock(double seconds) {
  final s = seconds.round().clamp(0, 1 << 30);
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

PlayBarCorner _other(PlayBarCorner c) =>
    c == PlayBarCorner.left ? PlayBarCorner.right : PlayBarCorner.left;

/// 曲谱页播放条（2026-12-10 重设计：可拖动角落灵动岛）。三层：
/// 贴底全宽进度线 + 角落灵动岛（走带 / 节拍灯 / 工具翼入口）+ 同侧展开的
/// 工具翼（速度、AB 循环、跟练辅助、音量）。收起工具翼时除岛身与进度线
/// 外不占命中面积，底下的谱面照常点击与滚动。
class PlayBar extends StatefulWidget {
  const PlayBar({
    super.key,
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
    this.onVolumeChanged,
    this.corner = PlayBarCorner.right,
    this.onCornerChanged,
    this.drawerOpen = false,
    this.onDrawerOpenChanged,
    this.onReplay,
    this.onClearLoop,
    this.recOpen = false,
    this.onToggleRec,
    this.recActive = false,
    this.recPanel,
    this.onCollapse,
    this.onInteraction,
    this.onHoverOrDragChanged,
  });
  final bool playing;

  /// 暂停中（playing 仍为真）：主按钮显示 play（恢复语义）。
  final bool paused;
  final double positionSeconds;
  final double durationSeconds;

  /// 播放/暂停切换（主按钮）。
  final VoidCallback onToggle;

  /// 停止：归零回开头（暂停≠归零）；暂停态也可停。
  final VoidCallback onStop;

  /// 拖动定位（松手回调，参数为目标秒；未播放时调用方负责起播）。
  final void Function(double seconds) onSeek;

  /// 速度倍率与回调。
  final double rate;
  final void Function(double rate) onRateChanged;

  /// AB 循环：A=当前位打起点、B=当前位打终点；再点同钮清除。
  final double? loopA;
  final double? loopB;

  /// 渐进提速开关：AB 已设才可用；开启后速度由渐进接管，步进器锁定。
  /// null = 不显示（无播放器能力）。
  final bool? progressiveOn;
  final VoidCallback? onToggleProgressive;
  final VoidCallback onLoopA;
  final VoidCallback onLoopB;

  /// 一次性清除 A、B 两点（调用方联动关闭渐进）。
  final VoidCallback? onClearLoop;

  /// 渲染/加载忙碌：主按钮换 16×16 spinner 并禁点走带按钮。
  final bool busy;

  /// 播放打点模式与循环切换回调（点工具翼里的三态钮或岛上灯排）。
  final TickMode tickMode;
  final VoidCallback? onToggleTickMode;

  /// 视觉打点（灯排）：当前拍在小节内的位（0 基；-1 无；-2 = 预备中全
  /// 闪）与每小节拍数。null = 不显示灯（槽位保留）。
  final ValueNotifier<int>? tickBeat;
  final ValueNotifier<int>? tickPerBar;

  /// 曲谱播放音量（0–1）与调整回调。null = 不显示音量。
  final double? volume;
  final ValueChanged<double>? onVolumeChanged;

  /// 停靠角与换边回调（调用方持久化）。
  final PlayBarCorner corner;
  final ValueChanged<PlayBarCorner>? onCornerChanged;

  /// 工具翼展开态（由宿主控制：点谱面空白 / 长按音符时宿主可直接收起）。
  final bool drawerOpen;
  final ValueChanged<bool>? onDrawerOpenChanged;

  /// 回放钮：设好 AB 段 = 回 A 点重新开始循环；没设 AB 段 = 整曲从头
  /// 重新播放（2026-12-11 用户定）。忙碌时禁用。
  final VoidCallback? onReplay;

  /// 自录自检入口（V1.4 3.1）：走带区旁的"🎙 自录"钮与展开态；面板
  /// 本体由宿主构建传入（recPanel 非 null = 显示在岛的正上方），展开
  /// 与工具翼互不影响。
  final bool recOpen;
  final VoidCallback? onToggleRec;

  /// 干录流程进行中（预备拍 / 录音）：岛上按钮红色提示正在录音。
  final bool recActive;

  /// 自录面板本体（宿主用 RecPanel 构建）。
  final Widget? recPanel;

  /// 沉浸态"收起为圆球"回调（2026-12-15 用户需求）：非 null 时岛身多一
  /// 枚收起钮，点它回到小圆球态；null = 不显示（非沉浸态）。
  final VoidCallback? onCollapse;

  /// 岛内交互（点走带/灯排/工具翼、拖拽松手、seek 提交）通知宿主重置
  /// 沉浸态 5 秒自动缩回计时（2026-12-16 规格 4.1）。
  final VoidCallback? onInteraction;

  /// 悬停 / 按住拖拽状态变化（true=鼠标在浮层上或正拖拽）：宿主据此暂停
  /// 自动缩回，绝不抢收（2026-12-16 规格 4.1）。
  final ValueChanged<bool>? onHoverOrDragChanged;

  @override
  State<PlayBar> createState() => _PlayBarState();
}

class _PlayBarState extends State<PlayBar> with TickerProviderStateMixin {
  /// 进度线拖动中的临时值（0-1）：非空时进度线显示它而非实时 position，
  /// 松手 seek 后清空回归实时（避免拖动过程连续切音的爆音）。
  double? _dragRatio;
  bool _lineActive = false;
  bool _lineHover = false;
  bool _lineDragging = false;

  /// 鼠标是否悬停在岛身 / 进度线上（与拖拽态合并上报宿主）。
  bool _hovering = false;

  void _notifyInteracting() => widget.onHoverOrDragChanged
      ?.call(_hovering || _dragging || _lineDragging);

  void _touch() => widget.onInteraction?.call();

  /// 左停靠 = 右停靠的水平镜像：仅反转外层排列顺序（含间距），单个控件
  /// 内部内容（时钟数字、芯片文字、灯排方向）保持正向可读。
  List<Widget> _ordered(List<Widget> children) =>
      _corner == PlayBarCorner.left ? children.reversed.toList() : children;

  /// 速度预设网格展开态。
  bool _presetsOpen = false;

  /// 岛身拖拽：[_dx] 是相对停靠位的水平位移（右为正），仅拖拽与吸附
  /// 动画期间非 0。[_corner] 是当前位移所参照的停靠角。
  final _islandKey = GlobalKey();
  double _laneW = 0;
  double _dx = 0;
  bool _dragging = false;
  late PlayBarCorner _corner;
  PlayBarCorner? _pendingCorner;
  late final AnimationController _snap = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
  );
  Animation<double> _snapAnim = const AlwaysStoppedAnimation(0);
  late final AnimationController _drawer = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
    value: widget.drawerOpen ? 1 : 0,
  );

  @override
  void initState() {
    super.initState();
    _corner = widget.corner;
    _snap
      ..addListener(() => setState(() => _dx = _snapAnim.value))
      ..addStatusListener((s) {
        if (s != AnimationStatus.completed) return;
        setState(() {
          if (_pendingCorner != null) _corner = _pendingCorner!;
          _pendingCorner = null;
          _dx = 0;
        });
      });
  }

  @override
  void didUpdateWidget(PlayBar old) {
    super.didUpdateWidget(old);
    if (widget.drawerOpen != old.drawerOpen) {
      if (widget.drawerOpen) {
        _drawer.forward();
      } else {
        _drawer.reverse();
        _presetsOpen = false;
      }
    }
    // 拖拽 / 吸附动画期间以本地位置为准，动画结束后回到宿主给的角。
    if (!_dragging && !_snap.isAnimating) _corner = widget.corner;
  }

  @override
  void dispose() {
    _snap.dispose();
    _drawer.dispose();
    super.dispose();
  }

  double get _islandW =>
      (_islandKey.currentContext?.findRenderObject() as RenderBox?)
          ?.size
          .width ??
      0;

  /// 岛身可移动的总行程（两侧各留 16）。
  double get _travel => math.max(1.0, _laneW - _islandW - 32);

  void _onIslandDragStart(DragStartDetails d) {
    _snap.stop();
    setState(() {
      // 上一次吸附还没走完就又被抓住：从岛现在所在的位置接着拖，不跳回
      // 停靠位；换边到一半的，先把停靠角定成要去的这一侧。
      final pending = _pendingCorner;
      if (pending != null) {
        _dx -= _restDx(pending);
        _corner = pending;
        _pendingCorner = null;
      }
      _dragging = true;
    });
    _notifyInteracting();
    if (widget.drawerOpen) widget.onDrawerOpenChanged?.call(false);
  }

  void _onIslandDragUpdate(DragUpdateDetails d) {
    final max = _travel;
    final right = _corner == PlayBarCorner.right;
    final canOut = widget.onCollapse != null;
    var next = _dx + d.delta.dx;
    // 向外（right 往右 / left 往左）跟手阻尼外推，仅沉浸可收起态允许；
    // 非沉浸 / 自录锁定向外钳死在停靠边。
    final outward = right ? next > 0 : next < 0;
    if (canOut && outward) next = _dx + d.delta.dx * 0.45;
    final lo = right ? -max : (canOut ? -44.0 : 0.0);
    final hi = right ? (canOut ? 44.0 : 0.0) : max;
    setState(() => _dx = next.clamp(lo, hi));
  }

  /// 松手：向内拖过 22% 行程或甩速 >350 吸到对侧；向外推过阈值（有效
  /// 外推 >=28dp 或外甩速 >320）收起为圆球；否则弹回原侧。
  void _onIslandDragEnd(DragEndDetails d) {
    final right = _corner == PlayBarCorner.right;
    final outward = right ? _dx : -_dx;
    final outVel =
        right ? (d.primaryVelocity ?? 0) : -(d.primaryVelocity ?? 0);
    if (widget.onCollapse != null && (outward >= 28 || outVel > 320)) {
      setState(() {
        _dragging = false;
        _dx = 0;
      });
      _notifyInteracting();
      widget.onCollapse!();
      return;
    }
    final toward = right ? -1.0 : 1.0;
    final toOther =
        _dx * toward > _travel * 0.22 ||
        (d.primaryVelocity ?? 0) * toward > 350;
    _settleTo(toOther ? _other(_corner) : _corner);
  }

  /// 外推程度 0–1（视觉缩窄 / 变淡 hint 用）。
  double get _outT =>
      ((_corner == PlayBarCorner.right ? _dx : -_dx) / 44).clamp(0.0, 1.0);

  /// 停到 [target] 侧时，相对当前 [_corner] 停靠位要移动到的位移。
  double _restDx(PlayBarCorner target) => target == _corner
      ? 0.0
      : _corner == PlayBarCorner.right
      ? -_travel
      : _travel;

  void _settleTo(PlayBarCorner target) {
    final switchSide = target != _corner;
    _snapAnim = _snap.drive(Tween(begin: _dx, end: _restDx(target)));
    _pendingCorner = switchSide ? target : null;
    setState(() => _dragging = false);
    _notifyInteracting();
    _touch();
    _snap
      ..reset()
      ..forward();
    if (switchSide) widget.onCornerChanged?.call(target);
  }

  void _seekPreview(double ratio) =>
      setState(() => _dragRatio = ratio.clamp(0.0, 1.0));

  /// 按下后、拖动还没开始时指针被取消（如窗口失焦）：丢弃预览，不 seek。
  ///
  /// 拖动已经开始后指针被取消，系统会把它当成正常松手报给 onEnd（只有
  /// 还没接手时才报 onCancel），这种情况按松手定位——实践中拖到一半时
  /// 窗口失焦极少见，定位到的也是用户正拖向的位置。
  void _seekCancel() {
    setState(() {
      _dragRatio = null;
      _lineActive = false;
      _lineDragging = false;
    });
    _notifyInteracting();
  }

  void _seekCommit() {
    // 单击时点击 recognizer 先提交、拖动 recognizer 随后被取消：第二次
    // 进来已没有预览值，直接返回。
    if (_dragRatio == null) return;
    widget.onSeek(_dragRatio! * widget.durationSeconds);
    setState(() {
      _dragRatio = null;
      _lineActive = false;
      _lineDragging = false;
    });
    _notifyInteracting();
    _touch();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final w = widget;
    return LayoutBuilder(
      builder: (context, box) {
        _laneW = box.maxWidth;
        final panelAl = _corner == PlayBarCorner.left
            ? Alignment.bottomLeft
            : Alignment.bottomRight;
        // 工具翼展开着或正在展开 / 收起的动画期间：自录面板放在工具翼
        // 的上方，不遮挡工具翼。
        final wingVisible = w.drawerOpen || _drawer.isAnimating;
        Widget panel() => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: math.min(math.max(0.0, _laneW - 32), 360),
                ),
                // 面板内部空白点按也要拦下：否则会穿透到下面的谱面，
                // 被当成"点其他位置"把面板收掉。
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {},
                  child: w.recPanel!,
                ),
              ),
            );
        return SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (w.recPanel != null && wingVisible) ...[
                Align(alignment: panelAl, child: panel()),
                const SizedBox(height: 8),
              ],
              // 工具翼：收起后透明且不响应点击（占位留在原处，岛身不动）。
              // 淡出期间仍看得见，所以等动画走完才让点击穿过去。
              Stack(
                alignment: panelAl,
                children: [
                  IgnorePointer(
                    ignoring: !wingVisible,
                    child: AnimatedBuilder(
                      animation: _drawer,
                      builder: (context, _) {
                        final t = Curves.easeOutCubic.transform(_drawer.value);
                        return Align(
                          // 同侧对齐：岛在左下则翼的左缘对齐岛的左缘，右下同理。
                          alignment: _corner == PlayBarCorner.left
                              ? Alignment.bottomLeft
                              : Alignment.bottomRight,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: Opacity(
                              opacity: t,
                              child: Transform.translate(
                                offset: Offset(0, (1 - t) * 8),
                                child: Transform.scale(
                                  scale: 0.97 + 0.03 * t,
                                  alignment: _corner == PlayBarCorner.left
                                      ? Alignment.bottomLeft
                                      : Alignment.bottomRight,
                                  child: _PracticeDrawer(
                                    bar: w,
                                    width: math.min(_laneW - 32, 420),
                                    presetsOpen: _presetsOpen &&
                                        !(w.progressiveOn ?? false),
                                    onPresetsToggle: () => setState(
                                      () => _presetsOpen = !_presetsOpen,
                                    ),
                                    onPresetsClose: () =>
                                        setState(() => _presetsOpen = false),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  // 工具翼收起时，那一格是透明的：自录面板作为普通子级放进
                  // 这一格、按角落对齐——格子高到能装下面板（面板比翼高时
                  // 撑高这一格），面板底仍紧贴岛的正上方，且整块都在播放条
                  // 的边界内、上半截点得到（用 Positioned 塞进去时面板向上
                  // 超出播放条边界，超出的部分画得出但点不到，2026-12-14
                  // 走查实测）。面板比翼矮时格子仍是翼的高度，多出的空当
                  // 透明且点击穿透。
                  if (w.recPanel != null && !wingVisible) panel(),
                ],
              ),
              const SizedBox(height: 8),
              // 岛身车道 + 贴底进度线（总高 64）：岛底距进度线 10；进度线
              // 热区高 20（顶部 6px 与岛底重叠，岛在上层优先命中）。拖动
              // 时的时间胶囊画在最上层，不被岛身盖住。
              SizedBox(
                height: 64,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      height: 20,
                      child: _buildProgressLine(p),
                    ),
                    // 车道宽 = 全宽 - 两侧 16。
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      height: 50,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Stack(
                          // 不裁剪：岛身占满车道高度，投影要画到车道之外。
                          clipBehavior: Clip.none,
                          children: [
                            Align(
                              alignment: _corner == PlayBarCorner.left
                                  ? Alignment.centerLeft
                                  : Alignment.centerRight,
                              child: Transform.translate(
                                offset: Offset(_dx, 0),
                                child: AnimatedScale(
                                  scale: _dragging ? (1.03 - 0.08 * _outT) : 1,
                                  duration: const Duration(milliseconds: 120),
                                  // 极窄窗口放不下时整体等比缩小，绝不横向溢出。
                                  child: Opacity(
                                    opacity: 1 - 0.15 * _outT,
                                    child: ConstrainedBox(
                                      constraints: BoxConstraints(
                                        maxWidth: math.max(0.0, _laneW - 32),
                                      ),
                                      child: FittedBox(
                                        key: const Key('playbar-island'),
                                        fit: BoxFit.scaleDown,
                                        child: _buildIsland(p),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_dragRatio != null)
                      Positioned(
                        left: ((_dragRatio! * _laneW) - 22).clamp(
                          0.0,
                          math.max(0.0, _laneW - 44),
                        ),
                        // 胶囊底边离加粗后的轨道上沿 12（轨道 10 + 12）。
                        bottom: 22,
                        child: _TimeCapsule(
                          seconds: _dragRatio! * w.durationSeconds,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildIsland(GuitarBarPalette p) {
    final w = widget;
    final dark = identical(p, darkPalette);
    final abFormed = w.loopA != null && w.loopB != null && w.loopB! > w.loopA!;
    final prog = w.progressiveOn ?? false;
    return MouseRegion(
      cursor: _dragging ? SystemMouseCursors.grabbing : MouseCursor.defer,
      onEnter: (_) {
        _hovering = true;
        _notifyInteracting();
      },
      onExit: (_) {
        _hovering = false;
        _notifyInteracting();
      },
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: {
          // 6px 死区：位移不足 6px 抬起算点击（按钮照常触发），达到即进入
          // 拖拽、不再触发按钮。
          _IslandDragRecognizer:
              GestureRecognizerFactoryWithHandlers<_IslandDragRecognizer>(
                // down：越过死区的那一次移动距离也要算进去（默认 start 会
                // 丢掉它，岛身起步时比手指慢一截）。
                () => _IslandDragRecognizer(),
                (g) => g
                  ..dragStartBehavior = DragStartBehavior.down
                  ..onStart = _onIslandDragStart
                  ..onUpdate = _onIslandDragUpdate
                  ..onEnd = _onIslandDragEnd
                  ..onCancel = () => _settleTo(_corner),
              ),
        },
        child: DecoratedBox(
          key: _islandKey,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: dark ? 0.45 : 0.14),
                blurRadius: 16,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: p.overlay,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: p.controlBorder),
                ),
                // 固定高 50：内容区上下各留 6，走带键（34）垂直居中。
                child: SizedBox(
                  height: 50,
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      // 左停靠整体水平镜像（仅反转排列，不反转控件内部）。
                      children: _ordered(<Widget>[
                        // 拖拽抓手：纯视觉暗示，整块岛身都能拖。
                        MouseRegion(
                          cursor: SystemMouseCursors.grab,
                          child: SizedBox(
                            width: 14,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Icon(
                                Icons.drag_indicator,
                                size: 16,
                                color: p.muted.withValues(alpha: 0.55),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        _IslandButton(
                          size: 34,
                          radius: 10,
                          background: p.dataHue,
                          onPressed: w.busy
                              ? null
                              : () {
                                  _touch();
                                  w.onToggle();
                                },
                          child: w.busy
                              ? SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: dark ? p.ground : p.surface,
                                  ),
                                )
                              : Icon(
                                  w.playing && !w.paused
                                      ? Icons.pause
                                      : Icons.play_arrow,
                                  size: 20,
                                  color: dark ? p.ground : p.surface,
                                ),
                        ),
                        const SizedBox(width: 6),
                        _IslandButton(
                          size: 28,
                          radius: 8,
                          background: p.surface,
                          border: p.border,
                          tooltip: '停止',
                          onPressed: (w.playing && !w.busy)
                              ? () {
                                  _touch();
                                  w.onStop();
                                }
                              : null,
                          child: Icon(Icons.stop, size: 17, color: p.ink),
                        ),
                        const SizedBox(width: 6),
                        _IslandButton(
                          size: 28,
                          radius: 8,
                          background: p.surface,
                          border: p.border,
                          // 没设 AB 段时这个钮是"整曲从头重播"，所以常亮。
                          tooltip: abFormed ? '回到 A 点' : '从头重播',
                          onPressed: !w.busy
                              ? () {
                                  _touch();
                                  w.onReplay?.call();
                                }
                              : null,
                          child: Icon(Icons.replay, size: 16, color: p.ink),
                        ),
                        const SizedBox(width: 6),
                        // 自录入口：红色 = 干录进行中（预备拍 / 录音）。
                        _IslandButton(
                          key: const Key('playbar-rec'),
                          size: 28,
                          radius: 8,
                          background: w.recActive ? p.negative : p.surface,
                          border: w.recActive ? p.negative : p.border,
                          tooltip: '自录自检',
                          onPressed: () {
                            _touch();
                            w.onToggleRec?.call();
                          },
                          child: Icon(
                            w.recActive ? Icons.mic : Icons.mic_none,
                            size: 16,
                            color: w.recActive
                                ? (dark ? p.ground : p.surface)
                                : p.ink,
                          ),
                        ),
                        const SizedBox(width: 8),
                        // 节拍灯排：打点关闭时槽位保留，全部为空心描边圈。
                        GestureDetector(
                          key: const Key('playbar-lights'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            _touch();
                            w.onToggleTickMode?.call();
                          },
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minWidth: 48,
                              minHeight: 34,
                            ),
                            child: Center(
                              child: _BeatLights(
                                tickBeat: w.tickBeat,
                                tickPerBar: w.tickPerBar,
                                dim: w.tickMode == TickMode.off,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 42,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              _clock(w.positionSeconds),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: p.muted,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _Chip(
                          key: const Key('playbar-drawer-toggle'),
                          height: 30,
                          tooltip: '练琴工具',
                          radius: 10,
                          active: w.drawerOpen,
                          onTap: w.onDrawerOpenChanged == null
                              ? null
                              : () {
                                  _touch();
                                  w.onDrawerOpenChanged?.call(!w.drawerOpen);
                                },
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // 速度、闪电两位的宽度固定：开关节进提速时
                              // 入口宽度不变，左边的走带键不会跟着挪。
                              SizedBox(
                                width: 34,
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerLeft,
                                  child: Text(
                                    _rateLabel(w.rate),
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: prog ? p.dataHue : p.ink,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 2),
                              SizedBox(
                                width: 14,
                                child: prog
                                    ? Center(
                                        child: Icon(
                                          Icons.bolt,
                                          size: 14,
                                          color: p.dataHue,
                                        ),
                                      )
                                    : null,
                              ),
                              const SizedBox(width: 2),
                              Icon(
                                w.drawerOpen
                                    ? Icons.keyboard_arrow_down
                                    : Icons.more_horiz,
                                size: 16,
                                color: p.muted,
                              ),
                            ],
                          ),
                        ),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildProgressLine(GuitarBarPalette p) {
    final w = widget;
    final live = w.durationSeconds == 0
        ? 0.0
        : (w.positionSeconds / w.durationSeconds).clamp(0.0, 1.0);
    final canSeek = !w.busy && w.durationSeconds > 0;
    final width = _laneW;
    return MouseRegion(
      onEnter: (_) {
        setState(() => _lineHover = true);
        _hovering = true;
        _notifyInteracting();
      },
      onExit: (_) {
        setState(() => _lineHover = false);
        _hovering = false;
        _notifyInteracting();
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        // 热区高 20、底对齐：按下即预览，松手才 seek。拖动从按下点起算
        //（与系统滑杆一致：按到哪里，进度就跟到哪里）。
        onTapDown: canSeek
            ? (d) => setState(() {
                _lineActive = true;
                _dragRatio = (d.localPosition.dx / width).clamp(0.0, 1.0);
              })
            : null,
        onTapUp: canSeek ? (_) => _seekCommit() : null,
        // 按住后拖成拖动时也会收到取消：此时预览由拖动接管，不清。
        onTapCancel: canSeek
            ? () {
                if (_lineDragging) return;
                setState(() {
                  _dragRatio = null;
                  _lineActive = false;
                });
              }
            : null,
        onHorizontalDragStart: canSeek
            ? (d) {
                setState(() {
                  _lineDragging = true;
                  _lineActive = true;
                  _dragRatio = (d.globalPosition.dx / width).clamp(0.0, 1.0);
                });
                _notifyInteracting();
              }
            : null,
        onHorizontalDragUpdate: canSeek
            ? (d) => _seekPreview(_dragRatio! + d.delta.dx / width)
            : null,
        onHorizontalDragEnd: canSeek ? (_) => _seekCommit() : null,
        onHorizontalDragCancel: canSeek ? _seekCancel : null,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            height: _lineActive || _lineHover ? 10 : 4,
            // 没有子节点的 CustomPaint 在宽松约束下宽度是 0（渲染图核对
            // 发现整条进度线没画出来）：用 SizedBox.expand 撑满宽度。
            child: SizedBox.expand(
              child: CustomPaint(
                painter: _TrackPainter(
                  ratio: _dragRatio ?? live,
                  loopA: w.loopA,
                  loopB: w.loopB,
                  duration: w.durationSeconds,
                  // 还没法定位时（时长未知 / 加载中）底轨画淡一些，表示
                  // 现在点不动。
                  track: canSeek
                      ? playBarTrackColor(p)
                      : playBarTrackColor(p).withValues(alpha: 0.45),
                  fill: p.dataHue,
                  ink: p.ink,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 岛身拖拽的死区（像素）：位移不足它抬起算点击，达到才算拖拽。
const double kIslandDragSlop = 6;

/// 岛身拖拽识别器：任何指针（含鼠标）都要移动超过 [kIslandDragSlop] 才
/// 算拖拽。系统的水平拖拽识别器对鼠标固定用 1px 阈值、不看手势设置——
/// 鼠标点岛上按钮时手抖 2–5px 就会被判成拖拽，按钮反而不触发。
class _IslandDragRecognizer extends HorizontalDragGestureRecognizer {
  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) => globalDistanceMoved.abs() > kIslandDragSlop;
}

/// 岛上的方形按键（主播放键 / 停止 / 回 A 点）。[onPressed] 为空 = 禁用
/// （整体 38% 不透明度，不响应点击）。
class _IslandButton extends StatelessWidget {
  const _IslandButton({
    super.key,
    required this.size,
    required this.radius,
    required this.background,
    required this.child,
    this.border,
    this.tooltip,
    this.onPressed,
  });

  final double size;
  final double radius;
  final Color background;
  final Color? border;
  final Widget child;
  final String? tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    Widget button = DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(radius),
        border: border == null ? null : Border.all(color: border!),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(radius),
          onTap: onPressed,
          child: SizedBox(
            width: size,
            height: size,
            child: Center(child: child),
          ),
        ),
      ),
    );
    if (onPressed == null) button = Opacity(opacity: 0.38, child: button);
    if (tooltip != null) button = Tooltip(message: tooltip, child: button);
    return button;
  }
}

/// 胶囊 / 药丸按钮：工具翼里的各切换钮与岛上的工具翼入口共用。
/// [active] = 数据色高亮；[onTap] 为空 = 置灰不可点。
class _Chip extends StatelessWidget {
  const _Chip({
    super.key,
    required this.child,
    required this.onTap,
    this.height = 34,
    this.radius = 8,
    this.active = false,
    this.tooltip,
  });

  final Widget child;
  final VoidCallback? onTap;
  final double height;
  final double radius;
  final bool active;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    Widget chip = Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(radius),
        onTap: onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: active ? p.dataHue.withValues(alpha: 0.16) : p.panel,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(
              color: active ? p.dataHue.withValues(alpha: 0.4) : p.border,
            ),
          ),
          child: SizedBox(
            height: height,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Center(child: child),
            ),
          ),
        ),
      ),
    );
    if (onTap == null) chip = Opacity(opacity: 0.45, child: chip);
    if (tooltip != null) chip = Tooltip(message: tooltip, child: chip);
    return chip;
  }
}

/// 拖动进度时浮在进度点上方的时间胶囊。
class _TimeCapsule extends StatelessWidget {
  const _TimeCapsule({required this.seconds});
  final double seconds;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.controlBorder),
      ),
      child: SizedBox(
        width: 44,
        height: 22,
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              _clock(seconds),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: p.ink,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 贴底进度线：底轨 + 已播放 + AB 区间带（两端刻线）。
class _TrackPainter extends CustomPainter {
  const _TrackPainter({
    required this.ratio,
    required this.loopA,
    required this.loopB,
    required this.duration,
    required this.track,
    required this.fill,
    required this.ink,
  });

  final double ratio;
  final double? loopA;
  final double? loopB;
  final double duration;
  final Color track;
  final Color fill;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Radius.circular(size.height / 2);
    canvas.drawRRect(
      RRect.fromRectAndCorners(Offset.zero & size, topLeft: r, bottomLeft: r),
      Paint()..color = track,
    );
    if (ratio > 0) {
      canvas.drawRRect(
        RRect.fromRectAndCorners(
          Rect.fromLTWH(0, 0, size.width * ratio, size.height),
          topLeft: r,
          bottomLeft: r,
        ),
        Paint()..color = fill,
      );
    }
    final a = loopA, b = loopB;
    if (a != null && b != null && b > a && duration > 0) {
      final left = (a / duration).clamp(0.0, 1.0) * size.width;
      final right = (b / duration).clamp(0.0, 1.0) * size.width;
      canvas.drawRect(
        Rect.fromLTRB(left, 0, right, size.height),
        Paint()..color = fill.withValues(alpha: 0.35),
      );
      final tick = Paint()..color = ink;
      canvas.drawRect(Rect.fromLTRB(left, 0, left + 2, size.height), tick);
      canvas.drawRect(Rect.fromLTRB(right - 2, 0, right, size.height), tick);
    }
  }

  @override
  bool shouldRepaint(_TrackPainter old) =>
      ratio != old.ratio ||
      loopA != old.loopA ||
      loopB != old.loopB ||
      duration != old.duration ||
      track != old.track ||
      fill != old.fill ||
      ink != old.ink;
}

/// 工具翼：速度（步进 + 预设）、AB 循环、跟练辅助、曲谱音量。宽 ≥ 380
/// 两列，更窄单列堆叠。
class _PracticeDrawer extends StatelessWidget {
  const _PracticeDrawer({
    required this.bar,
    required this.width,
    required this.presetsOpen,
    required this.onPresetsToggle,
    required this.onPresetsClose,
  });

  final PlayBar bar;
  final double width;
  final bool presetsOpen;
  final VoidCallback onPresetsToggle;

  /// 选了预设后收起预设网格。
  final VoidCallback onPresetsClose;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final modules = [_speed(p), _loop(p), _assist(p), _volume(context, p)];
    const rowGap = SizedBox(height: 12);
    // 预设网格紧贴速度步进器的下方：两列时横跨整行（挤在半宽里时四个
    // 档位放不下一行文字），单列时留在速度模块下面。
    final presets = presetsOpen
        ? Padding(padding: const EdgeInsets.only(top: 8), child: _presets(p))
        : null;
    Widget row(Widget a, Widget b) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: a),
        const SizedBox(width: 14),
        Expanded(child: b),
      ],
    );
    final content = width >= 348
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              row(modules[0], modules[1]),
              ?presets,
              rowGap,
              row(modules[2], modules[3]),
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              modules[0],
              ?presets,
              rowGap,
              modules[1],
              rowGap,
              modules[2],
              rowGap,
              modules[3],
            ],
          );
    return DecoratedBox(
      key: const Key('playbar-drawer'),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: identical(p, darkPalette) ? 0.45 : 0.14,
            ),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: p.overlay,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: p.controlBorder),
            ),
            child: SizedBox(
              width: width,
              child: Padding(
                // 预设网格开合时工具翼高度平滑变化（岛身不动，翼向上长）。
                padding: const EdgeInsets.all(14),
                child: AnimatedSize(
                  duration: const Duration(milliseconds: 180),
                  alignment: Alignment.bottomCenter,
                  child: content,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header(GuitarBarPalette p, String title, {Widget? trailing}) =>
      SizedBox(
        height: 16,
        child: Row(
          children: [
            Text(title, style: TextStyle(fontSize: 11, color: p.muted)),
            if (trailing != null) ...[const SizedBox(width: 6), trailing],
          ],
        ),
      );

  Widget _speed(GuitarBarPalette p) {
    final w = bar;
    final locked = w.progressiveOn ?? false;
    Widget step(IconData icon, double delta) => InkWell(
      onTap: () => w.onRateChanged(
        double.parse((w.rate + delta).clamp(0.25, 2.0).toStringAsFixed(2)),
      ),
      child: SizedBox(
        width: 34,
        height: 34,
        child: Icon(icon, size: 16, color: p.ink),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(
          p,
          '速度',
          trailing: locked
              ? Text('渐进接管中', style: TextStyle(fontSize: 11, color: p.dataHue))
              : null,
        ),
        const SizedBox(height: 6),
        AbsorbPointer(
          absorbing: locked,
          child: Opacity(
            opacity: locked ? 0.5 : 1,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: p.panel,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.border),
              ),
              child: SizedBox(
                height: 34,
                child: Row(
                  children: [
                    step(Icons.remove, -0.05),
                    Expanded(
                      child: InkWell(
                        onTap: onPresetsToggle,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _rateLabel(w.rate),
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: w.rate == 1.0 ? p.ink : p.dataHue,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            Icon(
                              Icons.arrow_drop_down,
                              size: 16,
                              color: p.muted,
                            ),
                          ],
                        ),
                      ),
                    ),
                    step(Icons.add, 0.05),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 速度预设网格：4 列 × 2 行，当前档高亮；选后立即生效并收起。
  Widget _presets(GuitarBarPalette p) {
    final w = bar;
    return DecoratedBox(
      key: const Key('playbar-rate-presets'),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          children: [
            for (var row = 0; row < 2; row++)
              Padding(
                padding: EdgeInsets.only(top: row == 0 ? 0 : 6),
                child: Row(
                  children: [
                    for (var col = 0; col < 4; col++)
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(left: col == 0 ? 0 : 6),
                          child: _Chip(
                            height: 26,
                            radius: 8,
                            active: playBarRatePresets[row * 4 + col] == w.rate,
                            onTap: () {
                              w.onRateChanged(
                                playBarRatePresets[row * 4 + col],
                              );
                              onPresetsClose();
                            },
                            child: Text(
                              _rateLabel(playBarRatePresets[row * 4 + col]),
                              // 只许一行：放不下时省略，不折行压到别的内容上。
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _loop(GuitarBarPalette p) {
    final w = bar;
    // A、B 两钮同构：未设显示"设 A / 设 B"，已设显示打点时间并高亮。
    Widget loopChip(
      String name,
      double? mark,
      String tooltip,
      VoidCallback onTap,
    ) => Expanded(
      child: _Chip(
        tooltip: tooltip,
        active: mark != null,
        onTap: onTap,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            mark == null ? '设 $name' : '$name ${_clock(mark)}',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: mark == null ? p.ink : p.dataHue,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(p, 'AB 循环'),
        const SizedBox(height: 6),
        SizedBox(
          height: 34,
          child: Row(
            children: [
              loopChip('A', w.loopA, 'A 点（循环起点）', w.onLoopA),
              const SizedBox(width: 6),
              loopChip('B', w.loopB, 'B 点（循环终点）', w.onLoopB),
              if ((w.loopA != null || w.loopB != null) &&
                  w.onClearLoop != null) ...[
                const SizedBox(width: 6),
                _IslandButton(
                  key: const Key('playbar-clear-loop'),
                  size: 28,
                  radius: 8,
                  background: p.surface,
                  border: p.border,
                  tooltip: '清除 A、B',
                  onPressed: w.onClearLoop,
                  child: Icon(Icons.close, size: 16, color: p.muted),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _assist(GuitarBarPalette p) {
    final w = bar;
    final prog = w.progressiveOn ?? false;
    final abFormed = w.loopA != null && w.loopB != null && w.loopB! > w.loopA!;
    final tickOn = w.tickMode != TickMode.off;
    TextStyle label(Color color) =>
        TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(p, '跟练辅助'),
        const SizedBox(height: 6),
        SizedBox(
          height: 34,
          child: Align(
            alignment: Alignment.centerLeft,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (w.onToggleProgressive != null) ...[
                    _Chip(
                      key: const Key('playbar-progressive'),
                      tooltip:
                          '渐进提速：AB 循环每 3 遍 +5%，到原速自动停'
                          '（开启时自动降 0.75 起步）',
                      active: prog,
                      onTap: (abFormed || prog) ? w.onToggleProgressive : null,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.bolt,
                            size: 14,
                            color: prog ? p.dataHue : p.ink,
                          ),
                          const SizedBox(width: 4),
                          Text('渐进', style: label(prog ? p.dataHue : p.ink)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  if (w.onToggleTickMode != null)
                    _Chip(
                      key: const Key('playbar-tick'),
                      tooltip: switch (w.tickMode) {
                        TickMode.off => '播放打点：关（点击切换为仅视觉）',
                        TickMode.visual => '播放打点：仅视觉（点击切换为声音+视觉）',
                        TickMode.full => '播放打点：声音+视觉（点击关闭）',
                      },
                      active: tickOn,
                      onTap: w.onToggleTickMode,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            switch (w.tickMode) {
                              TickMode.off => Icons.av_timer_outlined,
                              TickMode.visual => Icons.visibility_outlined,
                              TickMode.full => Icons.av_timer,
                            },
                            size: 14,
                            color: tickOn ? p.dataHue : p.ink,
                          ),
                          const SizedBox(width: 4),
                          // 标签带上"打点"二字（2026-12-10 用户在渲染图里找不到
                          // 这个设置）：只写"关"看不出它管的是什么。
                          Text(switch (w.tickMode) {
                            TickMode.off => '打点 关',
                            TickMode.visual => '打点 仅视觉',
                            TickMode.full => '打点 声+视',
                          }, style: label(tickOn ? p.dataHue : p.ink)),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _volume(BuildContext context, GuitarBarPalette p) {
    final v = bar.volume;
    final percent = TextStyle(
      fontSize: 11,
      color: p.muted,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 16,
          child: Row(
            children: [
              Text('曲谱音量', style: TextStyle(fontSize: 11, color: p.muted)),
              const Spacer(),
              if (v != null) Text('${(v * 100).round()}%', style: percent),
            ],
          ),
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 34,
          child: v == null
              ? null
              : SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 4,
                    activeTrackColor: p.dataHue,
                    inactiveTrackColor: playBarVolumeTrackColor(p),
                    thumbColor: p.dataHue,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6,
                      disabledThumbRadius: 6,
                      elevation: 0,
                      pressedElevation: 0,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 12,
                    ),
                    overlayColor: p.dataHue.withValues(alpha: 0.12),
                    showValueIndicator: ShowValueIndicator.never,
                  ),
                  child: Slider(
                    key: const Key('playbar-volume'),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    value: v,
                    onChanged: bar.onVolumeChanged,
                  ),
                ),
        ),
      ],
    );
  }
}

/// 视觉打点灯排（形态 A，用户定稿）：每拍一灯——小节首拍红（重音）、
/// 其余琥珀；count-in 预备中全闪。[dim] = 打点关闭：槽位保留，全部是
/// 极低对比的空心描边圈。
class _BeatLights extends StatelessWidget {
  const _BeatLights({this.tickBeat, this.tickPerBar, required this.dim});
  final ValueNotifier<int>? tickBeat;
  final ValueNotifier<int>? tickPerBar;
  final bool dim;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final beat = tickBeat, perBar = tickPerBar;
    if (beat == null || perBar == null) return const SizedBox(width: 48);
    return ValueListenableBuilder<int>(
      valueListenable: perBar,
      builder: (context, count, _) => ValueListenableBuilder<int>(
        valueListenable: beat,
        builder: (context, current, _) => _row(p, count, current),
      ),
    );
  }

  Widget _row(GuitarBarPalette p, int count, int beat) {
    final lights = count.clamp(1, 8);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < lights; i++)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 60),
              width: i == 0 ? 10 : 8,
              height: i == 0 ? 10 : 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                // 点亮：首拍红（重音），其余琥珀；预备中（-2）全琥珀。
                color: !dim && (beat == -2 || beat == i)
                    ? (beat == -2 || i != 0 ? p.dataHue : p.negative)
                    : Colors.transparent,
                // 未点亮画空心圈：打点关闭时降到极低对比。
                border: Border.all(
                  color: dim ? p.border.withValues(alpha: 0.4) : p.border,
                  width: 1,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
