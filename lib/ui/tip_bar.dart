import 'dart:async';

import 'package:flutter/material.dart';
import 'package:guitarbar/state/practice_timer.dart';

import 'theme.dart';

/// 顶部胶囊提示（2026-12-23 用户定：原底部提示条改为顶栏下方的胶囊，
/// 从顶部下拉出现、停留后收回顶部、点击即消失；新提示顶掉旧提示）。
///
/// 用法：`showTip(context, const Text('已保存'))`。
/// 停留时长：短句（≤12 字）1 秒；更长的按字数延长（每多 1 字 +0.1 秒），
/// 最多 3 秒；传了 [duration] 就按传入的来（错误类提示保留更长的时长）。
void showTip(BuildContext context, Widget content, {Duration? duration}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) {
    // 没有 Overlay（极少见）：退回底部提示条。
    ScaffoldMessenger.of(context)
        .showSnackBar(tipBar(content, duration: duration));
    return;
  }
  final appBar = Scaffold.maybeOf(context)?.appBarMaxHeight;
  final toolbar =
      Theme.of(context).appBarTheme.toolbarHeight ?? kToolbarHeight;
  final top = MediaQuery.paddingOf(context).top + (appBar ?? toolbar) + 8;
  _tip.value = _TipData(content, duration ?? _autoDuration(content), top);
  if (!identical(_overlay, overlay)) {
    // 换了一个 Overlay（应用重建）：旧的可能已经销毁，只在它还活着时移除。
    if (_entry != null && _overlay!.mounted) _entry!.remove();
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => ValueListenableBuilder<_TipData?>(
        valueListenable: _tip,
        builder: (_, data, _) => data == null
            ? const SizedBox.shrink()
            : _TipCapsule(data: data, onDone: _hideTip),
      ),
    );
    _entry = entry;
    _overlay = overlay;
    overlay.insert(entry);
  }
}

final ValueNotifier<_TipData?> _tip = ValueNotifier<_TipData?>(null);
OverlayEntry? _entry;
OverlayState? _overlay;

void _hideTip() {
  _tip.value = null;
  final entry = _entry;
  final overlay = _overlay;
  _entry = null;
  _overlay = null;
  if (entry != null && overlay != null && overlay.mounted) entry.remove();
}

Duration _autoDuration(Widget content) {
  final n = _textLength(content);
  if (n < 0) return const Duration(seconds: 2); // 认不出文字：给 2 秒
  final ms = (1000 + (n - 12) * 100).clamp(1000, 3000);
  return Duration(milliseconds: ms);
}

/// 内容里的文字字数；认不出结构返回 -1。
int _textLength(Widget w) {
  if (w is Text) {
    return w.data?.length ?? w.textSpan?.toPlainText().length ?? 0;
  }
  if (w is SingleChildRenderObjectWidget) {
    final c = w.child;
    return c == null ? 0 : _textLength(c);
  }
  if (w is MultiChildRenderObjectWidget) {
    var total = 0;
    for (final c in w.children) {
      final n = _textLength(c);
      if (n < 0) return -1;
      total += n;
    }
    return total;
  }
  return -1;
}

class _TipData {
  _TipData(this.content, this.duration, this.top);
  final Widget content;
  final Duration duration;
  final double top;
}

class _TipCapsule extends StatefulWidget {
  const _TipCapsule({required this.data, required this.onDone});

  final _TipData data;
  final VoidCallback onDone;

  @override
  State<_TipCapsule> createState() => _TipCapsuleState();
}

class _TipCapsuleState extends State<_TipCapsule>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 220));
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(covariant _TipCapsule oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.data, widget.data)) _start();
  }

  void _start() {
    _timer?.cancel();
    _c.forward(from: 0);
    _timer = Timer(widget.data.duration, _hide);
  }

  void _hide() {
    _timer?.cancel();
    _timer = null;
    if (!mounted) return;
    // 被新提示打断时 reverse() 的 Future 永不完成，onDone 不会被误调。
    _c.reverse().then((_) {
      if (mounted) widget.onDone();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = context.palette;
    final top = widget.data.top;
    return Positioned(
      top: top,
      left: 0,
      right: 0,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, child) => Transform.translate(
          // 从屏幕顶边之外滑到顶栏下方。
          offset:
              Offset(0, -(top + 64) * (1 - Curves.easeOutCubic.transform(_c.value))),
          child: child,
        ),
        child: Center(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _hide,
            child: Container(
              constraints:
                  BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width - 32),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              // 只要文字：不要描边和底色。用 DefaultTextStyle 而不是 merge——
              // MaterialApp 在根 Overlay 之上包了一层兜底样式（加粗、等宽
              // 字体、黄色双下划线），merge 会把它继承进来（2026-12-23 真机
              // 截图核对）。深色主题下给一圈暗晕，落在浅色谱面（柔光 / 原色
              // 档）上也能读；深色页面上看不出来。
              child: DefaultTextStyle(
                style: TextStyle(
                  color: pal.ink,
                  fontSize: 14,
                  shadows: identical(pal, darkPalette)
                      ? [
                          Shadow(
                              color: Colors.black.withValues(alpha: 0.6),
                              blurRadius: 6)
                        ]
                      : null,
                ),
                child: widget.data.content,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部提示条：保留给没有 Overlay 的兜底路径。
SnackBar tipBar(Widget content,
        {Duration? duration, SnackBarBehavior? behavior}) =>
    SnackBar(
      duration: duration ?? const Duration(seconds: 2),
      behavior: behavior,
      content: Builder(
        builder: (context) => GestureDetector(
          // 点提示条只负责关闭它，不把点击传给它下面的控件。
          behavior: HitTestBehavior.opaque,
          onTap: () => ScaffoldMessenger.of(context).hideCurrentSnackBar(),
          child: content,
        ),
      ),
    );

/// 停止练习计时。这次停止没有被记入打卡（练习不足 30 秒）时，在当前
/// 界面用提示条说明一句。
///
/// 宽屏侧栏的计时卡、窄屏顶栏的计时按钮、个人中心的开始 / 停止按钮都
/// 走这里：提示只在按下按钮的地方出一次，不留到别的页面上重复显示。
Future<void> stopPracticeWithTip(
    BuildContext context, PracticeTimer timer) async {
  await timer.stop();
  final message = timer.lastStopMessage;
  timer.lastStopMessage = null;
  if (message != null && context.mounted) {
    showTip(context, Text(message));
  }
}
