import 'package:flutter/material.dart';

import 'theme.dart';

/// 全应用统一的下拉控件（2026-12-11 规格书 1.3）：panel 底、10px 圆角、
/// 1px 控件描边、左右 12px 内边距，去掉系统默认的下划线。各页面用它代替
/// 裸 DropdownButton，下拉外观一致；样式只在这里定义一次。
class GbarDropdown<T> extends StatelessWidget {
  const GbarDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.hint,
    // 按钮在定宽容器里（如紧凑参数卡）时打开：按钮内容随容器宽收拢，
    // 否则 DropdownButton 按最宽菜单项取宽会横向溢出。
    this.isExpanded = false,
  });

  final T? value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;

  /// 没有选中值时显示的内容。
  final Widget? hint;

  /// 按钮内容是否撑满容器宽（窄容器里防溢出）。
  final bool isExpanded;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
          color: p.panel,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: p.controlBorder)),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: value,
          hint: hint,
          items: items,
          onChanged: onChanged,
          isDense: true,
          isExpanded: isExpanded,
          // 沿用页面的默认字体：下拉会整体替换这里给的文字样式，不带上
          // 字体就会落到系统默认字体上。
          style: DefaultTextStyle.of(context).style
              .copyWith(fontSize: 14, color: p.ink),
          icon: Icon(Icons.expand_more, size: 18, color: p.ink),
          dropdownColor: p.panel,
          borderRadius: BorderRadius.circular(10),
        ),
      ),
    );
  }
}
