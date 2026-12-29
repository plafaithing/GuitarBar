import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../audio/guitar_audition.dart';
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
/// - [audition] 点按试听能力（默认全应用共享实例，测试可注入替身）。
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
  GuitarAudition? audition,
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
              audition: audition,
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
  if (ok == true) {
    try {
      await state.deleteCustom(t);
    } on StateError {
      // 已不存在（别的入口已删）：deleteCustom 已重载状态，不算失败。
    }
  }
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
    this.audition,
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

  /// 点按试听能力（默认全应用共享实例）。
  final GuitarAudition? audition;

  @override
  State<PresetEditor> createState() => _PresetEditorState();
}

class _PresetEditorState extends State<PresetEditor>
    with SingleTickerProviderStateMixin {
  static const _auditionSource = 'preset-editor';

  late final TextEditingController _name;
  late final TextEditingController _quickText;
  final FocusNode _nameFocus = FocusNode();
  final FocusNode _quickFocus = FocusNode();
  final List<GlobalKey> _stringKeys =
      List.generate(6, (_) => GlobalKey(debugLabel: 'string-cell'));
  final GlobalKey _quickAreaKey = GlobalKey(debugLabel: 'quick-area');
  final GlobalKey _bodyKey = GlobalKey(debugLabel: 'editable-body');
  late final AnimationController _quickAnim;
  late List<int> _notes;
  int _selectedIndex = 0;
  bool _octaveOpen = false;
  bool _octaveHintSeen = false;
  bool _quickOpen = false;
  bool _flats = false;
  bool _soundOn = false;
  bool _saving = false;
  String? _nameError;
  String? _quickError;
  String? _saveError;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: _initialName());
    _quickText = TextEditingController();
    _quickAnim = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 200));
    _nameFocus.addListener(_onNameFocusChange);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    final source = widget.base?.strings;
    _notes = source != null && source.length == 6
        ? [for (final n in source) n.midi]
        : List<int>.from(standardTuningMidis);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    if (!widget.lockNotes) _audition.stop(_auditionSource);
    _nameFocus.removeListener(_onNameFocusChange);
    _quickAnim.dispose();
    _name.dispose();
    _quickText.dispose();
    _nameFocus.dispose();
    _quickFocus.dispose();
    super.dispose();
  }

  void _onNameFocusChange() {
    if (mounted) setState(() {});
  }

  /// Esc 走全局硬件键盘链路：输入框失焦后焦点回到路由 FocusScope，外层
  /// Focus.onKeyEvent 收不到按键；这里只处理当前弹窗路由。
  bool _onHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return false;
    }
    if (!mounted) return false;
    final route = ModalRoute.of(context);
    if (route == null || !route.isCurrent) return false;
    if (_saving) return true;
    _handleClose();
    return true;
  }

  GuitarAudition get _audition => widget.audition ?? GuitarAudition.I;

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

  bool get _reduceMotion => MediaQuery.of(context).disableAnimations;

  /// 界面显示名：沿用 Note.label(flats:) 的拼写，换成界面用 ♯ / ♭ 字符。
  String _displayName(Note n) =>
      n.label(flats: _flats).replaceAll('#', '♯').replaceAll('b', '♭');

  /// 单个音名（不带八度）的显示文字，如 C / C♯ / D♭。
  String _pitchLabel(int pitchClass) {
    final full = _displayName(Note(60 + ((pitchClass % 12) + 12) % 12));
    return full.substring(0, full.length - 1);
  }

  String _cleanLabel(Note n) => _displayName(n);

  void _preview(int index, int midi) {
    if (!_soundOn) return;
    final audition = _audition;
    final a4 = widget.state.a4;
    unawaited(() async {
      try {
        await audition.playNote(
          source: _auditionSource,
          stringNumber: 6 - index,
          midi: midi,
          a4: a4,
        );
      } catch (_) {
        // 播放失败不影响编辑与保存。
      }
    }());
  }

  void _revealString(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _stringKeys[index].currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.5,
        duration: _reduceMotion
            ? Duration.zero
            : const Duration(milliseconds: 150),
        curve: Curves.easeOut,
      );
    });
  }

  void _revealQuick() {
    final ctx = _quickAreaKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      alignment: 0.5,
      duration: _reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 160),
      curve: Curves.easeOut,
    );
  }

  void _reset() {
    if (_saving) return;
    if (!_quickOpen) FocusScope.of(context).unfocus();
    setState(() {
      _notes = List<int>.from(standardTuningMidis);
      _selectedIndex = 0;
      _octaveOpen = false;
      _octaveHintSeen = false;
      _quickText.clear();
      _quickError = null;
      _nameError = null;
      _saveError = null;
    });
    _revealString(0);
  }

  void _pressNote(int pc) {
    if (widget.lockNotes) return;
    if (_quickOpen) _setQuickOpen(false);
    FocusScope.of(context).unfocus();
    final index = _selectedIndex;
    final cur = _notes[index];
    final entered = Note(cur).pitchClass == pc
        ? cur
        : nearestMidiForPitchClass(pc, standardTuningMidis[index]);
    final nextIndex = index < 5 ? index + 1 : 5;
    setState(() {
      if (entered != cur) {
        _notes = List<int>.from(_notes)..[index] = entered;
      }
      _octaveOpen = false;
      _nameError = null;
      _selectedIndex = nextIndex;
    });
    _preview(index, entered);
    _revealString(nextIndex);
  }

  void _onStringTap(int index) {
    if (_quickOpen) _setQuickOpen(false);
    FocusScope.of(context).unfocus();
    setState(() {
      if (_selectedIndex == index) {
        _octaveOpen = !_octaveOpen;
        if (_octaveOpen) _octaveHintSeen = true;
      } else {
        _selectedIndex = index;
        _octaveOpen = false;
      }
    });
    _preview(index, _notes[index]);
  }

  void _pickOctave(Note n) {
    if (_quickOpen) _setQuickOpen(false);
    FocusScope.of(context).unfocus();
    final index = _selectedIndex;
    setState(() {
      _notes = List<int>.from(_notes)..[index] = n.midi;
      _octaveOpen = false;
      _nameError = null;
    });
    _preview(index, n.midi);
  }

  void _toggleFlats() {
    setState(() => _flats = !_flats);
  }

  void _toggleSound() {
    final on = !_soundOn;
    setState(() => _soundOn = on);
    if (on) {
      _preview(_selectedIndex, _notes[_selectedIndex]);
    } else {
      _audition.stop(_auditionSource);
    }
  }

  void _setQuickOpen(bool open) {
    if (_saving) return;
    if (open) {
      _quickError = null;
      _octaveOpen = false;
    }
    _quickOpen = open;
    if (_reduceMotion) {
      _quickAnim.value = open ? 1.0 : 0.0;
      setState(() {});
    } else {
      setState(() {});
      if (open) {
        _quickAnim.forward();
      } else {
        _quickAnim.reverse();
      }
    }
    if (open) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_quickOpen) return;
        _quickFocus.requestFocus();
        _revealQuick();
      });
    } else {
      _quickFocus.unfocus();
    }
  }

  bool get _quickTextHasFlat => RegExp(r'[A-Ga-g][b♭]').hasMatch(_quickText.text);
  bool get _quickTextHasSharp =>
      _quickText.text.contains('#') || _quickText.text.contains('♯');

  void _applyQuick() {
    final result = parseSixNoteTuning(_quickText.text);
    if (!result.ok) {
      setState(() => _quickError = result.error);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _revealQuick();
      });
      return;
    }
    final wantFlat = _quickTextHasFlat;
    final wantSharp = _quickTextHasSharp;
    FocusScope.of(context).unfocus();
    setState(() {
      _notes = List<int>.from(result.midis!);
      _selectedIndex = 0;
      _octaveOpen = false;
      _quickOpen = false;
      _quickError = null;
      _nameError = null;
      _quickText.clear();
      if (wantFlat) {
        _flats = true;
      } else if (wantSharp) {
        _flats = false;
      }
    });
    if (_reduceMotion) {
      _quickAnim.value = 0.0;
    } else {
      _quickAnim.reverse();
    }
    _revealString(0);
  }

  void _handleClose() {
    // 保存进行中不能退出：写入随后完成，但调用方拿到的是 null（以为取消），
    // 出现"已入库却没联动"的脏状态（2026-12-23 走查）。
    if (_saving) return;
    if (_quickOpen) {
      _setQuickOpen(false);
      return;
    }
    if (_octaveOpen) {
      setState(() => _octaveOpen = false);
      return;
    }
    Navigator.pop(context);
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
    // 自己；暂存不参与（见 TuningState.findConflict）。音高按 MIDI 逐弦比。
    final conflict =
        widget.state.findConflict(trimmed, notes, excludeId: editing?.id);
    if (conflict != null) {
      final midis = tuningMidis(notes);
      final sameNotes =
          midis != null && presetMatchesMidis(conflict.strings, midis);
      if (widget.lockNotes && sameNotes && editing != null) {
        // 暂存转正撞上已有同音高调弦 = 这个调弦用户早就存过：不报错，
        // 直接复用已有的（切过去、暂存清掉）——用户定稿的智能复用。
        // 切换 + 清理在同一个数据库事务里提交（state.reuseStaging）；失败
        // 就整个回滚，留在弹窗里提示重试。
        try {
          await widget.state.reuseStaging(editing, conflict);
        } catch (_) {
          if (!mounted) return;
          setState(() {
            _saving = false;
            _saveError = '保存失败，请重试';
          });
          return;
        }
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
          final width =
              constraints.maxWidth.isFinite ? constraints.maxWidth : 420.0;
          final narrow = MediaQuery.sizeOf(context).width <= 460;
          final hPad = narrow ? 12.0 : 24.0;
          if (widget.lockNotes) return _buildLocked(context, hPad);
          return _buildEditable(context, width, hPad, narrow,
              constraints.maxHeight);
        }),
      ),
    );
    if (widget.lockNotes) {
      return PopScope(canPop: !_saving, child: body);
    }
    return PopScope(
      // 保存中拦系统返回；快捷输入 / 八度展开时返回先收起子层。
      canPop: !_quickOpen && !_octaveOpen && !_saving,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || _saving) return;
        if (_quickOpen) {
          _setQuickOpen(false);
        } else if (_octaveOpen) {
          setState(() => _octaveOpen = false);
        }
      },
      child: body,
    );
  }

  Widget _buildEditable(BuildContext context, double width, double hPad,
      bool narrow, double maxH) {
    final innerW = math.max(0.0, width - hPad * 2);
    final tiny = maxH.isFinite && maxH < 240;
    final p = context.palette;
    final header = _editableHeader(context, hPad, narrow);
    // body 用 GlobalKey：极低高度整层滚动 / 常态中部滚动切换时只迁移
    // 元素不重建，输入框焦点与软键盘不会被连带收起。
    final body = Padding(
      key: _bodyKey,
      padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: _editableFields(context, innerW, narrow),
      ),
    );
    final saveError = _saveError == null
        ? null
        : Padding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(_saveError!,
                  style: TextStyle(fontSize: 12, color: p.negative)),
            ),
          );
    final footer = _editableFooter(context, hPad, narrow);
    if (tiny) {
      return SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            header,
            body,
            ?saveError,
            footer,
          ],
        ),
      );
    }
    return Column(mainAxisSize: MainAxisSize.min, children: [
      header,
      Flexible(child: SingleChildScrollView(child: body)),
      ?saveError,
      footer,
    ]);
  }

  List<Widget> _editableFields(
      BuildContext context, double innerW, bool narrow) {
    final warning = highNoteWarningText(_notes);
    return [
      _nameRow(context),
      if (_nameError != null)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(_nameError!,
              style: TextStyle(fontSize: 12, color: context.palette.negative)),
        ),
      const SizedBox(height: 20),
      _stringSelector(context, innerW, narrow),
      if (!_octaveOpen && !_octaveHintSeen)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            '再点选中弦可换八度',
            key: const Key('octave-hint'),
            style: TextStyle(fontSize: 12, color: context.palette.muted),
          ),
        ),
      if (_octaveOpen) ...[
        const SizedBox(height: 8),
        _octaveChooser(context),
      ],
      _quickSection(context),
      _keyboard(context, innerW, narrow),
      if (warning.isNotEmpty) _warningText(context, warning),
      const SizedBox(height: 4),
    ];
  }

  Widget _editableHeader(
      BuildContext context, double hPad, bool narrow) {
    final p = context.palette;
    return Padding(
      padding: EdgeInsets.fromLTRB(
          hPad, 8, math.max(0.0, hPad - 8), 8),
      child: Row(children: [
        Expanded(
          child: Text(
            _title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: narrow ? 18 : 19,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.5,
              height: 1.2,
              color: p.ink,
            ),
          ),
        ),
        _headerIcon(
            context, const Key('header-reset'), '重置', Icons.restart_alt,
            _saving ? null : _reset),
        _headerIcon(
            context,
            const Key('header-quick'),
            '快捷输入',
            Icons.keyboard_outlined,
            _saving ? null : () => _setQuickOpen(!_quickOpen),
            selected: _quickOpen),
        _headerIcon(context, const Key('header-close'), '关闭', Icons.close,
            _saving ? null : _handleClose),
      ]),
    );
  }

  Widget _headerIcon(
      BuildContext context, Key key, String tooltip, IconData icon,
      VoidCallback? onPressed,
      {bool? selected}) {
    final p = context.palette;
    final active = selected == true;
    return Semantics(
      key: key,
      button: true,
      selected: selected,
      label: tooltip,
      onTap: onPressed,
      child: ExcludeSemantics(
        child: IconButton(
          icon: Icon(icon, size: 21),
          tooltip: tooltip,
          color: active ? p.dataHue : p.muted,
          style: IconButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: EdgeInsets.zero,
          ),
          onPressed: onPressed,
        ),
      ),
    );
  }

  Widget _nameRow(BuildContext context) {
    final p = context.palette;
    final focused = _nameFocus.hasFocus;
    final hint = widget.editing != null
        ? '给它换个名字'
        : widget.base != null
            ? '给副本起个名字'
            : '输入调弦名称';
    return Container(
      margin: const EdgeInsets.only(top: 10),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
              color: focused ? p.dataHue : p.border, width: 1),
        ),
      ),
      child: Row(children: [
        Text('名称', style: TextStyle(fontSize: 14, height: 1.25, color: p.muted)),
        const SizedBox(width: 18),
        Expanded(
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: TextField(
              key: const Key('preset-name'),
              controller: _name,
              focusNode: _nameFocus,
              maxLines: 1,
              autofocus: false,
              textAlignVertical: TextAlignVertical.center,
              onTapOutside: (_) => FocusScope.of(context).unfocus(),
              onChanged: (_) {
                if (_nameError != null) setState(() => _nameError = null);
              },
              style: TextStyle(fontSize: 16, height: 1.25, color: p.ink),
              cursorColor: p.dataHue,
              decoration: InputDecoration(
                isDense: true,
                filled: false,
                hintText: hint,
                hintStyle:
                    TextStyle(fontSize: 16, height: 1.25, color: p.muted),
                contentPadding: const EdgeInsets.symmetric(vertical: 14),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _warningText(BuildContext context, String warning) {
    final p = context.palette;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Text(
        warning,
        key: const Key('high-note-warning'),
        style: TextStyle(fontSize: 14, height: 1.6, color: p.dataHue),
      ),
    );
  }

  Widget _stringSelector(
      BuildContext context, double availableWidth, bool narrow) {
    const minCell = 48.0;
    const gap = 1.0;
    final contentW = math.max(availableWidth, 6 * minCell + 5 * gap);
    final cellW = (contentW - 5 * gap) / 6;
    final noteSize = narrow ? 22.0 : 27.0;
    final moveDur = _reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 150);
    final row = SizedBox(
      width: contentW,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: 68,
            child: Row(children: [
              for (var i = 0; i < 6; i++) ...[
                SizedBox(
                  width: cellW,
                  child: _stringCell(context, i, noteSize),
                ),
                if (i < 5) const SizedBox(width: gap),
              ],
            ]),
          ),
          SizedBox(
            height: 3,
            width: contentW,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                AnimatedPositioned(
                  key: const Key('string-indicator'),
                  duration: moveDur,
                  curve: Curves.easeOut,
                  left: _selectedIndex * (cellW + gap) + cellW / 2 - 16,
                  top: 0,
                  width: 32,
                  height: 3,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: context.palette.dataHue,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    if (contentW > availableWidth + 0.01) {
      return SingleChildScrollView(
          scrollDirection: Axis.horizontal, child: row);
    }
    return row;
  }

  Widget _stringCell(BuildContext context, int i, double noteSize) {
    final p = context.palette;
    final selected = _selectedIndex == i;
    final note = Note(_notes[i]);
    final label = _cleanLabel(note);
    final nameColor = selected ? p.dataHue : p.ink;
    final numColor = selected ? p.dataHue : p.muted;
    final cell = Column(
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${6 - i} 弦',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.2,
                  color: numColor,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
              if (selected)
                AnimatedRotation(
                  turns: _octaveOpen ? 0.5 : 0.0,
                  duration: _reduceMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 150),
                  child: Icon(Icons.keyboard_arrow_down,
                      size: 14, color: p.dataHue),
                ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: _noteLabel(note, noteSize, nameColor, selected),
            ),
          ),
        ),
      ],
    );
    return Semantics(
      key: ValueKey('string-${6 - i}'),
      button: true,
      selected: selected,
      label: '第${6 - i}弦 $label',
      hint: selected ? '再点一次选择八度' : '选择第${6 - i}弦',
      onTap: () => _onStringTap(i),
      child: ExcludeSemantics(
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: _stringKeys[i],
            onTap: () => _onStringTap(i),
            borderRadius: BorderRadius.circular(10),
            splashColor: p.dataHue.withValues(alpha: 0.12),
            highlightColor: p.activePill,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(2, 4, 2, 11),
              child: cell,
            ),
          ),
        ),
      ),
    );
  }

  /// 音名：大字字母 + 上标升降号 + 下标八度。
  Widget _noteLabel(Note note, double size, Color color, bool bold) {
    final octave = '${note.octave}';
    final full = _cleanLabel(note);
    final pitch =
        full.endsWith(octave) ? full.substring(0, full.length - octave.length) : full;
    final letter = pitch.isEmpty ? full : pitch[0];
    final acc = pitch.length > 1 ? pitch.substring(1) : null;
    final weight = bold ? FontWeight.w600 : FontWeight.w400;
    final style = TextStyle(
      color: color,
      fontWeight: weight,
      height: 1.0,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(letter, style: style.copyWith(fontSize: size)),
        if (acc != null)
          Transform.translate(
            offset: Offset(0, -size * 0.16),
            child: Text(acc,
                style: style.copyWith(fontSize: size * 0.56, height: 1.0)),
          ),
        Transform.translate(
          offset: Offset(0, size * 0.30),
          child: Text(octave,
              style: style.copyWith(fontSize: size * 0.52, height: 1.0)),
        ),
      ],
    );
  }

  Widget _octaveChooser(BuildContext context) {
    final p = context.palette;
    final current = Note(_notes[_selectedIndex]);
    final choices = octaveChoicesForPitchClass(current.pitchClass);
    return Wrap(
      alignment: WrapAlignment.center,
      children: [
        for (final n in choices)
          Semantics(
            key: ValueKey('octave-${n.name}'),
            button: true,
            selected: n.midi == current.midi,
            label: _displayName(n),
            onTap: () => _pickOctave(n),
            child: ExcludeSemantics(
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  onTap: () => _pickOctave(n),
                  borderRadius: BorderRadius.circular(10),
                  splashColor: p.dataHue.withValues(alpha: 0.12),
                  highlightColor: p.activePill,
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _displayName(n),
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: n.midi == current.midi
                                ? FontWeight.w600
                                : FontWeight.w400,
                            color: n.midi == current.midi ? p.dataHue : p.ink,
                            height: 1.2,
                            decoration: n.midi == current.midi
                                ? TextDecoration.underline
                                : null,
                            decorationColor: p.dataHue,
                            decorationThickness: 1.5,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _quickSection(BuildContext context) {
    final p = context.palette;
    return AnimatedBuilder(
      animation: _quickAnim,
      builder: (context, _) {
        final v = _quickAnim.value;
        if (v <= 0 && !_quickOpen) return const SizedBox.shrink();
        final fade = (v / 0.8).clamp(0.0, 1.0);
        return ClipRect(
          child: Align(
            alignment: Alignment.topCenter,
            heightFactor: v.clamp(0.0, 1.0),
            child: Opacity(
              opacity: fade,
              child: IgnorePointer(
                ignoring: !_quickOpen,
                child: ExcludeSemantics(
                  excluding: !_quickOpen,
                  child: Padding(
                    key: _quickAreaKey,
                    padding: const EdgeInsets.only(top: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          key: const Key('quick-input-row'),
                          decoration: BoxDecoration(
                            border: Border(
                              bottom:
                                  BorderSide(color: p.dataHue, width: 1),
                            ),
                          ),
                          child: Row(children: [
                            Expanded(
                              child: ConstrainedBox(
                                constraints:
                                    const BoxConstraints(minHeight: 48),
                                child: Focus(
                                  canRequestFocus: false,
                                  onKeyEvent: (node, event) {
                                    // 物理回车走这里（不经过 done 动作），
                                    // 失败/组字分支不重建输入连接。
                                    if (event is KeyDownEvent &&
                                        event.logicalKey ==
                                            LogicalKeyboardKey.enter) {
                                      if (_quickText.value.composing.isValid) {
                                        return KeyEventResult.ignored;
                                      }
                                      _applyQuick();
                                      return KeyEventResult.handled;
                                    }
                                    return KeyEventResult.ignored;
                                  },
                                  child: TextField(
                                    key: const Key('quick-input-field'),
                                    controller: _quickText,
                                    focusNode: _quickFocus,
                                    maxLines: 1,
                                    autocorrect: false,
                                    enableSuggestions: false,
                                    autofocus: false,
                                    textAlignVertical: TextAlignVertical.center,
                                    textInputAction: TextInputAction.done,
                                    onEditingComplete: () {
                                      // 覆盖默认实现：框架默认会清组字并失焦，
                                      // 在失败/组字回车时重建输入法连接。
                                    },
                                    onSubmitted: (_) {
                                      if (_quickText.value.composing.isValid) {
                                        return;
                                      }
                                      _applyQuick();
                                    },
                                    onChanged: (_) {
                                      if (_quickError != null) {
                                        setState(() => _quickError = null);
                                      }
                                    },
                                    style: TextStyle(
                                      fontSize: 16,
                                      height: 1.25,
                                      color: p.ink,
                                      letterSpacing: 0.6,
                                    ),
                                    cursorColor: p.dataHue,
                                    decoration: InputDecoration(
                                      isDense: true,
                                      filled: false,
                                      hintText: '输入或粘贴 D A D F♯ B D',
                                      hintStyle: TextStyle(
                                          fontSize: 16,
                                          height: 1.25,
                                          color: p.muted),
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                              vertical: 14),
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            TextButton(
                              key: const Key('quick-apply'),
                              onPressed: _saving ? null : _applyQuick,
                              style: TextButton.styleFrom(
                                foregroundColor: p.dataHue,
                                minimumSize: const Size(48, 48),
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10)),
                              ),
                              child: const Text('应用',
                                  style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w500)),
                            ),
                          ]),
                        ),
                        if (_quickError != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              _quickError!,
                              key: const Key('quick-error'),
                              style: TextStyle(
                                  fontSize: 13,
                                  height: 1.4,
                                  color: p.negative),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _keyboard(
      BuildContext context, double availableWidth, bool narrow) {
    final p = context.palette;
    final currentPc = Note(_notes[_selectedIndex]).pitchClass;
    const keyH = 52.0;
    const gap = 1.0;
    final contentW = math.max(availableWidth, 7 * 48.0 + 6 * gap);
    final keyW = (contentW - 6 * gap) / 7;

    Widget keyButton(_PianoKey k) {
      final selected = k.pc == currentPc;
      final sharp = k.afterIndex != null;
      final label = _pitchLabel(k.pc);
      final color = selected ? p.dataHue : (sharp ? p.muted : p.ink);
      return Semantics(
        key: ValueKey('piano-${_pianoKeyId(k.label)}'),
        button: true,
        selected: selected,
        label: label,
        onTap: () => _pressNote(k.pc),
        child: ExcludeSemantics(
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: () => _pressNote(k.pc),
              borderRadius: BorderRadius.circular(10),
              splashColor: p.dataHue.withValues(alpha: 0.12),
              highlightColor: p.activePill,
              child: SizedBox(
                width: keyW,
                height: keyH,
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: sharp ? 16 : 18,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w500,
                        color: color,
                        letterSpacing: sharp ? 1 : 0,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: contentW,
          height: keyH,
          child: Stack(children: [
            for (final k in _sharpKeys)
              Positioned(
                // 变化音居中压在两相邻自然音的间隙中线上，再留 1px 间隙
                // 避免浮点边界被判热区重叠。
                left: (k.afterIndex! + 0.5) * keyW +
                    k.afterIndex! * gap +
                    gap / 2,
                top: 0,
                child: keyButton(k),
              ),
          ]),
        ),
        SizedBox(
          width: contentW,
          height: keyH,
          child: Row(children: [
            for (var i = 0; i < _naturalKeys.length; i++) ...[
              keyButton(_naturalKeys[i]),
              if (i < _naturalKeys.length - 1) const SizedBox(width: gap),
            ],
          ]),
        ),
      ],
    );

    return Container(
      key: const Key('piano-keys'),
      width: availableWidth,
      margin: EdgeInsets.only(
          top: _quickOpen ? 10 : (narrow ? 16 : 22)),
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: p.ground,
        borderRadius: BorderRadius.circular(14),
      ),
      clipBehavior: Clip.antiAlias,
      child: contentW > availableWidth + 0.01
          ? _HorizontalFade(color: p.ground, child: content)
          : content,
    );
  }

  Widget _editableFooter(
      BuildContext context, double hPad, bool narrow) {
    final p = context.palette;
    return Padding(
      padding: EdgeInsets.fromLTRB(hPad, 10, hPad, narrow ? 14 : 20),
      child: Row(children: [
        _toggleButton(
          context,
          key: const Key('notation-toggle'),
          tooltip: _flats ? '切换为升号显示' : '切换为降号显示',
          semanticLabel: '切换升降号显示',
          selected: _flats,
          onTap: _toggleFlats,
          child: SizedBox(
            width: 40,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text('♯',
                    style: TextStyle(
                      fontSize: 18,
                      letterSpacing: 1,
                      fontWeight:
                          _flats ? FontWeight.w400 : FontWeight.w600,
                      color: _flats ? p.muted : p.dataHue,
                    )),
                Text(' / ', style: TextStyle(fontSize: 13, color: p.muted)),
                Text('♭',
                    style: TextStyle(
                      fontSize: 18,
                      letterSpacing: 1,
                      fontWeight:
                          _flats ? FontWeight.w600 : FontWeight.w400,
                      color: _flats ? p.dataHue : p.muted,
                    )),
              ]),
            ),
          ),
        ),
        const SizedBox(width: 4),
        _toggleButton(
          context,
          key: const Key('sound-toggle'),
          tooltip: _soundOn ? '关闭点按试听' : '开启点按试听',
          semanticLabel: '点按试听',
          selected: _soundOn,
          onTap: _toggleSound,
          child: Icon(
            _soundOn ? Icons.volume_up_outlined : Icons.volume_off_outlined,
            size: 21,
            color: _soundOn ? p.dataHue : p.muted,
          ),
        ),
        const Spacer(),
        TextButton(
          onPressed: _saving ? null : _handleClose,
          style: TextButton.styleFrom(
            foregroundColor: p.muted,
            minimumSize: const Size(48, 48),
            padding: EdgeInsets.symmetric(horizontal: narrow ? 8 : 18),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10)),
          ),
          child: const Text('取消', style: TextStyle(fontSize: 15)),
        ),
        SizedBox(width: narrow ? 4 : 12),
        FilledButton(
          onPressed: (_saving || _quickOpen) ? null : _save,
          style: FilledButton.styleFrom(
            backgroundColor: p.primary,
            foregroundColor: p.ground,
            disabledBackgroundColor: p.primary.withValues(alpha: 0.4),
            disabledForegroundColor: p.ground,
            minimumSize: Size(narrow ? 74 : 96, 48),
            padding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 18),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10)),
            textStyle: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                fontFamily: kUiFontFamily,
                fontFamilyFallback: kUiFontFallback),
          ),
          child: const Text('保存'),
        ),
      ]),
    );
  }

  Widget _toggleButton(
    BuildContext context, {
    required Key key,
    required String tooltip,
    required String semanticLabel,
    required bool selected,
    required VoidCallback onTap,
    required Widget child,
  }) {
    final p = context.palette;
    return Semantics(
      key: key,
      button: true,
      selected: selected,
      label: semanticLabel,
      onTap: onTap,
      child: ExcludeSemantics(
        child: Tooltip(
          message: tooltip,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(10),
            splashColor: p.dataHue.withValues(alpha: 0.12),
            highlightColor: p.activePill,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Center(
                  widthFactor: 1.0,
                  heightFactor: 1.0,
                  child: child,
                ),
              ),
            ),
          ),
        ),
      ),
    );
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
            // 保存进行中不能退出（写入随后完成，调用方却拿到 null）。
            onPressed: _saving ? null : _handleClose,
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
      if (_saveError != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(_saveError!,
                style: TextStyle(fontSize: 12, color: p.negative)),
          ),
        ),
      Divider(height: 1, thickness: 1, color: p.rule),
      _footer(context, 20),
    ]);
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

/// 横向可滚动区域的边缘渐隐提示：未到左/右边界时叠一层从透明到 [color]
/// 的渐变；纯提示层用 IgnorePointer，不拦截点击热区。
class _HorizontalFade extends StatefulWidget {
  const _HorizontalFade({required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  State<_HorizontalFade> createState() => _HorizontalFadeState();
}

class _HorizontalFadeState extends State<_HorizontalFade> {
  static const _fadeWidth = 24.0;
  final ScrollController _scroll = ScrollController();
  bool _canLeft = false;
  bool _canRight = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_update);
    WidgetsBinding.instance.addPostFrameCallback((_) => _update());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _update() {
    if (!mounted || !_scroll.hasClients) return;
    final pos = _scroll.position;
    final left = pos.pixels > 0.5;
    final right = pos.pixels < pos.maxScrollExtent - 0.5;
    if (left != _canLeft || right != _canRight) {
      setState(() {
        _canLeft = left;
        _canRight = right;
      });
    }
  }

  void _scheduleUpdate() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _update());
  }

  Widget _fade(bool left) {
    final c = widget.color;
    return Positioned(
      left: left ? 0 : null,
      right: left ? null : 0,
      top: 0,
      bottom: 0,
      width: _fadeWidth,
      child: IgnorePointer(
        key: ValueKey(left ? 'piano-fade-left' : 'piano-fade-right'),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: left ? Alignment.centerLeft : Alignment.centerRight,
              end: left ? Alignment.centerRight : Alignment.centerLeft,
              colors: [c, c.withValues(alpha: 0)],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Stack(children: [
      NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          _scheduleUpdate();
          return false;
        },
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          child: widget.child,
        ),
      ),
      if (_canLeft) _fade(true),
      if (_canRight) _fade(false),
    ]);
  }
}
