import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../data/database.dart';

/// 全局练习计时：start 后顶栏常驻计时，stop 自动写打卡记录；
/// 练习期间屏幕常亮（wakelock）。notifyListeners 在记录落库之后触发，
/// 监听方（个人中心）此时重查即可拿到最新统计。
class PracticeTimer extends ChangeNotifier {
  PracticeTimer._(this._db);

  /// 全局单例（关机停机序列需跨 provider 引用；main 里 init 一次）。
  static late PracticeTimer I;
  static void init(AppDatabase db) => I = PracticeTimer._(db);

  final AppDatabase _db;

  bool running = false;
  DateTime? startedAt;
  int elapsedSeconds = 0;
  Timer? _ticker;

  /// 本次停止未写入打卡时的提示（个人中心展示给用户）；正常落库为 null。
  String? lastStopMessage;

  /// 关窗自动保存的 note 字面量（root.dart 停机序列同款）：这种停止
  /// 即使不足防误触门槛也要落库，宁多存不丢数据。
  static const autoSaveNote = '应用关闭时自动保存';

  Future<void> start() async {
    if (running) return; // 幂等守卫：双击同帧的理论竞态（Task 11 busy 先例）
    running = true;
    startedAt = DateTime.now();
    elapsedSeconds = 0;
    lastStopMessage = null; // 新一轮练习开始，清掉上一轮的防误触提示
    // wakelock 与计时解耦：常亮失败只降级，绝不阻塞计时（用户实测该调用可挂起）
    unawaited(WakelockPlus.enable().catchError((_) {}));
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      elapsedSeconds++;
      notifyListeners();
    });
    notifyListeners();
  }

  Future<void> stop({String? note}) async {
    _ticker?.cancel();
    _ticker = null;
    final start = startedAt;
    running = false;
    startedAt = null;
    unawaited(WakelockPlus.disable().catchError((_) {}));
    lastStopMessage = null;
    if (start != null) {
      final end = DateTime.now();
      final seconds = end.difference(start).inSeconds;
      // 防误触：误触启动几秒就停会污染打卡库与连续天数，不足 30 秒
      // 不写入；关窗自动保存例外（见 autoSaveNote 注释）。
      if (seconds < 30 && note != autoSaveNote) {
        lastStopMessage = '练习不足 30 秒，未计入打卡';
      } else {
        try {
          await _db.into(_db.practiceSessions).insert(
              PracticeSessionsCompanion.insert(
                  startedAt: start,
                  endedAt: end,
                  durationSeconds: seconds,
                  note: Value(note)));
        } catch (_) {
          // 写入失败不能让界面停在"还在计时"：下面的提示和通知照常进行，
          // 并把情况告诉用户。
          lastStopMessage = '练习记录没有保存成功，请检查存储空间';
        }
      }
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }
}
