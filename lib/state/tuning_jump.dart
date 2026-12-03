import 'package:flutter/foundation.dart';

/// 「调弦直达」会话（2026-12-01）：曲谱 → 调音器 → 回曲谱 的跨页状态。
///
/// 流程：
/// 1. 曲谱详情页点左上角调弦 → [begin]（记下曲谱 id）→ 详情页 pop 回主
///    界面，主界面把页签切到调音器；TuningState.applyScoreTuning 让当前
///    调弦 = 曲谱调弦（未匹配预设则建 "曲名-暂存"）。
/// 2. 调音器页右下角出现「保存调弦」「返回曲谱」（仅 [active] 时）。
/// 3. 「返回曲谱」→ 页面层读 [scoreId]、调 [end]、重新 push 详情页。
///    切到其他页签 → 主界面调 [end]（未保存的暂存一并清——"只有点保存
///    才算保存"）。
///
/// 纯状态、不持有导航：本类只回答"有没有会话、是哪首曲子"，页面层做
/// 导航。只存在内存、不持久化（重启 = 会话结束，暂存由
/// TuningState.load 启动清理）。
class TuningJump extends ChangeNotifier {
  int? _scoreId;

  /// 活跃会话的曲谱 id；null = 无会话。
  int? get scoreId => _scoreId;

  /// 有会话在身（调音器页据此显示「保存调弦」「返回曲谱」）。
  bool get active => _scoreId != null;

  void begin(int scoreId) {
    _scoreId = scoreId;
    notifyListeners();
  }

  void end() {
    if (_scoreId == null) return;
    _scoreId = null;
    notifyListeners();
  }
}
