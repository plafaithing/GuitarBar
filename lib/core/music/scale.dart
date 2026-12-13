import 'note.dart';

enum ScaleType {
  major('大调', [0, 2, 4, 5, 7, 9, 11],
      feel: '明亮、安定', usage: '旋律、创作，以及几乎所有场景'),
  naturalMinor('自然小调', [0, 2, 3, 5, 7, 8, 10],
      feel: '暗沉、严肃', usage: '抒情曲、摇滚和小调流行'),
  majorPentatonic('大调五声', [0, 2, 4, 7, 9],
      feel: '开阔、友好', usage: '乡村、流行和经典摇滚独奏'),
  minorPentatonic('小调五声', [0, 3, 5, 7, 10],
      feel: '粗砺、像人声', usage: '第一段独奏、布鲁斯和摇滚主奏'),
  blues('布鲁斯', [0, 3, 5, 6, 7, 10],
      feel: '布鲁斯味、紧张', usage: '布鲁斯、摇滚和乡村的乐句'),
  // 2026-12-11 规格书 2.5：指弹常用调式补充。
  dorian('多利亚', [0, 2, 3, 5, 7, 9, 10],
      feel: '小调里带一点亮色', usage: '爵士、放克和民谣旋律'),
  mixolydian('混合利底亚', [0, 2, 4, 5, 7, 9, 10],
      feel: '大调里带布鲁斯味', usage: '属和弦上的独奏、南方摇滚'),
  harmonicMinor('和声小调', [0, 2, 3, 5, 7, 8, 11],
      feel: '古典、戏剧化', usage: '古典乐句、金属和新古典独奏');

  final String label;
  final List<int> intervals;
  // 听感/用途（openguitarchords 同款文案，指板页信息卡用）。
  final String feel;
  final String usage;
  const ScaleType(this.label, this.intervals, {required this.feel, required this.usage});
}

/// 音级名（半音数 → 级数标记，参考站同款：1 2 ♭3 4 5 ♭5 ♭7）。
const _degreeNames = ['1', '♭2', '2', '♭3', '3', '4', '♭5', '5', '♭6', '6', '♭7', '7'];

String degreesOf(ScaleType type) =>
    type.intervals.map((i) => _degreeNames[i]).join(' ');

/// 带升降号的音级名（相对根音的半音数 → 1 ♭3 ♭5 ♭7 等）。
/// 唱名模式下非大调音阶的特征音用它显示（规格 2.5：不中途混回英文音名）。
String degreeName(int rootPc, int pitchClass) =>
    _degreeNames[(pitchClass - rootPc) % 12];

/// 音程模式（相邻半音差：1→H、2→W、3→m3；末音回绕到主音）。
String intervalPattern(ScaleType type) {
  final out = <String>[];
  for (var i = 0; i < type.intervals.length; i++) {
    final next = i + 1 < type.intervals.length
        ? type.intervals[i + 1]
        : type.intervals[0] + 12;
    final w = next - type.intervals[i];
    out.add(w == 1 ? 'H' : w == 2 ? 'W' : w == 3 ? 'm3' : w == 4 ? 'M3' : '$w');
  }
  return out.join('-');
}

List<int> scalePitchClasses(int rootPc, ScaleType type) =>
    type.intervals.map((i) => (rootPc + i) % 12).toList();

/// grid[弦索引][品] = 该品 midi（在音阶内）或 null
List<List<int?>> fretboardGrid(
    List<Note> tuning, int rootPc, ScaleType type,
    {int frets = 12}) {
  final pcs = scalePitchClasses(rootPc, type).toSet();
  return [
    for (final s in tuning)
      [
        for (var f = 0; f <= frets; f++)
          pcs.contains((s.midi + f) % 12) ? s.midi + f : null
      ]
  ];
}

const solfege = ['Do', 'Re', 'Mi', 'Fa', 'Sol', 'La', 'Si'];

