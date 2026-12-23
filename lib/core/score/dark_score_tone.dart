/// 深色模式 PDF / 图片曲谱护眼滤色：三档与色彩矩阵。
/// 不重新渲染 PDF、不改原始图片，只在绘制时经 ColorFiltered 实时套用。
enum DarkScoreTone {
  invert('invert', '反色', '暖黑反色'),
  soft('soft', '柔光', '柔光暗纸'),
  raw('raw', '原色', '原色');

  const DarkScoreTone(this.storage, this.shortLabel, this.fullLabel);

  /// settings 表与 practiceStateJson 里的取值。
  final String storage;

  /// 查看器右下角胶囊短文案。
  final String shortLabel;

  /// 设置页分段按钮文案。
  final String fullLabel;

  static const List<DarkScoreTone> order = [invert, soft, raw];

  DarkScoreTone get next => order[(index + 1) % order.length];

  /// 宽容解析持久化值：非法/缺省返回 null。
  static DarkScoreTone? tryParse(Object? value) {
    if (value is! String) return null;
    for (final t in values) {
      if (t.storage == value) return t;
    }
    return null;
  }
}

const double darkSoftBrightnessMin = 0.48;
const double darkSoftBrightnessMax = 0.86;
const double darkSoftBrightnessDefault = 0.68;

/// 暖黑保色反相矩阵（180° 色相回转 + #FFFFFF -> #1C1B18, #000000 -> #DFDAD0）。
/// 偏移列按 Flutter `ColorFilter.matrix` 的 0..255 口径。
const List<double> darkInvertColorMatrix = <double>[
  0.4389, -1.0935, -0.1101, 0, 223.0,
  -0.3191, -0.3221, -0.1079, 0, 218.0,
  -0.3074, -1.0319, 0.6177, 0, 208.0,
  0, 0, 0, 1, 0,
];

/// 动态生成柔光暗纸矩阵（brightness 范围 0.48 ~ 0.86，默认 0.68；
/// 越界夹持，带轻微暖纸偏移）。
List<double> darkSoftPaperColorMatrix(double brightness) {
  final k = brightness
      .clamp(darkSoftBrightnessMin, darkSoftBrightnessMax)
      .toDouble();
  return <double>[
    k, 0, 0, 0, 0,
    0, k * 0.96, 0, 0, 0,
    0, 0, k * 0.89, 0, 0,
    0, 0, 0, 1, 0,
  ];
}

/// 当前档位对应的色彩矩阵；原色返回 null（不套滤镜）。
List<double>? darkScoreMatrix(DarkScoreTone tone, double brightness) =>
    switch (tone) {
      DarkScoreTone.raw => null,
      DarkScoreTone.invert => darkInvertColorMatrix,
      DarkScoreTone.soft => darkSoftPaperColorMatrix(brightness),
    };
