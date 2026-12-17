import 'package:flutter/material.dart';

import '../../core/score/practice_state.dart';
import '../theme.dart';
import 'ab_record_session.dart';

/// 紧凑的 AB 干录自检浮层面板（V1.4 规格 3.1；视觉对照 v13 演示页灵动岛
/// 上方的自录浮层）。无状态：数据全部由构造参数传入（调用方从
/// [AbRecordSession] 取并监听其通知重建），开始 / 停止 / 回放 / 删除 /
/// 开关变化都通过回调交给调用方，面板自己不碰会话与存储。
///
/// 形态：浮层卡（圆角 12 + 1px 描边、overlay 底），标题 + 主按钮 + 状态
/// 文字；有录音时展开回放区（打点开关 + 每条录音一行：序号时长、回放、
/// 删除）。红（negative）只用于"正在录音"与错误提示。
class RecPanel extends StatelessWidget {
  const RecPanel({
    super.key,
    required this.phase,
    required this.canStart,
    required this.recordings,
    required this.overlayTick,
    this.error,
    required this.onStart,
    required this.onStop,
    required this.onPlay,
    required this.onDelete,
    required this.onOverlayTickChanged,
  });

  /// 干录流程当前阶段（决定主按钮形态与状态文字）。
  final AbRecordPhase phase;

  /// AB 段是否有效（无效时空闲主按钮置灰，状态文字提示先设 AB）。
  final bool canStart;

  /// 可用录音（新到旧，调用方已与实际文件对照，最多 3 条）。
  final List<PracticeRecording> recordings;

  /// "回放叠轻打点校验拍子"开关当前值（由调用方保存，面板只上报变化）。
  final bool overlayTick;

  /// 出错 / 异常提示（非空时优先显示，红色）。
  final String? error;

  final VoidCallback onStart;
  final VoidCallback onStop;
  final void Function(PracticeRecording recording) onPlay;
  final void Function(PracticeRecording recording) onDelete;
  final ValueChanged<bool> onOverlayTickChanged;

  String get _statusText {
    if (error != null) return error!;
    switch (phase) {
      case AbRecordPhase.countIn:
        return '预备拍中…';
      case AbRecordPhase.recording:
        return '录音中…';
      case AbRecordPhase.idle:
        return canStart ? '录前先打 1 小节预备拍，谱声静音' : '先设好 A、B 两点';
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final alarming = error != null || phase == AbRecordPhase.recording;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: p.overlay,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.controlBorder),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('AB 段自检',
              style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w600, color: p.ink)),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _mainButton(p),
              const SizedBox(width: 8),
              Expanded(
                child: Text(_statusText,
                    style: TextStyle(
                        fontSize: 11,
                        color: alarming ? p.negative : p.muted)),
              ),
            ],
          ),
          // 规格里的"静音 / 耳机声提示"：录制期间谱声固定静音（避免外放
          // 串进麦克风），想同时听原曲只能戴耳机——这里说明清楚。
          if (phase == AbRecordPhase.idle && canStart) ...[
            const SizedBox(height: 6),
            Text('录制时谱面声音静音，避免外放串进麦克风；想跟着原曲练请戴耳机。',
                style: TextStyle(fontSize: 11, color: p.muted)),
          ],
          if (recordings.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(height: 1, color: p.border),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text('回放叠轻打点校验拍子',
                        style: TextStyle(fontSize: 11, color: p.muted)),
                  ),
                  Transform.scale(
                    scale: 0.75,
                    child: Switch(
                        value: overlayTick, onChanged: onOverlayTickChanged),
                  ),
                ],
              ),
            ),
            for (var i = 0; i < recordings.length; i++)
              _recRow(context, recordings[i], i),
          ],
        ],
      ),
    );
  }

  // 主按钮：空闲"● 开始干录 AB 段"（AB 无效置灰）；进行中"■ 停止录制"
  // （红调提示正在录音）。
  Widget _mainButton(GuitarBarPalette p) {
    final active = phase != AbRecordPhase.idle;
    final onTap = active ? onStop : (canStart ? onStart : null);
    final button = Material(
      color: active ? p.negative.withValues(alpha: 0.12) : p.panel,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
              color: active
                  ? p.negative.withValues(alpha: 0.45)
                  : p.controlBorder)),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 用内置图标而不是"● / ■"字符：字体里没有这些字形时会显示
              // 成方框。
              Icon(
                  active ? Icons.stop : Icons.fiber_manual_record,
                  size: active ? 10 : 8,
                  color: active ? p.negative : p.dataHue),
              const SizedBox(width: 5),
              Text(active ? '停止录制' : '开始干录 AB 段',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: active ? p.negative : p.ink)),
            ],
          ),
        ),
      ),
    );
    return onTap == null ? Opacity(opacity: 0.45, child: button) : button;
  }

  // 录音行：序号 + 时长（新到旧，最新一条是第 1 条）、回放、删除。
  Widget _recRow(BuildContext context, PracticeRecording r, int i) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Expanded(
            child: Text('第 ${i + 1} 条 · ${_fmtDur(r.durationMs)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 12,
                    color: p.ink,
                    fontFeatures: [FontFeature.tabularFigures()])),
          ),
          const SizedBox(width: 6),
          Material(
            color: p.panel,
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(color: p.border)),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => onPlay(r),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 内置图标（"▶"字符在部分字体里没有字形）。
                    Icon(Icons.play_arrow, size: 14, color: p.dataHue),
                    const SizedBox(width: 4),
                    Text('听我弹的',
                        style: TextStyle(fontSize: 11, color: p.ink)),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          SizedBox(
            width: 28,
            height: 28,
            child: Tooltip(
              message: '删除这条录音',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => onDelete(r),
                  child: Icon(Icons.delete_outline,
                      size: 16, color: p.muted),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // 时长毫秒 → m:ss。
  String _fmtDur(int ms) {
    final s = (ms / 1000).round();
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }
}