/// 唱名下标：按**平行大调音阶级数**取下标（C 大调内 Do..Si）。
/// 注意：小调/五声/布鲁斯的特征音（不在对应平行大调内的音，如布鲁斯降五音）
/// 返回 -1；调用方用 [degreeName] 显示 ♭3/♭7 等带升降号的音级（2026-12-11）。
int solfegeIndex(int rootPc, int pitchClass) {
  final idx = scalePitchClasses(rootPc, ScaleType.major)
      .toList()
      .indexOf(pitchClass);
  return idx;
}

/// 顺阶和弦（2026-12 第三轮）：音阶里各级上常用的和弦。
class ScaleChord {
  const ScaleChord(this.rootPc, this.roman, this.suffix);

  /// 和弦根音（0–11）。
  final int rootPc;

  /// 级数标记（I、ii、♭III、V7 …）。
  final String roman;

  /// 和弦类型后缀，与 chord_catalog 的后缀是同一套（'' 大三、m 小三、
  /// dim 减三、aug 增三、7 属七），可以直接交给 browseChord。
  final String suffix;
}

/// 各音阶的和弦表：(距音阶根音的半音数, 级数标记, 后缀)。
///
/// 七声调式（大调、自然小调、多利亚、混合利底亚、和声小调）是在音阶里
/// 隔级叠置得到的顺阶三和弦。五声和布鲁斯的音不够隔级叠置，列的是常用
/// 的伴奏和弦——其中个别和弦音不在音阶里（例如大调五声上的 V 和弦）。
const _scaleChordSpecs = <ScaleType, List<(int, String, String)>>{
  ScaleType.major: [
    (0, 'I', ''), (2, 'ii', 'm'), (4, 'iii', 'm'), (5, 'IV', ''),
    (7, 'V', ''), (9, 'vi', 'm'), (11, 'vii°', 'dim'),
  ],
  ScaleType.naturalMinor: [
    (0, 'i', 'm'), (2, 'ii°', 'dim'), (3, '♭III', ''), (5, 'iv', 'm'),
    (7, 'v', 'm'), (8, '♭VI', ''), (10, '♭VII', ''),
  ],
  ScaleType.dorian: [
    (0, 'i', 'm'), (2, 'ii', 'm'), (3, '♭III', ''), (5, 'IV', ''),
    (7, 'v', 'm'), (9, 'vi°', 'dim'), (10, '♭VII', ''),
  ],
  ScaleType.mixolydian: [
    (0, 'I', ''), (2, 'ii', 'm'), (4, 'iii°', 'dim'), (5, 'IV', ''),
    (7, 'v', 'm'), (9, 'vi', 'm'), (10, '♭VII', ''),
  ],
  ScaleType.harmonicMinor: [
    (0, 'i', 'm'), (2, 'ii°', 'dim'), (3, '♭III+', 'aug'), (5, 'iv', 'm'),
    (7, 'V', ''), (8, '♭VI', ''), (11, 'vii°', 'dim'),
  ],
  ScaleType.majorPentatonic: [
    (0, 'I', ''), (2, 'ii', 'm'), (5, 'IV', ''), (7, 'V', ''), (9, 'vi', 'm'),
  ],
  ScaleType.minorPentatonic: [
    (0, 'i', 'm'), (3, '♭III', ''), (5, 'iv', 'm'), (7, 'v', 'm'),
    (10, '♭VII', ''),
  ],
  ScaleType.blues: [
    (0, 'I7', '7'), (5, 'IV7', '7'), (7, 'V7', '7'), (0, 'i', 'm'),
    (5, 'iv', 'm'),
  ],
};

/// 某个根音的音阶上，各级的顺阶和弦（依次对应 [_scaleChordSpecs] 的一行）。
List<ScaleChord> scaleChords(int rootPc, ScaleType type) => [
      for (final (offset, roman, suffix) in _scaleChordSpecs[type]!)
        ScaleChord((rootPc + offset) % 12, roman, suffix)
    ];

/// 这一列和弦该叫什么：七声调式是"同调顺阶和弦"，五声和布鲁斯是
/// "常用伴奏和弦"（见 [_scaleChordSpecs] 的说明）。
String scaleChordTitle(ScaleType type) => _scaleChordSpecs[type]!.length == 7
    ? '同调顺阶和弦'
    : '常用伴奏和弦';
