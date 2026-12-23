import 'package:flutter/material.dart';

import '../../core/music/note.dart';
import '../../core/music/tuning.dart';
import '../../state/tuning_state.dart';
import '../theme.dart';

/// 打开「新建 / 复制 / 编辑」自定义调弦编辑器。
///
/// - [base] 非空且 [editing] 为 false：复制该预设为新的自定义预设。
/// - [editing] 非空：**编辑已有**的自定义调弦（2026-12-01 补齐）——保存
///   是更新原条目，不新建。
/// - [lockNotes] 为 true：六根弦音高**锁定不可改**（调弦直达的「保存
///   调弦」：音高来自曲谱，只让用户改名）。
///
/// 名称为空就地报错，不静默吞掉（旧版用 SnackBar，浮层一关就看不见了）。
///
/// 返回保存后的调弦（新建 = 新条目；编辑 = 更新后的条目）；取消/关闭
/// 返回 null。调用方据此做联动（如调弦直达的"自建同调弦"判定）。
Future<TuningPreset?> showPresetEditor(
  BuildContext context,
  TuningState state, {
  TuningPreset? base,
  TuningPreset? editing,
  bool lockNotes = false,
  String initialName = '',
}) async {
  final mq = MediaQuery.of(context);
  return showDialog<TuningPreset>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.42),
    builder: (_) => Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.all(24),
      child: SizedBox(
        // 只限宽：高度由内容决定（6 行弦 + 页头页脚，不撑满屏幕）。
        width: (mq.size.width * 0.9).clamp(320.0, 420.0),
        child: PresetEditor(
          state: state,
          base: base ?? editing,
          editing: editing,
          lockNotes: lockNotes,
          initialName: initialName,
        ),
      ),
    ),
  );
}

/// 删除自定义调弦前的确认（三处预设面板入口共用——2026-12-01 统一：
/// 此前调音器页有确认、和弦库/指板页直接删，行为不一致；删除不可撤销）。
/// 确认后删除；取消不动。预设面板本身保持打开（它监听 state 自动刷新）。
Future<void> confirmDeletePreset(
    BuildContext context, TuningState state, TuningPreset t) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('删除预设'),
      content: Text('确定删除「${t.name}」？此操作不可撤销。'),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消')),
        FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除')),
      ],
    ),
  );
  if (ok == true) await state.deleteCustom(t);
}

/// 自定义调弦编辑面板：名称 + 六根弦逐弦选音高。
class PresetEditor extends StatefulWidget {
  const PresetEditor({
    super.key,
    required this.state,
    this.base,
    this.editing,
    this.lockNotes = false,
    this.initialName = '',
  });

  final TuningState state;

  /// 非空 = 以该预设为底（复制，或被编辑的原条目）。
  final TuningPreset? base;

  /// 非空 = 编辑这条已有调弦（保存 = 更新）。
  final TuningPreset? editing;

  /// 六根弦音高锁定不可改。
  final bool lockNotes;

  /// 名称输入框初始值（空 = 按 base/editing 推导）。
  final String initialName;

  @override
  State<PresetEditor> createState() => _PresetEditorState();
}

class _PresetEditorState extends State<PresetEditor> {
  // 标准调弦各弦（6 弦 → 1 弦）的 midi：E2 A2 D3 G3 B3 E4。
  static const _stdMidi = [40, 45, 50, 55, 59, 64];

  late final TextEditingController _name;
  late final List<Note> _picked;
  String? _nameError;

