import 'package:flutter/material.dart';
import 'package:guitarbar/state/practice_timer.dart';

/// 底部提示条（2026-12-09 用户需求："支持点击关闭，当前停留时间有点久"）。
///
/// 默认 2 秒后自动消失（系统默认 4 秒）；点一下提示条立即关闭。
/// 用法与直接构造 [SnackBar] 相同，只是改由这个函数构造：
/// `showSnackBar(tipBar(Text('已保存')))`。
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
    ScaffoldMessenger.of(context).showSnackBar(tipBar(Text(message)));
  }
}
