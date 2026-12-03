/// 起播点与 AB 打点的取位规则（2026-12-03 用户需求）。
///
/// **AB 段播放优先级最高**：已设好 A、B 两点时，点播放从 A 点开始，
/// 插针在哪里都不影响；没有 AB 段时按插针位置播放（默认曲谱初始位置）。
///
/// 纯函数、不依赖播放器——页面层据此决定起播点，两个播放器
/// （采样 / 合成音色）共用同一份 AB 两点，起播前同步。
library;

/// 点播放时的起播位置（秒）。
///
/// [loopA]/[loopB]：AB 两点（任一为 null = 没有 AB 段；A 不小于 B 也
/// 视为没有——成不了循环）。[needle]：插针位置，null = 没有插针。
double playStartSeconds({double? loopA, double? loopB, double? needle}) {
  if (loopA != null && loopB != null && loopB > loopA) return loopA;
  return needle ?? 0;
}

/// 点 A/B 按钮时取的位置（秒）：播放中/暂停中取当前播放位置；停止态
/// 没有实时位置（恒为 0），取插针位置，没有插针则取曲谱开头。
///
/// 此前停止态直接读播放位置，两点都被记成 0——按钮亮了但循环不成立
/// （2026-12-02 用户实测）。
double loopMarkSeconds(
    {required bool playing, required double position, double? needle}) {
  if (playing) return position;
  return needle ?? 0;
}
