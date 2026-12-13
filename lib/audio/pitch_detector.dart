import 'dart:math' as math;
import 'dart:typed_data';

/// 一次音高估计：频率与可信度。
class PitchEstimate {
  const PitchEstimate({required this.freq, required this.confidence});

  /// 基频（Hz）。
  final double freq;

  /// 可信度 = 1 − YIN 的周期性误差最小值，越接近 1 越可信。
  final double confidence;
}

/// YIN 音高检测。输入 [-1,1] 归一化采样，返回 Hz 或 null（未检测到周期性）。
double? detectPitch(List<double> buf, int sampleRate, {double threshold = 0.15}) {
  final r = _detect(buf, sampleRate, threshold, 2, (buf.length ~/ 2) - 1, false);
  return r?.freq;
}

/// 带可信度的 YIN，只看 [minFreq, maxFreq] 范围内的周期。
///
/// 范围之外的信号不是"没找到"就算了：它们的周期可能与范围内某个滞后
/// 重合，直接返回就是错值。所以范围上沿还在下降的谷底、以及更短滞后上
/// 同样周期的信号（真实频率高于 [maxFreq]）都当作没检测到。
PitchEstimate? detectPitchDetailed(List<double> buf, int sampleRate,
    {double threshold = 0.15,
    double minFreq = 50.0,
    double maxFreq = 1200.0}) {
  final half = buf.length ~/ 2;
  // 周期不短于 tauMin 才保证频率不超过 maxFreq，所以向上取整（向下取整
  // 会把略高于上限的频率也放进来，例如 44.1kHz 下的 1225Hz）。
  final tauMin = math.max(2, (sampleRate / maxFreq).ceil());
  final tauMax = math.min(half - 1, (sampleRate / minFreq).ceil());
  if (tauMax - tauMin < 4) return null;
  return _detect(buf, sampleRate, threshold, tauMin, tauMax, true);
}

/// YIN 主体：在 [tauMin, tauMax) 里找第一个低于 [threshold] 的周期性误差
/// 谷底，再做抛物线插值。[bandLimited] = 是否按范围边界做防错检查。
PitchEstimate? _detect(List<double> buf, int sampleRate, double threshold,
    int tauMin, int tauMax, bool bandLimited) {
  final half = buf.length ~/ 2;
  if (buf.length < 512 || tauMax <= tauMin) return null;
  // 按连续存储的浮点数组读样本：把参数当通用列表逐个取数时，这个双重
  // 循环要慢 7 倍左右（2026-12-13 实测：同一段数据 4.3ms 对 0.6ms）。
  // 传进来的不是浮点数组就先拷一份（4096 个样本，几微秒）。
  // 循环最多算到 tauMax：谷底落在搜索范围的最后一个位置时，插值要读它
  // 右边的一格（原实现就算到了这一格，保持数值一致）。
  final samples = buf is Float64List ? buf : Float64List.fromList(buf);
  // 差值函数**算到确认谷底就停**，不把 1..tauMax 全部算完：每多算一格
  // 都是 half 次乘加。结果与全部算完再找完全相同——归一化的累计均值本来
  // 就是从 tau=1 逐格累加的，谷底之前的数值一模一样。
  // 这个函数跑在界面线程上、检测期间每 43ms 一次；全部算完时每次要
  // 10ms 左右，调音页的动画会因此卡顿（2026-12-13 用户实测）。
  final cmnd = Float64List(tauMax + 1);
  var running = 0.0;
  var tauEst = -1;
  // 是否已经遇到第一个低于 threshold 的格子（之后沿下降方向走到谷底）。
  var dipping = false;
  for (var tau = 1; tau <= tauMax; tau++) {
    var sum = 0.0;
    for (var i = 0; i < half; i++) {
      final d = samples[i] - samples[i + tau];
      sum += d * d;
    }
    // 累计均值归一化：分母从 tau=1 累加，范围限制不影响归一化的口径。
    running += sum;
    final c = running == 0 ? double.nan : sum * tau / running;
    cmnd[tau] = c;
    if (!dipping) {
      if (tau >= tauMin && tau < tauMax && c < threshold) dipping = true;
    } else if (tau == tauMax || c >= cmnd[tau - 1]) {
      // 不再下降：上一格就是谷底。降到范围尽头还没回升时同样停在最后
      // 一格上，后面的范围边界检查会把它判成"没检测到"。
      tauEst = tau - 1;
      break;
    }
  }
  if (tauEst < 0) return null;
  if (bandLimited) {
    // 谷底停在范围上沿：误差还在往下走、没有回升作证，真实周期比能检测
    // 的最长周期还长（例如 50Hz 工频撞上 55Hz 的下限）。
    if (tauEst >= tauMax - 1) return null;
    // 谷底贴着范围下沿、而它左边的误差更小：真实的最低点在范围之外，
    // 频率高于上限（例如上限 1200Hz 时的 1225Hz）。
    if (tauEst == tauMin && cmnd[tauEst - 1] < cmnd[tauEst]) return null;
    // 更短的滞后上同样周期：真实频率高于上限，是它的小整数倍落进了范围
    // （例如 2400Hz 在 1200Hz 的滞后上差值同样为 0）。范围以内的更短
    // 周期会先被找到，所以只查范围以下的。
    for (var k = 2; tauEst ~/ k >= 2; k++) {
      final t = tauEst ~/ k;
      if (t >= tauMin) continue;
      if (cmnd[t] < threshold || cmnd[t + 1] < threshold) return null;
    }
  }
  final x0 = tauEst > 1 ? cmnd[tauEst - 1] : cmnd[tauEst];
  final x1 = cmnd[tauEst];
  final x2 = cmnd[tauEst + 1];
  final denom = 2 * (2 * x1 - x2 - x0);
  final better = denom == 0 ? tauEst.toDouble() : tauEst + (x2 - x0) / denom;
  if (better <= 0) return null;
  return PitchEstimate(
      freq: sampleRate / better, confidence: 1.0 - math.max(0.0, x1));
}
