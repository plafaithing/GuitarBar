import 'package:flutter/material.dart';

import '../theme.dart';

/// 指板材质配色（指板音阶页与和弦库反查页共用，2026-12 第二轮视觉微调）。
///
/// 全部是由当前色板派生的**不透明**色：1px 的线如果带透明度、又落在半个
/// 像素上，抗锯齿会把它摊成两列、各剩一半浓度，看上去发虚；分隔线那种
/// 浅色画在浅底上又会隐身。弦线、品丝靠"向墨色靠近的比例"分主次，不做成
/// 一片实心黑的网格。
class NeckColors {
  NeckColors(this.p) : isDark = identical(p, darkPalette);

  final GuitarBarPalette p;
  final bool isDark;

  /// 指板木色底：面板 / 卡片底混入一点琥珀。
  late final Color bg = isDark
      ? Color.lerp(p.surface, p.dataHue, 0.05)!
      : Color.lerp(p.panel, p.dataHue, 0.055)!;

  /// 琴颈上下收边。
  late final Color edge = Color.lerp(bg, p.ink, 0.22)!;

  /// 品丝。
  late final Color fret = Color.lerp(bg, p.ink, 0.26)!;

  /// 琴弦。
  late final Color string = Color.lerp(bg, p.ink, 0.62)!;

  /// 珍珠品记的填充与描边。
  late final Color inlayFill = Color.lerp(bg, p.ink, 0.14)!;
  late final Color inlayRing = Color.lerp(bg, p.ink, 0.24)!;

  /// 压在琥珀色实心圆上的字。
  Color get onAccent => isDark ? p.ground : p.surface;

  /// 有珍珠品记的品（实琴同款；12 品双点）。
  static const marks = [3, 5, 7, 9, 12, 15];
}
