import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderSliverMultiBoxAdaptor, SliverMultiBoxAdaptorParentData;
import 'package:flutter/services.dart';

import '../../core/score/dark_score_tone.dart';
import '../theme.dart';
import '../tip_bar.dart';

/// 源文件纯查看器（13.4 通道二选一：图片/PDF 走纯查看器，手势对齐主流看图）。
///
/// 手势全手写分派（不用 InteractiveViewer：其内置滚轮缩放经 PointerSignalResolver
/// 先注册先赢，嵌套时外层"纯滚轮翻页"永远收不到滚轮事件）：
/// - 横看（分页，默认）：垂直滚轮逐页翻 + 横向拖动；触摸单指横拉同一路径；
///   缩放态翻页锁定（滚轮与拖动自动改为平移）。**循环翻页**（2026-11-23
///   用户需求）：末页右滑回第一页重头查看（PageView 无限页 + 取模显示）。
/// - 竖看（连续滚动，随时切换）：全部页竖排 fit 宽度，滚轮/拖动连续滚动；
///   **滚到底继续滚 → 回第一页重头看**（overscroll 累积阈值跳顶）。
///   缩放（2026-11-30）：列表项宽度 = 视口宽 × 比例（不走矩阵 Transform
///   ——那会让滚动区与视觉错位），纵向仍是 ListView 原生滚动，横向溢出
///   靠平移看；比例与横向平移存 _matrix（与横看同源：指示/复位共用）。
/// - 缩放：Ctrl+滚轮（**锚光标位置**）/ 双指捏合（锚指间）/ 双击
///   （2.5x 锚点击位置 ↔ 复位）。Ctrl+滚轮经 PointerSignalResolver 抢占
///   ——否则竖看的 ListView 同时收到滚轮信号照常滚动。
/// - 平移：缩放态单指/鼠标拖动，clamp 到内容边界（竖看只取横向位移）。
/// - 单击：上报 onToggleImmersive（页面层隐藏/恢复顶部标题栏）。
/// - gpxSourceText：源文件文本模式（单页等宽文本；滚轮滚动、拖动平移、复制按钮）。
enum _ViewMode { paged, scroll }

class SourceViewer extends StatefulWidget {
  const SourceViewer({
    super.key,
    required this.pagePngs,
    this.gpxSourceText,
    this.onToggleImmersive,
    this.darkTone = DarkScoreTone.invert,
    this.darkSoftBrightness = darkSoftBrightnessDefault,
    this.allowToneControl = false,
    this.onDarkToneChanged,
    this.onDarkSoftBrightnessChanged,
    this.onResetDarkTone,
  });
  final List<File> pagePngs;

  /// 单击查看区回调（切换应用内沉浸态：隐藏/恢复顶部标题栏）。
  final VoidCallback? onToggleImmersive;

  /// gpx 源文件文本（非空 = 文本查看模式：单页、无翻页控件）。
  final String? gpxSourceText;

  /// 当前生效的深色护眼档位与柔光亮度（由页面计算后传入）。
  final DarkScoreTone darkTone;
  final double darkSoftBrightness;

  /// 是否显示右下角单曲护眼调节入口（全局开关打开才为 true）。
  final bool allowToneControl;

  /// 单曲档位循环切换、柔光亮度拖动、恢复全局的回调。
  final ValueChanged<DarkScoreTone>? onDarkToneChanged;
  final ValueChanged<double>? onDarkSoftBrightnessChanged;
  final VoidCallback? onResetDarkTone;

  /// 变换节点 key（widget 测试定位本组件的缩放矩阵用；框架树里还有
  /// 其他 Transform，find.byType 会误取）。
  static const transformKey = ValueKey('sourceViewerTransform');

  @override
  State<SourceViewer> createState() => SourceViewerState();
}