  /// 每根弦的可选音高：标准调弦同一根弦的 −6 ~ +5 个半音（每种音名恰好
  /// 一个），与"没写八度时取离标准调弦最近的同音名、一样近取低"同一条
  /// 口径（2026-12-23 用户定：各弦可选项有范围且不同）。已有调弦的音高
  /// 超出范围时保留原值可选，免得编辑时被悄悄改掉。
  List<Note> _optionsFor(int i) {
    final lo = _stdMidi[i] - 6;
    final out = [for (var m = lo; m < lo + 12; m++) Note(m)];
    if (!out.contains(_picked[i])) out.add(_picked[i]);
    return out;
  }

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: _initialName());
    _picked = List<Note>.from(widget.base?.strings ??
        [
          Note.parse('E2'),
          Note.parse('A2'),
          Note.parse('D3'),
          Note.parse('G3'),
          Note.parse('B3'),
          Note.parse('E4'),
        ]);
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// 名称初值：显式指定 > 编辑/复制对象的名 > 空。
  String _initialName() {
    if (widget.initialName.isNotEmpty) return widget.initialName;
    final b = widget.base;
    if (b == null) return '';
    return widget.editing != null ? b.name : '${b.name} 副本';
  }

  bool get _isEditing => widget.editing != null;

  /// 编辑已有调弦时保存 = 更新原条目；音高锁定时不改音高。
  Future<void> _save() async {
    final trimmed = _name.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _nameError = '给它起个名字');
      return;
    }
    // "-暂存" 是调弦直达的临时调弦保留后缀（暂存识别靠它）：用户正式
    // 预设用这个后缀会被当成暂存误删（复核发现的数据丢失路径）。
    // 暂存转正（lockNotes）时初值已去掉后缀，正常不会触发。
    if (trimmed.endsWith(TuningState.stagingSuffix)) {
      setState(() => _nameError = '名字不能以「${TuningState.stagingSuffix}」结尾');
      return;
    }
    final editing = widget.editing;
    final notes = widget.lockNotes
        ? (editing?.strings ?? _picked).map((n) => n.name).toList()
        : _picked.map((n) => n.name).toList();
    // 查重（2026-12-01 用户定稿：音高 + 名字都查，命中即拦）。编辑时排除
    // 自己；暂存不参与（见 TuningState.findConflict）。
    final conflict =
        widget.state.findConflict(trimmed, notes, excludeId: editing?.id);
    if (conflict != null) {
      // 暂存转正撞上已有同音高调弦 = 这个调弦用户早就存过：不报错，
      // 直接复用已有的（切过去、暂存清掉）——用户定稿的智能复用。
      final sameNotes = conflict.strings.length == notes.length &&
          List.generate(notes.length, (i) => i)
              .every((i) => conflict.strings[i].name == notes[i]);
      if (widget.lockNotes && sameNotes) {
        await widget.state.select(conflict);
        await widget.state.clearStaging();
        if (mounted) Navigator.pop(context, conflict);
        return;
      }
      // 音高相同与名字相同分别提示。
      setState(() => _nameError = sameNotes
          ? '已有相同音高的调弦：「${conflict.name}」'
          : '名字已被使用：「${conflict.name}」是另一个调弦');
      return;
    }
    final TuningPreset saved;
    if (editing != null) {
      await widget.state.updateCustom(editing,
          name: trimmed, notes: widget.lockNotes ? null : notes);
      // updateCustom 后 custom 里 id 相同的那条即更新后的对象。
      saved = widget.state.custom.firstWhere((c) => c.id == editing.id);
    } else {
      saved = await widget.state
          .addCustom(trimmed, _picked.map((n) => n.name).toList());
    }
    if (mounted) Navigator.pop(context, saved);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    return Material(
      // 浮层家族统一 panel 暖灰（2026-11-04 走查：不可白底）。
      color: p.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        _header(context),
        Divider(height: 1, thickness: 1, color: p.rule),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _label(context, '名称'),
                const SizedBox(height: 6),
                TextField(
                  controller: _name,
                  autofocus: true,
                  onChanged: (_) {
                    if (_nameError != null) setState(() => _nameError = null);
                  },
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: widget.lockNotes
                        ? '例如：${widget.base?.name.replaceAll(TuningState.stagingSuffix, '') ?? '我的调弦'}'
                        : widget.editing != null
                            ? '给它换个名字'
                            : widget.base != null
                                ? '给副本起个名字'
                                : '例如：我常用的 Open C',
                    errorText: _nameError,
                    filled: true,
                    fillColor: p.ground,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 12),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: p.controlBorder)),
                    enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide(color: p.controlBorder)),
                  ),
                  style: TextStyle(fontSize: 15, color: p.ink),
                ),
                const SizedBox(height: 18),
                Row(children: [
                  _label(context, '六根弦音高'),
                  const SizedBox(width: 8),
                  Text(widget.lockNotes ? '音高由曲谱决定，不可修改' : '从低音到高音',
                      style: TextStyle(fontSize: 11, color: p.muted)),
                ]),
                const SizedBox(height: 8),
                for (var i = 0; i < 6; i++) _stringRow(context, i),
                const SizedBox(height: 4),
              ],
            ),
          ),
        ),
        Divider(height: 1, thickness: 1, color: p.rule),
        _footer(context),
      ]),
    );
  }

  Widget _header(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
      child: Row(children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                  _isEditing
                      ? (widget.lockNotes ? '给这个调弦起个名字' : '编辑调弦')
                      : (widget.base != null ? '复制为新调弦' : '新建调弦'),
                  style: TextStyle(
                      fontSize: 22,
                      height: 1.1,
                      color: p.ink)),
              const SizedBox(height: 3),
              Text(
                  _isEditing
                      ? (widget.lockNotes
                          ? '音高来自曲谱，只需给它起个名字'
                          : '改名或调整各弦音高')
                      : (widget.base != null
                          ? '保存后出现在「自定义」组'
                          : '保存后出现在「自定义」组，数量不限'),
                  style: TextStyle(fontSize: 12, color: p.muted)),
            ],
          ),
        ),
        IconButton(
          icon: const Icon(Icons.close, size: 20),
          tooltip: '关闭',
          color: p.muted,
          onPressed: () => Navigator.pop(context),
        ),
      ]),
    );
  }

  Widget _label(BuildContext context, String text) => Text(text,
      style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
          color: context.palette.muted));

  /// 单根弦一行：弦序标签 + 音高下拉。第 0 行是 6 弦（最低音）。
  /// 音高锁定时（lockNotes）下拉换只读文本行——禁用态下拉看着仍像可操作。
  Widget _stringRow(BuildContext context, int i) {
    final p = context.palette;
    final Widget picker;
    if (widget.lockNotes) {
      picker = Container(
        height: 40,
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: p.ground,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: p.controlBorder),
        ),
        child: Text(_picked[i].name,
            style: TextStyle(
                fontSize: 14,
                color: p.muted,
                fontFeatures: const [FontFeature.tabularFigures()])),
      );
    } else {
      picker = DropdownButtonFormField<Note>(
            // Flutter 3.47：value 已弃用，改用 initialValue。
            initialValue: _picked[i],
            isDense: true,
            isExpanded: true,
            dropdownColor: p.panel,
            // 显式给箭头颜色：这套色板下 M3 角色色偏淡，默认箭头几乎看不见。
            icon: Icon(Icons.expand_more, size: 18, color: p.muted),
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: p.ground,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: p.controlBorder)),
              enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: p.controlBorder)),
            ),
            style: TextStyle(
                fontSize: 14, color: p.ink, fontFeatures: const [
              FontFeature.tabularFigures()
            ]),
            items: [
              for (final n in _optionsFor(i))
                DropdownMenuItem(value: n, child: Text(n.name)),
            ],
            onChanged: (n) => setState(() {
              if (n != null) _picked[i] = n;
            }),
          );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(children: [
        SizedBox(
          width: 52,
          child: Text('${6 - i} 弦',
              style: TextStyle(
                  fontSize: 15,
                  color: p.ink)),
        ),
        Expanded(child: picker),
      ]),
    );
  }

  Widget _footer(BuildContext context) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
      child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          style: TextButton.styleFrom(foregroundColor: p.muted),
          child: const Text('取消'),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: _save,
          style: FilledButton.styleFrom(
            backgroundColor: p.primary,
            foregroundColor: p.ground,
            minimumSize: const Size(88, 40),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10)),
          ),
          child: const Text('保存'),
        ),
      ]),
    );
  }
}
