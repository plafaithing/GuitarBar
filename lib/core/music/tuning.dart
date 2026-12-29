import 'note.dart';

/// 暂存调弦名后缀（曲谱直达调音器时建的临时调弦，"曲名-暂存"）：不是
/// 正式预设，不参与匹配、查重与识别表。
const String stagingTuningSuffix = '-暂存';

enum TuningGroup { standardDown, drop, open, special, custom }

extension TuningGroupLabel on TuningGroup {
  String get label => switch (this) {
        TuningGroup.standardDown => '标准/降调',
        TuningGroup.drop => 'Drop',
        TuningGroup.open => 'Open',
        TuningGroup.special => '特殊',
        TuningGroup.custom => '自定义',
      };
}

class TuningPreset {
  final String id;
  final String name;
  final List<Note> strings; // 低音弦 → 高音弦
  final TuningGroup group;
  final bool isBuiltIn;

  const TuningPreset({
    required this.id,
    required this.name,
    required this.strings,
    required this.group,
    this.isBuiltIn = false,
  });

  TuningPreset copyWith({String? name, List<Note>? strings, TuningGroup? group}) =>
      TuningPreset(
        id: id,
        name: name ?? this.name,
        strings: strings ?? this.strings,
        group: group ?? this.group,
        isBuiltIn: isBuiltIn,
      );
}

/// 把音名序列（低音弦 → 高音弦）解析成 MIDI 序列；任何一个音名解析不了
/// 就返回 null（历史记录里的脏值按"未命中"处理，界面照旧显示原值）。
List<int>? tuningMidis(List<String> names) {
  final out = <int>[];
  for (final n in names) {
    try {
      out.add(Note.parse(n).midi);
    } on ArgumentError {
      return null;
    } on FormatException {
      // 八度数字超出整数范围（正则能过、int.parse 不过）。
      return null;
    }
  }
  return out;
}

/// 曲谱调弦能否直接用于调音器（RC01）：恰好六根弦且音名都能解析。
bool isSixStringTuning(List<String> names) =>
    names.length == 6 && tuningMidis(names) != null;

/// 预设的各弦与一组 MIDI 是否逐弦同音高：弦序、八度都算（等音写法在
/// MIDI 上归一，Gb3 与 F#3 相同，A1 与 A2 不同）。
bool presetMatchesMidis(List<Note> strings, List<int> midis) {
  if (strings.length != midis.length) return false;
  for (var i = 0; i < midis.length; i++) {
    if (strings[i].midi != midis[i]) return false;
  }
  return true;
}
