import 'package:flutter/material.dart';

/// 顶栏包一层点击：点顶栏上非按钮处触发 [onTap]（按钮的点击由按钮自己
/// 赢得手势，不受影响）。`Scaffold.appBar` 要求 `PreferredSizeWidget`，
/// `GestureDetector` 不能直接放进去，所以包一层。
class TappableAppBar extends StatelessWidget implements PreferredSizeWidget {
  const TappableAppBar({super.key, required this.child, required this.onTap});

  final PreferredSizeWidget child;
  final VoidCallback onTap;

  @override
  Size get preferredSize => child.preferredSize;

  @override
  Widget build(BuildContext context) => GestureDetector(
      behavior: HitTestBehavior.opaque, onTap: onTap, child: child);
}

/// 把 [root] 子树里第一个纵向滚动视图平滑拉回顶部；没有就什么都不做。
void scrollSubtreeToTop(BuildContext? root) {
  if (root == null) return;
  ScrollPosition? pos;
  void visit(Element e) {
    if (pos != null) return;
    if (e is StatefulElement && e.state is ScrollableState) {
      final s = e.state as ScrollableState;
      if (s.widget.axisDirection == AxisDirection.down &&
          s.position.hasPixels) {
        pos = s.position;
        return;
      }
    }
    e.visitChildren(visit);
  }

  root.visitChildElements(visit);
  final p = pos;
  if (p == null || !p.hasContentDimensions || !p.hasViewportDimension) return;
  p.animateTo(0,
      duration: const Duration(milliseconds: 250), curve: Curves.easeOutCubic);
}