class SourceViewerState extends State<SourceViewer>
    with SingleTickerProviderStateMixin {
  static const double _minScale = 1;
  static const double _maxScale = 6;
  static const double _doubleTapScale = 2.5;
  static const double _flickVelocity = 350; // px/s，甩动翻页阈值
  static const double _loopOverscroll = 260; // 竖看到底继续滚的回顶阈值（px）
  static const int _pageBase = 100000; // 无限 PageView 的起始偏移（防负页）

  late final PageController _controller;
  late final ScrollController _scroll;

  // —— 竖看当前页号（2026-12-09 用户反馈"竖排页号永远显示 1/总页数"）——
  // 页号此前只在横看翻页时更新，竖看的连续滚动没有任何地方更新它。
  // 当前页 = 视口里露出最多的一页。直接读列表的渲染结果：每页高度取决于
  // 图片自身宽高比（随解码进度、缩放变化），不能按固定高度估算；列表只
  // 构建视口附近的页，没构建的页不在视口里，不参与比较。
  final GlobalKey _listKey = GlobalKey(); // 竖看列表：当前页号从它的渲染结果读
  bool _scrollPageCheckQueued = false;
  late final AnimationController _matrixAnim; // 双击缩放/复位的补间
  Animation<Matrix4>? _matrixTween;
  int _index = 0;
  _ViewMode _mode = _ViewMode.paged; // 横看/竖看（随时切换）
  bool _softOpen = false; // 柔光亮度浮动条展开态（无全局遮罩）
  bool _dismissedSoftOnTap = false; // 这次按下只收浮动条，不再切沉浸态
  double _loopAccum = 0; // 竖看到底后继续滚动的累积量
  // 循环回绕轻提醒（2026-11-27 用户需求）：横看末页翻下一页回第一页、
  // 竖看滚到底回顶——左上角小胶囊 1s 自动消失（替代竖看旧 SnackBar：
  // 标准底栏横贯全宽观感过大、进出动画拖长显示）。
  bool _loopHint = false;
  String _loopHintText = '已回到第一页';
  Timer? _loopHintTimer;

  void _showLoopHint([String text = '已回到第一页']) {
    _loopHintTimer?.cancel();
    setState(() {
      _loopHintText = text;
      _loopHint = true;
    });
    _loopHintTimer = Timer(const Duration(seconds: 1), () {
      if (mounted) setState(() => _loopHint = false);
    });
  }
  // 当前页变换（p' = p·s + t）；翻页复位 identity——主流看图翻页回开头。
  Matrix4 _matrix = Matrix4.identity();

  // 原始 pointer 事件追踪：Listener 不参与手势竞技场、收到全部事件；
  // PageView 物理 NeverScrollable 后其 Scrollable 不注册滚轮（shouldAcceptUserOffset
  // false 早退），滚轮独享；按钮是 Stack 兄弟节点、命中优先，tap 不进拖动。
  final Map<int, Offset> _pointers = {}; // pointerId → 最近位置（悬停不追踪）
  // 翻页拖动（非缩放态横拖 → jumpTo 驱动 + 简易甩动速度）。
  double? _pageDragStartOffset;
  Offset? _pageDragStartPos;
  Offset? _pageDragLastPos;
  Duration _pageDragLastTime = Duration.zero;
  double _pageDragVelocity = 0;
  // 平移（缩放态拖动 / 文本模式拖动）。
  Matrix4? _panStartMatrix;
  Offset? _panStartPos;
  // 竖看缩放态拖动起始：指针 y 与列表滚动位（纵向位移 → jumpTo）。
  double? _scrollDragStart;
  double? _scrollDragPixels;
  // 双指捏合起始（span/focal/矩阵快照）。
  double? _pinchStartSpan;
  Offset? _pinchStartFocal;
  Matrix4? _pinchStartMatrix;

  final GlobalKey _textKey = GlobalKey(); // 文本内容实测尺寸（clamp 用）

  bool get _isTextMode => widget.gpxSourceText != null;
  int get _pageCount => widget.pagePngs.length;
  bool get _zoomed => _matrix.getMaxScaleOnAxis() > _minScale + 0.001;

  /// 当前缩放比例（竖看列表项宽度 = 视口宽 × 比例）。
  double get _zoom => _matrix.getMaxScaleOnAxis();

  bool get _isScrollMode => _mode == _ViewMode.scroll && !_isTextMode;

  @override
  void initState() {
    super.initState();
    _controller = PageController(initialPage: _pageBase);
    _scroll = ScrollController();
    _matrixAnim = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 180))
      ..addListener(() {
        if (_matrixTween != null) {
          setState(() => _matrix = _matrixTween!.value);
        }
      });
    // 首图宽高比：未解码页的占位高度（各页解码后回填自己的比例）。
    if (widget.pagePngs.isNotEmpty) _rememberAspect(0);
  }

  @override
  void dispose() {
    _loopHintTimer?.cancel();
    _controller.dispose();
    _scroll.dispose();
    _matrixAnim.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant SourceViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_softOpen &&
        (widget.darkTone != DarkScoreTone.soft ||
            !widget.allowToneControl)) {
      _softOpen = false;
    }
  }

  /// 统一页图渲染：深色模式且非原色时套 ColorFiltered（竖看 / 横看共用）。
  Widget _renderPageImage(int i, {BoxFit fit = BoxFit.contain, bool dark = false}) {
    final image = Image.file(widget.pagePngs[i], fit: fit);
    if (!dark) return image;
    final matrix = darkScoreMatrix(widget.darkTone, widget.darkSoftBrightness);
    if (matrix == null) return image;
    return ColorFiltered(colorFilter: ColorFilter.matrix(matrix), child: image);
  }

  // ---- 矩阵工具（p' = p·s + t 复合；translate 在前 scale 在后）----

  Matrix4 _compose(Offset t, double s) => Matrix4.identity()
    ..translateByDouble(t.dx, t.dy, 0, 1)
    ..scaleByDouble(s, s, s, 1);

  Offset _translation(Matrix4 m) {
    final v = m.getTranslation();
    return Offset(v.x, v.y);
  }

  double _clampD(double v, double lo, double hi) =>
      v < lo ? lo : (v > hi ? hi : v);

  /// 平移 clamp 到内容边界（content 缺省 = 视口尺寸，页图 letterbox 也算内容）。
  Offset _clampT(Offset t, double s, Size vp, {Size? content}) {
    final cw = content?.width ?? vp.width;
    final ch = content?.height ?? vp.height;
    return Offset(
      _clampD(t.dx, math.min(0, vp.width - cw * s), 0),
      _clampD(t.dy, math.min(0, vp.height - ch * s), 0),
    );
  }

  /// 以锚点（视口坐标）缩放：锚点下的内容点保持不动。
  Matrix4 _zoomedMatrix(Matrix4 from, double scale, Offset anchor, Size vp,
      {Size? content}) {
    final s = from.getMaxScaleOnAxis();
    final t = _translation(from);
    final c = Offset((anchor.dx - t.dx) / s, (anchor.dy - t.dy) / s);
    return _compose(
        _clampT(Offset(anchor.dx - c.dx * scale, anchor.dy - c.dy * scale),
            scale, vp,
            content: content),
        scale);
  }

  Matrix4 _pannedMatrix(Matrix4 from, Offset delta, Size vp, {Size? content}) {
    final s = from.getMaxScaleOnAxis();
    final t = _translation(from);
    return _compose(
        _clampT(Offset(t.dx + delta.dx, t.dy + delta.dy), s, vp,
            content: content),
        s);
  }

  void _animateMatrix(Matrix4 target) {
    _matrixTween =
        Matrix4Tween(begin: _matrix, end: target).animate(CurvedAnimation(
            parent: _matrixAnim, curve: Curves.easeOutCubic));
    _matrixAnim
      ..reset()
      ..forward();
  }

  // ---- 指针分派 ----

  Size get _viewport => context.size ?? Size.zero;
  Size? get _textContentSize => _textKey.currentContext?.size;

  /// 两个追踪指针的间距/中点（捏合用）。
  double _span() {
    final it = _pointers.values.iterator..moveNext();
    final a = it.current;
    it.moveNext();
    return (it.current - a).distance;
  }

  Offset _focal() {
    final it = _pointers.values.iterator..moveNext();
    final a = it.current;
    it.moveNext();
    return Offset((a.dx + it.current.dx) / 2, (a.dy + it.current.dy) / 2);
  }

  /// 单指起始：页模式非缩放态 → 翻页拖动；竖看**未缩放**交给 ListView
  /// 原生滚动（不做矩阵平移，避免与滚动竞争）；竖看**已缩放** → 记
  /// 平移起点（横向位移平移、纵向位移驱动列表滚动——见 _onPointerMove，
  /// 鼠标拖动纵向也不丢：Flutter 桌面鼠标不在 dragDevices）；缩放态 /
  /// 文本模式 → 平移。
  void _beginDrag(Offset pos, Duration timeStamp) {
    if (_isScrollMode && !_zoomed) return;
    if (!_isTextMode && !_zoomed && !_isScrollMode) {
      // 单页不循环：不让触摸拖动在无限 PageView 上滑动（单页禁止来回滚动）。
      if (_pageCount <= 1) {
        _pageDragStartOffset = null;
        _pageDragStartPos = null;
        return;
      }
      final pos0 = _controller.position;
      _pageDragStartOffset = pos0.hasContentDimensions ? pos0.pixels : null;
      _pageDragStartPos = pos;
      _pageDragLastPos = pos;
      _pageDragLastTime = timeStamp;
      _pageDragVelocity = 0;
    } else {
      _pageDragStartOffset = null;
      _panStartMatrix = _matrix;
      _panStartPos = pos;
      if (_isScrollMode) {
        _scrollDragStart = pos.dy;
        _scrollDragPixels = _scroll.hasClients &&
                _scroll.position.hasContentDimensions
            ? _scroll.position.pixels
            : 0;
      }
    }
  }

  void _onPointerDown(PointerDownEvent e) {
    _matrixAnim.stop();
    if (_softOpen) {
      // 点谱面任意位置先收起柔光浮动条，且这次单击不切沉浸态。
      _dismissedSoftOnTap = true;
      setState(() => _softOpen = false);
    } else {
      _dismissedSoftOnTap = false;
    }
    _pointers[e.pointer] = e.localPosition;
    if (_pointers.length == 2) {
      // 进入捏合：翻页/平移让位，快照指间与矩阵
      _pageDragStartOffset = null;
      _panStartMatrix = null;
      _pinchStartSpan = _span();
      _pinchStartFocal = _focal();
      _pinchStartMatrix = _matrix;
    } else if (_pointers.length == 1) {
      _beginDrag(e.localPosition, e.timeStamp);
    }
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return; // 鼠标悬停（无按下）不追踪
    final prev = _pointers[e.pointer]!;
    _pointers[e.pointer] = e.localPosition;
    final vp = _viewport;
    if (vp == Size.zero) return;

    // 竖看触屏越界继续拉 → 累积循环翻页（iOS 弹性物理不发
    // OverscrollNotification，且桌面滚轮走 _onPointerSignal，这里只处理
    // 单指触摸、未缩放态）。到底继续上拉回第一页；到顶继续下拉跳末页。
    if (_isScrollMode &&
        !_zoomed &&
        _pointers.length == 1 &&
        _pageCount > 1 &&
        e.kind == PointerDeviceKind.touch &&
        _scroll.hasClients) {
      final pos = _scroll.position;
      final dy = e.localPosition.dy - prev.dy; // >0 手指下移
      if (pos.hasContentDimensions) {
        if (pos.pixels >= pos.maxScrollExtent - 1 && dy < 0) {
          _loopAccum += -dy;
          if (_loopAccum >= _loopOverscroll) {
            _loopAccum = 0;
            _scroll.jumpTo(pos.minScrollExtent);
            _showLoopHint();
          }
        } else if (pos.pixels <= pos.minScrollExtent + 1 && dy > 0) {
          _loopAccum += dy;
          if (_loopAccum >= _loopOverscroll) {
            _loopAccum = 0;
            _scroll.jumpTo(pos.maxScrollExtent);
            _showLoopHint('已到最后一页');
          }
        } else {
          _loopAccum = 0;
        }
      }
    }

    if (_pinchStartMatrix != null && _pointers.length >= 2) {
      // 捏合：起始 focal 的内容点跟随当前指间（缩放+平移一并完成）
      final s0 = _pinchStartMatrix!.getMaxScaleOnAxis();
      final t0 = _translation(_pinchStartMatrix!);
      final ratio = _pinchStartSpan! > 0 ? _span() / _pinchStartSpan! : 1.0;
      final s = _clampD(s0 * ratio, _minScale, _maxScale);
      final c = Offset((_pinchStartFocal!.dx - t0.dx) / s0,
          (_pinchStartFocal!.dy - t0.dy) / s0);
      final f = _focal();
      setState(() {
        _matrix = _isScrollMode
            // 竖看：只有横向平移（纵向归 ListView 滚动），ty 恒 0。
            ? _compose(_clampScrollT(Offset(f.dx - c.dx * s, 0), s, vp), s)
            : _compose(
                _clampT(Offset(f.dx - c.dx * s, f.dy - c.dy * s), s, vp,
                    content: _isTextMode ? _textContentSize : null),
                s);
      });
    } else if (_pageDragStartOffset != null && _pageDragStartPos != null) {
      // 非缩放态横拖 → 驱动翻页（jumpTo，物理关闭；无限页无边界 clamp）
      final pos0 = _controller.position;
      if (!pos0.hasContentDimensions) return;
      pos0.jumpTo(_pageDragStartOffset! -
          (e.localPosition.dx - _pageDragStartPos!.dx));
      // 简易甩动速度（低通平滑）：offset 增速，向左拖为正 → 下一页
      final dt = (e.timeStamp - _pageDragLastTime).inMicroseconds / 1e6;
      if (dt > 0) {
        final v = -(e.localPosition.dx - _pageDragLastPos!.dx) / dt;
        _pageDragVelocity = _pageDragVelocity * 0.6 + v * 0.4;
      }
      _pageDragLastPos = e.localPosition;
      _pageDragLastTime = e.timeStamp;
    } else if (_panStartMatrix != null && _panStartPos != null) {
      // 缩放态 / 文本模式拖动 → 平移（以按下点为锚整体跟随）
      final s = _panStartMatrix!.getMaxScaleOnAxis();
      final t0 = _translation(_panStartMatrix!);
      final delta = e.localPosition - _panStartPos!;
      if (_isScrollMode) {
        // 竖看缩放态：横向位移平移（ty 恒 0）；**纵向位移驱动列表
        // 滚动**——手指拖动由 ListView 识别器管，但鼠标拖动 Flutter
        // 桌面默认不进 dragDevices（只能滚轮），这里直接像素级跟随
        //（jumpTo，无惯性），鼠标/触摸统一行为（2026-11-30 用户实测：
        // 放大后鼠标拖动只有左右在动）。
        final dy = _scrollDragStart! - e.localPosition.dy;
        if (dy != 0 && _scroll.hasClients) {
          final pos = _scroll.position;
          if (pos.hasContentDimensions) {
            pos.jumpTo(_clampD(
                _scrollDragPixels! + dy, 0, pos.maxScrollExtent));
          }
        }
        setState(() {
          _matrix = _compose(
              _clampScrollT(Offset(t0.dx + delta.dx, 0), s, vp), s);
        });
      } else {
        setState(() {
          _matrix = _compose(
              _clampT(Offset(t0.dx + delta.dx, t0.dy + delta.dy), s, vp,
                  content: _isTextMode ? _textContentSize : null),
              s);
        });
      }
    }
  }

  /// 竖看缩放态的横向平移夹取：内容宽 = 视口宽 × 比例（列表项宽度），
  /// 可左移到右缘贴齐；未溢出时锁 0。
  Offset _clampScrollT(Offset t, double s, Size vp) =>
      Offset(_clampD(t.dx, math.min(0, vp.width - vp.width * s), 0), 0);

  void _endPointer(PointerEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.length == 1) {
      // 捏合剩单指 → 按当前态重锚定（未缩放回翻页拖动、已缩放转平移）
      _pinchStartMatrix = null;
      _beginDrag(_pointers.values.first, e.timeStamp);
      return;
    }
    if (_pointers.isNotEmpty) return;
    // 全部抬起
    if (_isScrollMode) _loopAccum = 0;
    _panStartMatrix = null;
    _panStartPos = null;
    _scrollDragStart = null;
    _scrollDragPixels = null;
    _pinchStartMatrix = null;
    if (_pageDragStartOffset != null) {
      _pageDragStartOffset = null;
      _pageDragStartPos = null;
      _settlePage();
    }
    // 缩放掉回 1：页模式 snap 回 identity；文本模式保留滚动位（ty 即滚动），
    // 只按 s=1 重新 clamp；竖看缩放不走矩阵动画，直接归 identity。
    if (_matrix.getMaxScaleOnAxis() <= _minScale + 0.001) {
      if (_isTextMode) {
        final vp = _viewport;
        if (vp != Size.zero) {
          setState(() {
            _matrix = _compose(
                _clampT(_translation(_matrix), 1, vp,
                    content: _textContentSize),
                1);
          });
        }
      } else if (_isScrollMode) {
        if (_matrix != Matrix4.identity()) {
          setState(() => _matrix = Matrix4.identity());
        }
      } else if (_matrix != Matrix4.identity()) {
        _animateMatrix(Matrix4.identity());
      }
    }
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final delta = event.scrollDelta;
    final d = delta.dy != 0 ? delta.dy : delta.dx; // 横向滚轮（触控板横扫）同翻页
    if (d == 0) return;
    final vp = _viewport;
    if (vp == Size.zero) return;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    if (ctrl) {
      // Ctrl+滚轮缩放（2026-11-30 改锚**光标位置**——局部放大：旧版固定
      // 视口中心；localPosition 即滚轮时的光标点）。
      // **必须抢占滚轮信号**（2026-11-30 用户报"竖排 Ctrl+滚轮放大时
      // 还在上下翻图"）：Listener 的 onPointerSignal 不消费事件，ListView
      // 的 Scrollable 也监听同一信号 → 缩放的同时照常滚动。经
      // PointerSignalResolver 登记后胜出，输家（Scrollable）不再收到。
      GestureBinding.instance.pointerSignalResolver.register(event, (e) {
        // 翻页动画竞态（2026-11-30 用户实测"Ctrl+滚轮概率失效"）：普通
        // 滚轮翻页的 250ms 动画进行中 Ctrl+滚轮缩放 → 缩放先生效、动画
        // 随后 onPageChanged 把矩阵复位回 100% → 缩放看起来失效。打断
        // 方式：jump 对齐最近页——onPageChanged 同步触发复位，之后本回
        // 调的缩放基于复位后的矩阵，最终态=缩放 ✔。
        if (!_isScrollMode && !_isTextMode && _controller.hasClients) {
          final page = _controller.page?.round();
          if (page != null && (_controller.page! - page).abs() > 0.01) {
            _controller.jumpTo(page.toDouble());
          }
        }
        final s = _matrix.getMaxScaleOnAxis();
        final next =
            _clampD(s + (d > 0 ? -0.1 : 0.1), _minScale, _maxScale);
        _matrixAnim.stop();
        setState(() {
          _matrix = _isScrollMode
              ? _zoomedScrollMatrix(_matrix, next, event.localPosition, vp)
              : _zoomedMatrix(_matrix, next, event.localPosition, vp,
                  content: _isTextMode ? _textContentSize : null);
        });
      });
      return;
    }
    _matrixAnim.stop();
    if (_isScrollMode) {
      // 竖看（含缩放态）：滚轮交给内层 ListView 纵向滚动（放大后往下
      // 看的正道）；此处只处理**到底循环**——已在最大滚动位仍向下滚
      // → 累积超过阈值回第一页。单页曲谱不做循环（2026-12-15 用户定：
      // 只有一张图时禁止来回滚动；放大缩小平移照常）。
      if (_pageCount > 1 &&
          _scroll.hasClients &&
          _scroll.position.pixels >=
              _scroll.position.maxScrollExtent - 2 &&
          d > 0) {
        _loopAccum += d;
        if (_loopAccum >= _loopOverscroll) {
          _loopAccum = 0;
          _scroll.jumpTo(0);
          _showLoopHint();
        }
      } else {
        _loopAccum = 0;
      }
    } else if (_isTextMode || _zoomed) {
      // 文本模式 / 页模式缩放态：滚轮垂直平移（缩放态翻页锁定）
      final content = _isTextMode ? _textContentSize : null;
      setState(() {
        _matrix = _pannedMatrix(_matrix, Offset(0, -d), vp, content: content);
      });
    } else if (_pageCount > 1) {
      _go(d > 0 ? 1 : -1); // 下/右滚 = 下一页（多页才翻；单页滚轮不响应）
    }
  }

  /// 竖看列表项内的 Ctrl+滚轮缩放抢占（2026-11-30 定论修复）。
  ///
  /// Flutter 命中路径是**内→外**（hitTest 先递归子级、再 add 自身），
  /// 滚轮信号仲裁"先登记者赢"——ListView 的 Scrollable 监听层比外层
  /// Listener 深、**先登记**，只要列表在滚动方向有空间就抢走 Ctrl+滚轮
  /// 照常滚动（2026-11-30 用户实测：列表中部 Ctrl+滚轮只滚动不缩放）。
  /// 此前用 _CtrlYieldPhysics（shouldAcceptUserOffset 在 Ctrl 时返回
  /// false）让内层不登记——滚轮是修好了，但该方法同时被
  /// applyNewDimensions→setCanDrag 引用：Ctrl+滚轮缩放当帧（Ctrl 仍
  /// 按住）layout 会 setCanDrag(false) **把拖动识别器永久清空**（松开
  /// Ctrl 后不再有内容尺寸变化来恢复），放大后手指拖动从此不滚。
  ///
  /// 现在把抢占 Listener 放进**每个列表项**——比 Scrollable 的监听层
  /// 更深，Ctrl+滚轮先登记先赢；physics 不再撒谎，拖动识别器恒在。
  /// （列表下方空白处命中不到 item 时由外层 _onPointerSignal 的 Ctrl
  /// 分支兜底，两处缩放逻辑一致。）
  void _onItemPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (!HardwareKeyboard.instance.isControlPressed) return;
    final root = context.findRenderObject();
    if (root is! RenderBox) return;
    final vp = root.size;
    if (vp == Size.zero) return;
    final delta = event.scrollDelta;
    final d = delta.dy != 0 ? delta.dy : delta.dx;
    if (d == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (e) {
      final s = _matrix.getMaxScaleOnAxis();
      final next = _clampD(s + (d > 0 ? -0.1 : 0.1), _minScale, _maxScale);
      _matrixAnim.stop();
      setState(() {
        _matrix = _zoomedScrollMatrix(
            _matrix, next, root.globalToLocal(event.position), vp);
      });
    });
  }

  /// 竖看缩放（2026-11-30 用户报"竖排 Ctrl+滚轮只有数字变化"）：竖看
  /// 内容是 ListView 画的、不走矩阵 Transform——矩阵此前只改了底栏
  /// 百分比。竖看的缩放态只存两样：比例 s 与**横向**平移 tx（纵向由
  /// ListView 滚动管，ty 恒 0）。以光标 x 为横向锚：光标下的内容点
  /// 放大后仍在光标处；tx 夹到溢出范围（未溢出锁 0）。
  Matrix4 _zoomedScrollMatrix(
      Matrix4 from, double scale, Offset anchor, Size vp) {
    final s0 = from.getMaxScaleOnAxis();
    final t0 = _translation(from);
    // 光标下的内容点（未缩放坐标系，单位 = 视口宽的比例）。
    final cx = (anchor.dx - t0.dx) / s0;
    final tx = anchor.dx - cx * scale;
    return _compose(_clampScrollT(Offset(tx, 0), scale, vp), scale);
  }

  /// 双击位置（onDoubleTapDown 记录）：缩放锚点——**点击哪里放大哪里**
  /// （2026-11-30 用户需求"局部放大"：旧版固定视口中心，想看的局部
  /// 放大后反而不在视野）。
  Offset? _doubleTapPos;

  void _onDoubleTapDown(TapDownDetails d) => _doubleTapPos = d.localPosition;

  void _onDoubleTap() {
    final vp = _viewport;
    if (vp == Size.zero) return;
    _matrixAnim.stop();
    final anchor = _doubleTapPos ?? Offset(vp.width / 2, vp.height / 2);
    if (_zoomed) {
      // 竖看缩放态的矩阵 ty 恒 0、tx 可非 0：直接归 identity（无补间
      // ——竖看缩放不走矩阵动画，列表项宽度随比例即时变化）。
      if (_isScrollMode) {
        setState(() => _matrix = Matrix4.identity());
      } else {
        _animateMatrix(Matrix4.identity());
      }
    } else if (_isScrollMode) {
      setState(() {
        _matrix = _zoomedScrollMatrix(_matrix, _doubleTapScale, anchor, vp);
      });
    } else {
      // 2.5x 锚在双击位置（_zoomedMatrix：锚点处内容点保持在原屏幕位）。
      _animateMatrix(_zoomedMatrix(_matrix, _doubleTapScale, anchor, vp));
    }
  }

  /// 当前缩放比例（百分比，取整）——缩放指示用。
  int get _zoomPercent =>
      (_matrix.getMaxScaleOnAxis() * 100).round();

  /// 一键复位到 100%（2026-11-30 用户需求）：页模式 snap 回 identity
  ///（翻页复位同款补间）；文本模式保留滚动位、只把比例归 1。
  void _resetZoom() {
    _matrixAnim.stop();
    if (_isTextMode) {
      final vp = _viewport;
      if (vp == Size.zero) return;
      setState(() {
        _matrix = _compose(
            _clampT(_translation(_matrix), 1, vp, content: _textContentSize),
            1);
      });
    } else if (_isScrollMode) {
      // 竖看缩放不走矩阵动画：直接归 identity（列表项宽度回视口宽）。
      setState(() => _matrix = Matrix4.identity());
    } else {
      _animateMatrix(Matrix4.identity());
    }
  }

  /// 沉浸态切换（2026-11-30 用户需求"单击全屏"= **应用内全屏**：隐藏
  /// 顶部标题栏、谱面撑满——不是窗口最大化，首轮理解错已改）。页面层
  /// 持有沉浸态（AppBar 归它管），查看器只上报点击。
  void _onSingleTap() {
    if (_dismissedSoftOnTap) {
      _dismissedSoftOnTap = false;
      return;
    }
    widget.onToggleImmersive?.call();
  }

  /// 单曲档位循环：反色 → 柔光 → 原色 → 反色；切换时收起浮动条。
  void _cycleDarkTone() {
    final next = widget.darkTone.next;
    if (_softOpen) setState(() => _softOpen = false);
    widget.onDarkToneChanged?.call(next);
  }

  void _toggleSoftPopover() => setState(() => _softOpen = !_softOpen);

  void _resetDarkTone() {
    if (_softOpen) setState(() => _softOpen = false);
    widget.onResetDarkTone?.call();
  }

  // ---- 翻页（横看 · 无限循环）----

  /// 逐页翻（滚轮/按钮共用）；快速连滚按当前动画目标累加（page 取整）。
  void _go(int delta) {
    if (_pageCount == 0 || !_controller.hasClients) return;
    final page = _controller.page;
    _animateToPage((page?.round() ?? _pageBase) + delta); // 无 clamp = 循环
  }

  /// 外部翻页通道（V1.4 3.4 快捷键：PDF/图片谱 ←/→/PageUp/PageDown）。
  /// 横看走与滚轮同一路径（循环翻页）；竖看按一页高滚动（clamp 到边界）。
  void turnPage(int delta) {
    if (_pageCount == 0) return;
    if (_isScrollMode) {
      if (!_scroll.hasClients) return;
      final pos = _scroll.position;
      if (!pos.hasContentDimensions) return;
      final target =
          _clampD(_scroll.offset + delta * _pageHeight, 0, pos.maxScrollExtent);
      _scroll.animateTo(target,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOutCubic);
      return;
    }
    _go(delta);
  }

  void _animateToPage(int page) {
    if (_pageCount == 0 || !_controller.hasClients) return;
    _controller.animateToPage(page,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic);
  }

  /// 拖动结束归位：快甩顺速度方向翻一页，慢拖四舍五入对齐。
  void _settlePage() {
    final pos0 = _controller.position;
    if (!pos0.hasContentDimensions) return;
    final vpW = pos0.viewportDimension;
    if (vpW <= 0) return;
    final current = pos0.pixels / vpW;
    final target = _pageDragVelocity.abs() > _flickVelocity
        ? (_pageDragVelocity > 0 ? current.floor() + 1 : current.floor())
        : current.round();
    _animateToPage(target);
  }

  // ---- 文本模式 ----

  Future<void> _copySource() async {
    final text = widget.gpxSourceText;
    if (text == null) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      showTip(context, Text('已复制源文件全文'));
    }
  }

  /// 横看 ↔ 竖看切换：保留当前页（竖看跳到当前页顶部，页高按首图
  /// 宽高比估算）。
  void _toggleMode() {
    setState(() {
      _softOpen = false;
      // 横看矩阵的 ty 是纵向平移，对竖看无意义（纵向归 ListView 滚动）
      // ——切换模式时复位缩放，避免带着错误的平移进入另一模式。
      _matrixTween = null;
      _matrixAnim.reset();
      _matrix = Matrix4.identity();
      if (_mode == _ViewMode.paged) {
        _mode = _ViewMode.scroll;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_scroll.hasClients) return;
          _scroll.jumpTo(math.max(0, _index * _pageHeight - 8));
        });
      } else {
        _mode = _ViewMode.paged;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_controller.hasClients) return;
          _controller.jumpTo((_pageBase + _index).toDouble());
        });
      }
    });
  }

  final Map<int, double> _aspectCache = {}; // 每页宽高比（解码后回填）
  final Set<int> _aspectRequested = {};

  /// 解码后记下该页自己的宽高比（与 Image 共享同一次解码，不额外解码）。
  void _rememberAspect(int i) {
    if (_aspectRequested.contains(i)) return;
    _aspectRequested.add(i);
    final stream = Image.file(widget.pagePngs[i])
        .image
        .resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener((info, _) {
      final w = info.image.width, h = info.image.height;
      if (w > 0 && h > 0 && mounted && _aspectCache[i] != w / h) {
        // 命中缓存时回调是同步的，可能正处在 build 里：推到帧后再重建。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() => _aspectCache[i] = w / h);
        });
      }
      stream.removeListener(listener);
    });
    stream.addListener(listener);
  }

  /// 竖看列表项：按该页自己的宽高比定高；未解码的页先用首图比例占位
  /// （避免高度为 0 导致跳到末页被夹短），解码后回填真实比例——混排不同
  /// 尺寸的图片时不会画到相邻页或留下空白。
  Widget _aspectItem(int i, bool dark) {
    _rememberAspect(i);
    final aspect = _aspectCache[i] ?? _aspectCache[0];
    final image = _renderPageImage(i, fit: BoxFit.fitWidth, dark: dark);
    return aspect == null
        ? image
        : AspectRatio(aspectRatio: aspect, child: image);
  }

  /// 竖看模式下单页渲染高度（视口宽 ÷ 当前页宽高比；比例未载入时按视口高兜底）。
  double get _pageHeight {
    final vp = _viewport;
    if (vp == Size.zero) return 400;
    final a = _aspectCache[_index] ?? _aspectCache[0];
    if (a != null && a > 0) {
      return vp.width / a;
    }
    return vp.height;
  }

  /// 竖看当前页 = 视口里露出最多的一页（取每个已构建列表项与视口的纵向
  /// 交集，最大者为当前页）。
  void _updateScrollPage() {
    if (!mounted || !_isScrollMode) return;
    final list = _listKey.currentContext?.findRenderObject();
    if (list is! RenderBox || !list.attached || !list.hasSize) return;
    if (!_scroll.hasClients) return;
    // 视口纵向范围：滚动位 → 滚动位 + 视口高（滚动空间坐标，不用屏幕
    // 坐标——sliver 子项的坐标换算不含滚动偏移，不可靠）。
    final viewTop = _scroll.offset;
    final viewBottom = viewTop + list.size.height;
    var best = -1;
    var bestVisible = 0.0;
    void visit(RenderObject node) {
      if (node is RenderSliverMultiBoxAdaptor) {
        node.visitChildren((child) {
          final box = child as RenderBox;
          final data = box.parentData as SliverMultiBoxAdaptorParentData;
          final index = data.index;
          if (index == null) return;
          // 列表项在滚动空间里的位置（layoutOffset）与高度。
          final itemTop = data.layoutOffset ?? 0;
          final itemBottom = itemTop + box.size.height;
          final visible = math.min(itemBottom, viewBottom) -
              math.max(itemTop, viewTop);
          if (visible > bestVisible) {
            bestVisible = visible;
            best = index;
          }
        });
        return;
      }
      node.visitChildren(visit);
    }

    visit(list);
    if (best >= 0 && best != _index) setState(() => _index = best);
  }

  /// 滚动位置变了：等这一帧布局完成后再判定当前页。
  void _scheduleScrollPageCheck() {
    if (_scrollPageCheckQueued) return;
    _scrollPageCheckQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollPageCheckQueued = false;
      _updateScrollPage();
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final dark = identical(p, darkPalette);
    if (_isTextMode) return _buildTextMode(p);
    if (_pageCount == 0) {
      return Center(child: Text('没有页图', style: TextStyle(color: p.muted)));
    }
    final multi = _pageCount > 1;
    return Stack(children: [
      Positioned.fill(
        child: _isScrollMode
            ? GestureDetector(
                // 竖看单击切换沉浸态（页模式在 item 的 GestureDetector，
                // 竖看无逐页手势树——外包一层；tap 与 ListView 滚动由竞技
                // 场区分：无位移的点击才触发）。
                behavior: HitTestBehavior.opaque,
                // 竖看的手势树没有逐页 GestureDetector（页模式在 item 里）
                //——单击切沉浸态、双击缩放/复位都在这层接（2026-11-30
                // 用户实测：竖看放大后双击没反应——此前只接了 onTap，
                // 双击手势没注册）。
                onDoubleTapDown: _onDoubleTapDown,
                onDoubleTap: _onDoubleTap,
                onTap: _onSingleTap,
                child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  // 竖看到底后继续滚（边界内 overscroll 通知）→ 累积回顶。
                  // 滚轮路径走这里；触摸拖动在 _onPointerMove 里自己累积
                  //（弹性物理不发此通知），避免双计。单页不循环。
                  if (n is OverscrollNotification &&
                      n.overscroll > 0 &&
                      _pageCount > 1 &&
                      _pointers.isEmpty) {
                    _loopAccum += n.overscroll;
                    if (_loopAccum >= _loopOverscroll) {
                      _loopAccum = 0;
                      _scroll.jumpTo(0);
                      _showLoopHint();
                    }
                  } else if (n is ScrollUpdateNotification) {
                    // iOS 弹性物理越界时 pixels 越出范围、每个小步都发
                    // ScrollUpdateNotification（Clamping 越界不改 pixels
                    // 不发）；越界期间累积归 _onPointerMove 触屏越界分支管，
                    // 不能清零，否则真机竖看循环永不触发。
                    final m = n.metrics;
                    final outOfRange = m.pixels > m.maxScrollExtent ||
                        m.pixels < m.minScrollExtent;
                    if (_pointers.isEmpty || !outOfRange) _loopAccum = 0;
                    _scheduleScrollPageCheck(); // 页号跟随滚动位置（12-09 用户反馈）
                  }
                  return false;
                },
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: _onPointerDown,
                  onPointerMove: _onPointerMove,
                  onPointerUp: _endPointer,
                  onPointerCancel: _endPointer,
                  onPointerSignal: _onPointerSignal,
                  // 竖看缩放（2026-11-30 用户报"竖排 Ctrl+滚轮只有数字
                  // 变化"）：竖看内容是 ListView 画的，不走矩阵 Transform
                  // ——矩阵只改了底栏百分比。这里不用矩阵包 ListView
                  //（Transform 不改布局尺寸，滚动区与视觉错位、命中也
                  // 偏）：改为**列表项宽度 = 视口宽 × 比例**，图片按宽
                  // 适配后自然变高，纵向继续走 ListView 原生滚动（惯性
                  // 免费）；横向溢出用平移位移看。缩放比例/平移仍存
                  // _matrix（与横看同源：指示、复位、双击、捏合共用）。
                  // 视口宽取自 LayoutBuilder 约束（context.size 在 build
                  // 期间不可读——"Cannot get size during build"）。
                  // 结构要点（2026-11-30 探针实证，三轮试错）：
                  // ① 列表项要宽于视口 → 须用 OverflowBox **只放开宽度**
                  //    约束（Align 的松约束最大值仍是父宽，SizedBox 被夹
                  //    回视口宽）；**高度约束必须保持视口高**——连高度
                  //    一起放开会把 ListView 撑成无限高、无可滚动距离。
                  // ② 列表高度有限时图片仍须等解码完成才有确定高度
                  //    （fitWidth 无限约束解不出，需真实解码回调重布局）。
                  // ③ ListView 本身保持视口尺寸（纵向滚动区不变）。
                  child: LayoutBuilder(builder: (ctx, box) {
                    final vw = box.maxWidth;
                    return ClipRect(
                      child: Transform.translate(
                        offset: Offset(_matrix.getTranslation().x, 0),
                        child: OverflowBox(
                          alignment: Alignment.topLeft,
                          minWidth: 0,
                          maxWidth: double.infinity,
                          minHeight: box.minHeight,
                          maxHeight: box.maxHeight,
                          child: SizedBox(
                            width: vw * _zoom,
                            child: ListView.builder(
                              key: _listKey,
                              controller: _scroll,
                              padding: EdgeInsets.zero,
                              itemCount: _pageCount,
                              // Ctrl+滚轮缩放的抢占 Listener（_onItemPointerSignal
                              // 注释：命中路径内→外、先登记先赢——列表项比
                              // Scrollable 的监听层深，Ctrl 时先登记抢走缩放；
                              // 不用 physics 让路——那会经 setCanDrag 清空拖
                              // 动识别器，放大后手指拖动不滚）。
                              itemBuilder: (ctx, i) => Listener(
                                behavior: HitTestBehavior.opaque,
                                onPointerSignal: _onItemPointerSignal,
                                child: Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: _aspectItem(i, dark),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ),
              ),
            )
            : Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: _onPointerDown,
                onPointerMove: _onPointerMove,
                onPointerUp: _endPointer,
                onPointerCancel: _endPointer,
                onPointerSignal: _onPointerSignal,
                child: PageView.builder(
                  controller: _controller,
                  // **无限页循环**（2026-11-23 用户需求：末页右滑回第一页
                  // 重头查看）——itemCount 无限，取模显示真实页。
                  itemCount: null,
                  // 翻页手势全手写（滚轮/横拖/按钮）：物理恒关闭——既防拖动竞争，
                  // 也让 Scrollable 不注册滚轮（滚轮归外层 Listener 翻页）。
                  physics: const NeverScrollableScrollPhysics(),
                  onPageChanged: (raw) {
                    final next = ((raw - _pageBase) % _pageCount + _pageCount) %
                        _pageCount;
                    // 循环回绕检测（2026-11-27 用户需求）：末页前翻回第一页
                    // / 首页后翻回末页 → 左上角轻提醒（_pageCount > 1 防
                    // 单页谱 next==old==0 假触发）。
                    if (_pageCount > 1 &&
                        ((next == 0 && _index == _pageCount - 1) ||
                            (next == _pageCount - 1 && _index == 0))) {
                      _showLoopHint();
                    }
                    setState(() {
                      _index = next;
                      _matrixTween = null; // 先断补间（reset 触发 listener 不得回写）
                      _matrixAnim.reset();
                      _matrix = Matrix4.identity(); // 翻页复位缩放
                    });
                  },
                  itemBuilder: (ctx, raw) {
                    final i = ((raw - _pageBase) % _pageCount + _pageCount) %
                        _pageCount;
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onDoubleTapDown: _onDoubleTapDown,
                      onDoubleTap: _onDoubleTap,
                      onTap: _onSingleTap, // 单击切换沉浸态（隐藏标题栏）
                      child: Transform(
                        key: SourceViewer.transformKey,
                        transform: _matrix,
                        child: Center(
                            child: _renderPageImage(i,
                                fit: BoxFit.contain, dark: dark)),
                      ),
                    );
                  },
                ),
              ),
      ),
      if (multi && !_isScrollMode) ...[
        // 左右翻页按钮（横看；循环翻页下恒可用——末页右滑回第一页）。
        // 右侧按钮避开右下角底栏（bottom 留出栏高）。
        Positioned(
          left: 8,
          top: 0,
          bottom: _barReserve,
          child: Center(
            child: _PageButton(
                enabled: true,
                icon: Icons.chevron_left,
                onTap: () => _go(-1)),
          ),
        ),
        Positioned(
          right: 8,
          top: 0,
          bottom: _barReserve,
          child: Center(
            child: _PageButton(
                enabled: true,
                icon: Icons.chevron_right,
                onTap: () => _go(1)),
          ),
        ),
      ],
      // 右下角底栏（2026-11-30 用户需求：统一放右下角并放大——原底部
      // 居中的 12px 小胶囊太小）。三种视图共用：多页显示页码 + 模式
      // 切换；单页图/文本模式只有缩放指示。
      _bottomBar(p),
      // 循环回绕轻提醒（横看末页翻回第一页 / 竖看滚到底回顶）：左上角
      // 小胶囊，1s 自动消失——替代竖看旧 SnackBar（横贯底栏观感过大）。
      Positioned(
        left: 14,
        top: 10,
        child: IgnorePointer(
          child: AnimatedOpacity(
            opacity: _loopHint ? 1 : 0,
            duration: const Duration(milliseconds: 180),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: p.ink.withValues(alpha: 0.78),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.replay, size: 13, color: p.ground),
                const SizedBox(width: 5),
                Text(_loopHintText,
                    style: TextStyle(fontSize: 12, color: p.ground)),
              ]),
            ),
          ),
        ),
      ),
    ]);
  }

  /// 右下角底栏距底边距 / 右边距 / 翻页按钮预留高度。
  static const double _barBottom = 12;
  static const double _barRight = 12;
  static const double _barReserve = 56;

  /// 右下角底栏（2026-11-30 用户需求：页码 UI 统一放右下角、放大——原
  /// 底部居中的 12px 小胶囊太小）。内容按场景拼：
  /// - 多页：`[缩放 ⟲] 页码 / 总页 | 横竖切换`
  /// - 单页图 / 文本模式：仅缩放指示（放大时才出现）
  /// 放大后的"183% ⟲"点整块回 100%（一键复位）。
  Widget _bottomBar(GuitarBarPalette p) {
    final multi = _pageCount > 1;
    final zoom = _zoomed
        ? GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _resetZoom,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text('$_zoomPercent%',
                    style: TextStyle(
                        fontSize: _barFont,
                        color: p.ink,
                        fontFeatures: const [FontFeature.tabularFigures()])),
                const SizedBox(width: 4),
                Icon(Icons.restore, size: _barIcon, color: p.ink),
              ]),
            ),
          )
        : null;
    final children = <Widget>[
      if (zoom != null) ...[zoom, if (multi) const _BarDivider()],
      if (multi) ...[
        InkWell(
          onTap: _isScrollMode
              ? () {
                  // 竖看：点页号回到当前页的页首（连续滚动没有"页"的概念，
                  // 这里给一个轻量定位——常见阅读器的做法）。
                  final list = _listKey.currentContext?.findRenderObject();
                  if (list is! RenderBox || !list.attached) return;
                  double? target;
                  void visit(RenderObject node) {
                    if (node is RenderSliverMultiBoxAdaptor) {
                      node.visitChildren((child) {
                        final data = (child as RenderBox).parentData
                            as SliverMultiBoxAdaptorParentData;
                        if (data.index == _index) {
                          target = data.layoutOffset;
                        }
                      });
                      return;
                    }
                    node.visitChildren(visit);
                  }

                  visit(list);
                  if (target == null || !_scroll.hasClients) return;
                  // 页首略往上留 8px，与模式切换时的定位口径一致。
                  _scroll.animateTo(math.max(0, target! - 8),
                      duration: const Duration(milliseconds: 250),
                      curve: Curves.easeOutCubic);
                }
              : null,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text('${_index + 1} / $_pageCount',
                style: TextStyle(
                    fontSize: _barFont,
                    color: p.ink,
                    fontFeatures: const [FontFeature.tabularFigures()])),
          ),
        ),
        const _BarDivider(),
        InkWell(
          onTap: _toggleMode,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
            child: Icon(
                _isScrollMode ? Icons.swap_horiz : Icons.view_agenda_outlined,
                size: _barIcon,
                color: p.ink),
          ),
        ),
      ],
      if (identical(p, darkPalette) &&
          widget.allowToneControl &&
          widget.gpxSourceText == null) ...[
        if (zoom != null || multi) const _BarDivider(),
        InkWell(
          key: const ValueKey('viewer-dark-tone-toggle'),
          onTap: _cycleDarkTone,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.contrast, size: _barIcon, color: p.ink),
              const SizedBox(width: 4),
              Text(widget.darkTone.shortLabel,
                  style: TextStyle(
                      fontSize: _barFont,
                      color: p.ink,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
          ),
        ),
        if (widget.darkTone == DarkScoreTone.soft)
          InkWell(
            key: const ValueKey('viewer-soft-brightness-btn'),
            onTap: _toggleSoftPopover,
            borderRadius: BorderRadius.circular(6),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
              child: Icon(Icons.tune, size: _barIcon, color: p.ink),
            ),
          ),
      ],
    ];
    final showSoftBar = identical(p, darkPalette) &&
        widget.allowToneControl &&
        widget.gpxSourceText == null &&
        widget.darkTone == DarkScoreTone.soft &&
        _softOpen;
    return Positioned(
      right: _barRight,
      bottom: _barBottom,
      // 底栏是 Stack 上层，命中即止（下层查看器的滚轮收不到）——滚轮
      // 事件在这里转发给查看器同一处理（2026-11-30 用户实测"Ctrl+滚轮
      // 概率失效"候选之一：滚轮恰在底栏区域）。localPosition 换成查看
      // 器根坐标口径（transform = 全局→根局部，transformed 事件的
      // localPosition 即 transform×position）——底栏局部坐标对锚点
      // 计算无意义。resolver 的 _isSameEvent 按 original 链比较，
      // transformed 事件与原始事件匹配、转发 register 安全。
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerSignal: (event) {
          final root = context.findRenderObject();
          if (root is! RenderBox || event is! PointerScrollEvent) return;
          final toRoot = root.getTransformTo(null);
          _onPointerSignal(event.transformed(
              toRoot.clone()..invert()) as PointerSignalEvent);
        },
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (showSoftBar)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _softBrightnessPopover(p),
              ),
            AnimatedSize(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              alignment: Alignment.bottomRight,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: BoxDecoration(
                  color: p.panel,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: children),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 单曲柔光亮度浮动条：无全局遮罩，贴胶囊正上方；拖滑条实时变亮/变暗。
  Widget _softBrightnessPopover(GuitarBarPalette p) {
    final pct = (widget.darkSoftBrightness * 100).round();
    return Container(
      width: 240,
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 6),
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(
              child: Text('本曲柔光亮度：$pct%',
                  style: TextStyle(
                      fontSize: 12,
                      color: p.muted,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ),
            InkWell(
              key: const ValueKey('viewer-tone-reset'),
              onTap: _resetDarkTone,
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                child: Text('恢复全局',
                    style: TextStyle(fontSize: 12, color: p.dataHue)),
              ),
            ),
          ]),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape:
                  const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape:
                  const RoundSliderOverlayShape(overlayRadius: 14),
            ),
            child: Slider(
              key: const ValueKey('viewer-soft-brightness-slider'),
              value: widget.darkSoftBrightness
                  .clamp(darkSoftBrightnessMin, darkSoftBrightnessMax)
                  .toDouble(),
              min: darkSoftBrightnessMin,
              max: darkSoftBrightnessMax,
              onChanged: (v) => widget.onDarkSoftBrightnessChanged?.call(v),
            ),
          ),
        ],
      ),
    );
  }

  static const double _barFont = 15;
  static const double _barIcon = 20;

  /// gpx 源文件文本视图：单页等宽文本，滚轮/拖动平移、捏合/双击/Ctrl+滚轮缩放。
  Widget _buildTextMode(GuitarBarPalette p) {
    return Stack(children: [
      Positioned.fill(
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _onPointerDown,
          onPointerMove: _onPointerMove,
          onPointerUp: _endPointer,
          onPointerCancel: _endPointer,
          onPointerSignal: _onPointerSignal,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onDoubleTapDown: _onDoubleTapDown,
            onDoubleTap: _onDoubleTap,
            onTap: _onSingleTap, // 单击切换沉浸态（隐藏标题栏）
            child: Transform(
              key: SourceViewer.transformKey,
              transform: _matrix,
              // 紧约束下 Padding 会被强制成视口大小，实测内容高度拿不到——
              // OverflowBox 松开高度约束让文本按内容自然撑开（宽度随父）。
              child: OverflowBox(
                alignment: Alignment.topLeft,
                minHeight: 0,
                maxHeight: double.infinity,
                child: Padding(
                  key: _textKey,
                  padding: const EdgeInsets.all(16),
                  child: Text(widget.gpxSourceText!,
                      style: TextStyle(
                          fontSize: 12,
                          height: 1.4,
                          fontFamily: 'monospace',
                          color: p.ink)),
                ),
              ),
            ),
          ),
        ),
      ),
      // 右下角底栏（文本模式：仅缩放指示）。
      _bottomBar(p),
      // 底部复制按钮（源文件查看的唯一动作）。
      Positioned(
        left: 0,
        right: 0,
        bottom: 12,
        child: Center(
          child: FilledButton.icon(
            onPressed: _copySource,
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('复制'),
          ),
        ),
      ),
    ]);
  }
}

/// 半透明翻页按钮；禁用时隐藏（首/末页无前进方向）。
class _PageButton extends StatelessWidget {
  const _PageButton(
      {required this.enabled, required this.icon, required this.onTap});
  final bool enabled;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return const SizedBox.shrink();
    final p = context.palette;
    return Material(
      color: p.panel.withValues(alpha: 0.85),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, size: 22, color: p.ink),
        ),
      ),
    );
  }
}

/// 底栏内的竖分隔线（缩放 | 页码 | 模式切换）。
class _BarDivider extends StatelessWidget {
  const _BarDivider();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 16,
      margin: const EdgeInsets.symmetric(horizontal: 4),
      color: context.palette.rule,
    );
  }
}
