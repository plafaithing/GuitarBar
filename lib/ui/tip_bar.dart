import 'package:flutter/material.dart';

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
