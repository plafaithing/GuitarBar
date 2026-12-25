import 'dart:math' as math;

/// 钢弦拨弦采样的实测音准校正（工具试听用；曲谱播放器保持原有音高约定）。
///
/// 2026-12-25 实测 `assets/sounds/steel/` 下 96 个普通拨弦采样（ffmpeg
/// 解码，0.15 秒后的稳态段，YIN 自相关）：按 A4 = 440 播放时偏差均值
/// +3.7 音分、标准差 3.8、最大 +13.2；D / A 弦高把位系统性偏锐
/// 8–13 音分。这里只收试听会用到的那一层（`-01-`）共 48 个文件，逐文件
/// 取实测偏差（音分，正值 = 采样偏锐）。
///
/// 试听播放时乘 `2^(-cents / 1200)` 抵消；表里没有的文件按 0 处理。
const Map<String, double> sampleCents = {
  'Mrg12-Pck-Sus-Down-01-1E64-064-none-none.ogg': -0.1,
  'Mrg12-Pck-Sus-Down-01-1E64-068-none-none.ogg': -0.3,
  'Mrg12-Pck-Sus-Down-01-1E64-072-none-none.ogg': 1.4,
  'Mrg12-Pck-Sus-Down-01-1E64-076-none-none.ogg': -1.3,
  'Mrg12-Pck-Sus-Down-01-2B59-059-none-none.ogg': 1.1,
  'Mrg12-Pck-Sus-Down-01-2B59-063-none-none.ogg': 3.3,
  'Mrg12-Pck-Sus-Down-01-2B59-067-none-none.ogg': 2.7,
  'Mrg12-Pck-Sus-Down-01-2B59-071-none-none.ogg': -1.7,
  'Mrg12-Pck-Sus-Down-01-3G55-055-none-none.ogg': -0.5,
  'Mrg12-Pck-Sus-Down-01-3G55-059-none-none.ogg': 1.8,
  'Mrg12-Pck-Sus-Down-01-3G55-063-none-none.ogg': -2.0,
  'Mrg12-Pck-Sus-Down-01-3G55-067-none-none.ogg': 0.1,
  'Mrg12-Pck-Sus-Down-01-4D50-050-none-none.ogg': 2.4,
  'Mrg12-Pck-Sus-Down-01-4D50-054-none-none.ogg': 8.1,
  'Mrg12-Pck-Sus-Down-01-4D50-058-none-none.ogg': 8.4,
  'Mrg12-Pck-Sus-Down-01-4D50-062-none-none.ogg': 8.2,
  'Mrg12-Pck-Sus-Down-01-5A45-045-none-none.ogg': 2.9,
  'Mrg12-Pck-Sus-Down-01-5A45-049-none-none.ogg': 3.2,
  'Mrg12-Pck-Sus-Down-01-5A45-053-none-none.ogg': 7.8,
  'Mrg12-Pck-Sus-Down-01-5A45-057-none-none.ogg': 4.5,
  'Mrg12-Pck-Sus-Down-01-6E40-040-none-none.ogg': 0.5,
  'Mrg12-Pck-Sus-Down-01-6E40-044-none-none.ogg': 2.2,
  'Mrg12-Pck-Sus-Down-01-6E40-048-none-none.ogg': -0.1,
  'Mrg12-Pck-Sus-Down-01-6E40-052-none-none.ogg': 2.7,
  'Mrg12-Pck-Sus-Up-01-1E64-064-none-none.ogg': 2.8,
  'Mrg12-Pck-Sus-Up-01-1E64-068-none-none.ogg': 1.0,
  'Mrg12-Pck-Sus-Up-01-1E64-072-none-none.ogg': 2.0,
  'Mrg12-Pck-Sus-Up-01-1E64-076-none-none.ogg': 0.4,
  'Mrg12-Pck-Sus-Up-01-2B59-059-none-none.ogg': 4.4,
  'Mrg12-Pck-Sus-Up-01-2B59-063-none-none.ogg': 4.8,
  'Mrg12-Pck-Sus-Up-01-2B59-067-none-none.ogg': 4.8,
  'Mrg12-Pck-Sus-Up-01-2B59-071-none-none.ogg': 1.9,
  'Mrg12-Pck-Sus-Up-01-3G55-055-none-none.ogg': 3.7,
  'Mrg12-Pck-Sus-Up-01-3G55-059-none-none.ogg': 3.2,
  'Mrg12-Pck-Sus-Up-01-3G55-063-none-none.ogg': 0.4,
  'Mrg12-Pck-Sus-Up-01-3G55-067-none-none.ogg': 1.0,
  'Mrg12-Pck-Sus-Up-01-4D50-050-none-none.ogg': 0.2,
  'Mrg12-Pck-Sus-Up-01-4D50-054-none-none.ogg': 9.4,
  'Mrg12-Pck-Sus-Up-01-4D50-058-none-none.ogg': 10.3,
  'Mrg12-Pck-Sus-Up-01-4D50-062-none-none.ogg': 12.1,
  'Mrg12-Pck-Sus-Up-01-5A45-045-none-none.ogg': 2.9,
  'Mrg12-Pck-Sus-Up-01-5A45-049-none-none.ogg': 2.1,
  'Mrg12-Pck-Sus-Up-01-5A45-053-none-none.ogg': 5.5,
  'Mrg12-Pck-Sus-Up-01-5A45-057-none-none.ogg': 4.7,
  'Mrg12-Pck-Sus-Up-01-6E40-040-none-none.ogg': 0.2,
  'Mrg12-Pck-Sus-Up-01-6E40-044-none-none.ogg': 2.1,
  'Mrg12-Pck-Sus-Up-01-6E40-048-none-none.ogg': 0.3,
  'Mrg12-Pck-Sus-Up-01-6E40-052-none-none.ogg': 3.8,
};

/// 采样 [file] 的播放倍率校正（抵消实测偏差）。
double sampleSpeedCorrection(String file) {
  final cents = sampleCents[file];
  if (cents == null || cents == 0) return 1;
  return math.pow(2, -cents / 1200).toDouble();
}
