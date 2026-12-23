import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/music/note.dart';
import '../../core/music/tuning.dart';
import '../../core/music/tuning_edit.dart';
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
  if (lockNotes) {
    // 曲谱暂存改名沿用原有只读布局与尺寸。
    return showDialog<TuningPreset>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      builder: (_) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: const EdgeInsets.all(24),
        child: SizedBox(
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

  return showDialog<TuningPreset>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.42),
    // 尺寸在弹窗自己的 context 上按当前 MediaQuery 算：旋转屏幕、软键盘
    // 弹出收起都会重算（2026-12-23 走查：打开时算一次会锁死在旧尺寸）。
    builder: (dialogContext) {
      final mq = MediaQuery.of(dialogContext);
      final insets = mq.padding;
      final safeW = math.max(0.0, mq.size.width - insets.horizontal);
      final targetW = math.min(safeW * 0.90, 520.0);
      // 窄屏缩小外边距，保证目标宽度可用；宽屏维持 24。
      final sideInset = math.max(0.0, math.min(24.0, (safeW - targetW) / 2));
      final usableH = math.max(
          0.0, mq.size.height - insets.vertical - mq.viewInsets.bottom);
      final maxH = usableH * 0.90;
      return Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding:
            EdgeInsets.symmetric(horizontal: sideInset, vertical: 12),
        child: LayoutBuilder(builder: (context, constraints) {
          final w = constraints.maxWidth.isFinite
              ? math.min(targetW, constraints.maxWidth)
              : targetW;
          final h = constraints.maxHeight.isFinite
              ? math.min(maxH, constraints.maxHeight)
              : maxH;
          return SizedBox(
            width: w,
            child: PresetEditor(
              state: state,
              base: base ?? editing,
              editing: editing,
              lockNotes: lockNotes,
              initialName: initialName,
              maxHeight: h,
            ),
          );
        }),
      );
    },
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

class _PianoKey {
  const _PianoKey(this.label, this.pc, [this.afterIndex]);
  final String label;
  final int pc;
  final int? afterIndex;
}

const List<_PianoKey> _naturalKeys = [
  _PianoKey('C', 0),
  _PianoKey('D', 2),
  _PianoKey('E', 4),
  _PianoKey('F', 5),
  _PianoKey('G', 7),
  _PianoKey('A', 9),
  _PianoKey('B', 11),
];

const List<_PianoKey> _sharpKeys = [
  _PianoKey('C♯', 1, 0),
  _PianoKey('D♯', 3, 1),
  _PianoKey('F♯', 6, 3),
  _PianoKey('G♯', 8, 4),
  _PianoKey('A♯', 10, 5),
];

String _pianoKeyId(String label) => label.replaceAll('♯', '#');

/// 自定义调弦编辑面板：名称 + 六弦选择器 + 八度选择 + 12 键共用键盘。
class PresetEditor extends StatefulWidget {
  const PresetEditor({
    super.key,
    required this.state,
    this.base,
    this.editing,
    this.lockNotes = false,
    this.initialName = '',
    this.maxHeight,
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

  /// 弹窗高度上限（由 showPresetEditor 按可用高度 90% 算好）。
  final double? maxHeight;

  @override
  State<PresetEditor> createState() => _PresetEditorState();
}

class _PresetEditorState extends State<PresetEditor> {
  late final TextEditingController _name;
  late final TextEditingController _quickText;
  late List<int> _notes;
  int _selectedIndex = 0;
  bool _octaveOpen = false;
  bool _quickOpen = false;
  bool _saving = false;
  String? _nameError;
  String? _quickError;
  String? _saveError;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: _initialName());
    _quickText = TextEditingController();
    final source = widget.base?.strings;
    _notes = source != null && source.length == 6
        ? [for (final n in source) n.midi]
        : List<int>.from(standardTuningMidis);
  }

  @override
  void dispose() {
    _name.dispose();
    _quickText.dispose();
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

  String get _title => _isEditing
      ? (widget.lockNotes ? '给这个调弦起个名字' : '编辑调弦')
      : (widget.base != null ? '复制为新调弦' : '新建调弦');

  String get _subtitle => _isEditing
      ? (widget.lockNotes ? '音高来自曲谱，只需给它起个名字' : '改名或调整各弦音高')
      : (widget.base != null
          ? '保存后出现在「自定义」组'
          : '保存后出现在「自定义」组，数量不限');

  void _reset() {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _notes = List<int>.from(standardTuningMidis);
      _selectedIndex = 0;
      _octaveOpen = false;
      _nameError = null;
      _saveError = null;
    });
  }

  void _pressNote(int pc) {
    if (widget.lockNotes) return;
    FocusScope.of(context).unfocus();
    setState(() {
      final cur = _notes[_selectedIndex];
      if (Note(cur).pitchClass != pc) {
        final ref = standardTuningMidis[_selectedIndex];
        _notes = List<int>.from(_notes)
          ..[_selectedIndex] = nearestMidiForPitchClass(pc, ref);
      }
      _octaveOpen = false;
      _nameError = null;
      if (_selectedIndex < 5) _selectedIndex++;
    });
  }

  void _onStringTap(int index) {
    FocusScope.of(context).unfocus();
    setState(() {
      if (_selectedIndex == index) {
        _octaveOpen = !_octaveOpen;
      } else {
        _selectedIndex = index;
        _octaveOpen = false;
      }
    });
  }

  void _pickOctave(Note n) {
    FocusScope.of(context).unfocus();
    setState(() {
      _notes = List<int>.from(_notes)..[_selectedIndex] = n.midi;
      _octaveOpen = false;
      _nameError = null;
    });
  }

  void _openQuick() {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _quickOpen = true;
      _quickError = null;
    });
  }

  void _closeQuick() {
    FocusScope.of(context).unfocus();
    setState(() {
      _quickOpen = false;
      _quickError = null;
    });
  }

  void _applyQuick() {
    final result = parseSixNoteTuning(_quickText.text);
    if (!result.ok) {
      setState(() => _quickError = result.error);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _notes = List<int>.from(result.midis!);
      _selectedIndex = 0;
      _octaveOpen = false;
      _quickOpen = false;
      _quickError = null;
      _nameError = null;
      _quickText.clear();
    });
  }

  void _handleClose() {
    // 保存进行中不能退出：写入随后完成，但调用方拿到的是 null（以为取消），
    // 出现"已入库却没联动"的脏状态（2026-12-23 走查）。
    if (_saving) return;
    if (_quickOpen) {
      _closeQuick();
    } else {
      Navigator.pop(context);
    }
  }

  /// 编辑已有调弦时保存 = 更新原条目；音高锁定时不改音高。
  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    final trimmed = _name.text.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _saving = false;
        _nameError = '给它起个名字';
      });
      return;
    }
    // "-暂存" 是调弦直达的临时调弦保留后缀（暂存识别靠它）：用户正式
    // 预设用这个后缀会被当成暂存误删（复核发现的数据丢失路径）。
    // 暂存转正（lockNotes）时初值已去掉后缀，正常不会触发。
    if (trimmed.endsWith(TuningState.stagingSuffix)) {
      setState(() {
        _saving = false;
        _nameError = '名字不能以「${TuningState.stagingSuffix}」结尾';
      });
      return;
    }
    final editing = widget.editing;
    final notes = widget.lockNotes
        ? (editing?.strings ?? [for (final m in _notes) Note(m)])
            .map((n) => n.name)
            .toList()
        : [for (final m in _notes) Note(m).name];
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
      setState(() {
        _saving = false;
        _nameError = sameNotes
            ? '已有相同音高的调弦：「${conflict.name}」'
            : '名字已被使用：「${conflict.name}」是另一个调弦';
      });
      return;
    }
    if (!widget.lockNotes) {
      final warning = highNoteWarningText(_notes);
      if (warning.isNotEmpty) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('目标音偏高'),
            content: Text(warning),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: const Text('取消')),
              FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: const Text('仍要保存')),
            ],
          ),
        );
        if (!mounted) return;
        if (confirmed != true) {
          setState(() => _saving = false);
          return;
        }
      }
    }
    try {
      final TuningPreset saved;
      if (editing != null) {
        await widget.state.updateCustom(editing,
            name: trimmed, notes: widget.lockNotes ? null : notes);
        // updateCustom 后 custom 里 id 相同的那条即更新后的对象。
        saved = widget.state.custom.firstWhere((c) => c.id == editing.id);
      } else {
        saved = await widget.state.addCustom(trimmed, notes);
      }
      if (mounted) Navigator.pop(context, saved);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveError = '保存失败，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final mq = MediaQuery.of(context);
    final limitH = widget.maxHeight ?? mq.size.height * 0.9;
    final body = Material(
      // 浮层家族统一 panel 暖灰（2026-11-04 走查：不可白底）。
      color: p.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: limitH),
        child: LayoutBuilder(builder: (context, constraints) {
          final width = constraints.maxWidth.isFinite ? constraints.maxWidth : 420.0;
          final hPad = width >= 480 ? 24.0 : (width >= 360 ? 16.0 : 12.0);
          if (widget.lockNotes) return _buildLocked(context, hPad);
          if (_quickOpen) return _buildQuickLayer(context, hPad);
          return _buildEditable(context, width, hPad);
        }),
      ),
    );
    if (widget.lockNotes) {
      return PopScope(canPop: !_saving, child: body);
    }
    return PopScope(
      // 保存中拦系统返回；快捷输入子层打开时返回只关子层。
      canPop: !_quickOpen && !_saving,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _quickOpen && !_saving) _closeQuick();
      },
      child: body,
    );
  }

  Widget _buildEditable(BuildContext context, double width, double hPad) {
    final p = context.palette;
    final warning = highNoteWarningText(_notes);
    final innerW = math.max(0.0, width - hPad * 2);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Padding(
        padding: EdgeInsets.fromLTRB(hPad, 14, hPad / 2 + 4, 8),
        child: Row(children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 22, height: 1.1, color: p.ink)),
                const SizedBox(height: 3),
                Text(_subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.muted)),
              ],
            ),
          ),
          _headerIcon(context, '重置', Icons.restart_alt, _saving ? null : _reset),
          _headerIcon(
              context, '快捷输入', Icons.keyboard_outlined, _saving ? null : _openQuick),
          _headerIcon(context, '关闭', Icons.close, _saving ? null : _handleClose),
        ]),
      ),
      Divider(height: 1, thickness: 1, color: p.rule),
      Flexible(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _label(context, '名称'),
              const SizedBox(height: 6),
              _nameField(context),
              const SizedBox(height: 14),
              _label(context, '六根弦音高'),
              const SizedBox(height: 8),
              _stringSelector(context, innerW),
              if (_octaveOpen) ...[
                const SizedBox(height: 8),
                _octaveChooser(context),
              ],
              if (warning.isNotEmpty) ...[
                const SizedBox(height: 8),
                _warningText(context, warning),
              ],
              const SizedBox(height: 12),
              _keyboard(context, innerW),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
      if (_saveError != null)
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 8),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(_saveError!,
                style: TextStyle(fontSize: 12, color: p.negative)),
          ),
        ),
      Divider(height: 1, thickness: 1, color: p.rule),
      _footer(context, hPad),
    ]);
  }

  Widget _headerIcon(BuildContext context, String tooltip, IconData icon,
      VoidCallback? onPressed) {
    final p = context.palette;
    return IconButton(
      icon: Icon(icon, size: 20),
      tooltip: tooltip,
      color: p.muted,
      style: IconButton.styleFrom(
        minimumSize: const Size(48, 48),
        padding: EdgeInsets.zero,
      ),
      onPressed: onPressed,
    );
  }

  Widget _warningText(BuildContext context, String warning) {
    final p = context.palette;
    return Container(
      key: const Key('high-note-warning'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: p.activePill,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.dataHue.withValues(alpha: 0.5)),
      ),
      child: Text(warning,
          style: TextStyle(fontSize: 12, height: 1.3, color: p.dataHue)),
    );
  }

  Widget _nameField(BuildContext context) {
    final p = context.palette;
    final hint = widget.lockNotes
        ? '例如：${widget.base?.name.replaceAll(TuningState.stagingSuffix, '') ?? '我的调弦'}'
        : widget.editing != null
            ? '给它换个名字'
            : widget.base != null
                ? '给副本起个名字'
                : '例如：我常用的 Open C';
    return TextField(
      key: const Key('preset-name'),
      controller: _name,
      autofocus: false,
      onTapOutside: (_) => FocusScope.of(context).unfocus(),
      onChanged: (_) {
        if (_nameError != null) setState(() => _nameError = null);
      },
      decoration: InputDecoration(
        isDense: true,
        hintText: hint,
        errorText: _nameError,
        filled: true,
        fillColor: p.ground,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: p.controlBorder)),
        enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: p.controlBorder)),
      ),
      style: TextStyle(fontSize: 15, color: p.ink),
    );
  }

  Widget _stringSelector(BuildContext context, double availableWidth) {
    const gap = 4.0;
    const minCell = 48.0;
    final totalW = math.max(availableWidth, 6 * minCell + 5 * gap);
    final cellW = (totalW - 5 * gap) / 6;
    final row = SizedBox(
      width: totalW,
      child: Row(children: [
        for (var i = 0; i < 6; i++) ...[
          SizedBox(
            key: ValueKey('string-${6 - i}'),
            width: cellW,
            height: 56,
            child: _stringCell(context, i),
          ),
          if (i < 5) const SizedBox(width: gap),
        ],
      ]),
    );
    if (totalW > availableWidth + 0.01) {
      return SingleChildScrollView(
          scrollDirection: Axis.horizontal, child: row);
    }
    return row;
  }

  Widget _stringCell(BuildContext context, int i) {
    final p = context.palette;
    final selected = _selectedIndex == i;
    final note = Note(_notes[i]);
    return Material(
      color: selected ? p.activePill : p.ground,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
            color: selected ? p.dataHue : p.controlBorder,
            width: selected ? 1.4 : 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _onStringTap(i),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('${6 - i} 弦',
                      style: TextStyle(fontSize: 11, color: p.muted)),
                  const SizedBox(height: 2),
                  Text(note.name,
                      style: TextStyle(
                          fontSize: 16,
                          color: p.ink,
                          fontFeatures: const [
                            FontFeature.tabularFigures()
                          ])),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _octaveChooser(BuildContext context) {
    final p = context.palette;
    final current = Note(_notes[_selectedIndex]);
    final choices = octaveChoicesForPitchClass(current.pitchClass);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final n in choices)
          ConstrainedBox(
            key: ValueKey('octave-${n.name}'),
            // 触控区至少 48×48（2026-12-23 走查：原来只限高，宽度随文字不足 48）。
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            child: Material(
              color: n.midi == current.midi ? p.activePill : p.ground,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(
                    color: n.midi == current.midi
                        ? p.dataHue
                        : p.controlBorder,
                    width: n.midi == current.midi ? 1.4 : 1),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => _pickOctave(n),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Center(
                    widthFactor: 1.0,
                    child: Text(n.name,
                        style: TextStyle(
                            fontSize: 14,
                            color: p.ink,
                            fontFeatures: const [
                              FontFeature.tabularFigures()
                            ])),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _keyboard(BuildContext context, double availableWidth) {
    final p = context.palette;
    final currentPc = Note(_notes[_selectedIndex]).pitchClass;
    const keyH = 48.0;
    var gap = 8.0;
    var keyW = (availableWidth - gap * 6) / 7;
    if (keyW < 48) {
      gap = 4.0;
      keyW = (availableWidth - gap * 6) / 7;
    }
    var contentW = availableWidth;
    if (keyW < 48) {
      keyW = 48;
      contentW = 7 * keyW + 6 * gap;
    }

    Widget keyButton(_PianoKey k) {
      final selected = k.pc == currentPc;
      return SizedBox(
        key: ValueKey('piano-${_pianoKeyId(k.label)}'),
        width: keyW,
        height: keyH,
        child: Material(
          color: selected ? p.activePill : p.ground,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(
                color: selected ? p.dataHue : p.controlBorder,
                width: selected ? 1.4 : 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _pressNote(k.pc),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(k.label,
                      style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                          color: p.ink)),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final topRow = SizedBox(
      width: contentW,
      height: keyH,
      child: Stack(children: [
        for (final k in _sharpKeys)
          Positioned(
            left: (k.afterIndex! + 0.5) * (keyW + gap),
            top: 0,
            child: keyButton(k),
          ),
      ]),
    );
    final bottomRow = Row(mainAxisSize: MainAxisSize.min, children: [
      for (var i = 0; i < _naturalKeys.length; i++) ...[
        keyButton(_naturalKeys[i]),
        if (i < _naturalKeys.length - 1) SizedBox(width: gap),
      ],
    ]);
    final stack = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [topRow, const SizedBox(height: 6), bottomRow],
    );
    if (contentW > availableWidth + 0.01) {
      return SingleChildScrollView(
          scrollDirection: Axis.horizontal, child: stack);
    }
    return stack;
  }

  Widget _buildQuickLayer(BuildContext context, double hPad) {
    final p = context.palette;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Padding(
        padding: EdgeInsets.fromLTRB(hPad, 14, hPad / 2 + 4, 8),
        child: Row(children: [
          Expanded(
            child: Text('快捷输入',
                style: TextStyle(fontSize: 20, height: 1.1, color: p.ink)),
          ),
          _headerIcon(context, '关闭', Icons.close, _closeQuick),
        ]),
      ),
      Divider(height: 1, thickness: 1, color: p.rule),
      Flexible(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('按第 6 弦到第 1 弦输入六个音名，支持粘贴。',
                  style: TextStyle(fontSize: 12, color: p.muted)),
              const SizedBox(height: 8),
              TextField(
                key: const Key('quick-input-field'),
                controller: _quickText,
                autofocus: true,
                minLines: 1,
                maxLines: 3,
                onTapOutside: (_) => FocusScope.of(context).unfocus(),
                onChanged: (_) {
                  if (_quickError != null) setState(() => _quickError = null);
                },
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '例如：D2 A2 D3 F#3 B3 D4',
                  errorText: _quickError,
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
            ],
          ),
        ),
      ),
      Divider(height: 1, thickness: 1, color: p.rule),
      Padding(
        padding: EdgeInsets.fromLTRB(hPad, 10, hPad, 12),
        child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
          TextButton(
            onPressed: _closeQuick,
            style: TextButton.styleFrom(foregroundColor: p.muted),
            child: const Text('取消'),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: _applyQuick,
            style: FilledButton.styleFrom(
              backgroundColor: p.primary,
              foregroundColor: p.ground,
              minimumSize: const Size(88, 40),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
            ),
            child: const Text('应用'),
          ),
        ]),
      ),
    ]);
  }

  Widget _buildLocked(BuildContext context, double hPad) {
    final p = context.palette;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
        child: Row(children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_title,
                    style: TextStyle(
                        fontSize: 22, height: 1.1, color: p.ink)),
                const SizedBox(height: 3),
                Text(_subtitle,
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
      ),
      Divider(height: 1, thickness: 1, color: p.rule),
      Flexible(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _label(context, '名称'),
              const SizedBox(height: 6),
              _nameField(context),
              const SizedBox(height: 18),
              Row(children: [
                _label(context, '六根弦音高'),
                const SizedBox(width: 8),
                Text('音高由曲谱决定，不可修改',
                    style: TextStyle(fontSize: 11, color: p.muted)),
              ]),
              const SizedBox(height: 8),
              for (var i = 0; i < 6; i++) _lockedStringRow(context, i),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
      Divider(height: 1, thickness: 1, color: p.rule),
      _footer(context, 20),
    ]);
  }

  Widget _lockedStringRow(BuildContext context, int i) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(children: [
        SizedBox(
          width: 52,
          child: Text('${6 - i} 弦', style: TextStyle(fontSize: 15, color: p.ink)),
        ),
        Expanded(
          child: Container(
            height: 40,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: p.ground,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.controlBorder),
            ),
            child: Text(Note(_notes[i]).name,
                style: TextStyle(
                    fontSize: 14,
                    color: p.muted,
                    fontFeatures: const [FontFeature.tabularFigures()])),
          ),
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

  Widget _footer(BuildContext context, double hPad) {
    final p = context.palette;
    return Padding(
      padding: EdgeInsets.fromLTRB(hPad, 10, hPad, 12),
      child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          style: TextButton.styleFrom(foregroundColor: p.muted),
          child: const Text('取消'),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: _saving ? null : _save,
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
