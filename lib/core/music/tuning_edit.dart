import 'note.dart';

/// 调弦编辑器可用的 MIDI 音域（含端点），所有弦相同。
const int tuningMinMidi = 28;
const int tuningMaxMidi = 88;

/// 标准调弦参考 MIDI：索引 0 = 第 6 弦（最低音），索引 5 = 第 1 弦。
const List<int> standardTuningMidis = [40, 45, 50, 55, 59, 64];

/// 高于本弦标准音达到该半音数时显示高音提醒（仅作界面提示，非琴弦安全上限）。
const int highNoteWarnSemitones = 3;

bool isMidiInTuningRange(int midi) =>
    midi >= tuningMinMidi && midi <= tuningMaxMidi;

/// 音名（含升降号）转音高类 0–11。
int pitchClassOf(String letter, [String accidental = '']) {
  const base = {'C': 0, 'D': 2, 'E': 4, 'F': 5, 'G': 7, 'A': 9, 'B': 11};
  final l = letter.toUpperCase();
  if (!base.containsKey(l)) throw ArgumentError('无效音名: $letter');
  var pc = base[l]!;
  if (accidental == '#' || accidental == '♯') pc++;
  if (accidental == 'b' || accidental == '♭') pc--;
  return ((pc % 12) + 12) % 12;
}

String _normalizeAccidental(String accidental) {
  if (accidental == '♯') return '#';
  if (accidental == '♭') return 'b';
  return accidental;
}

/// 显式音名 + 八度 → MIDI。先算再规范化，B♯ / C♭ 跨八度正确
/// （B♯2 = 48，C♭3 = 47）。
int midiFromParts(String letter, String accidental, int octave) {
  final acc = _normalizeAccidental(accidental);
  return Note.parse('${letter.toUpperCase()}$acc$octave').midi;
}

/// 给定音高类在音域内的全部候选 MIDI（升序）。
List<int> midiCandidatesForPitchClass(int pitchClass) => [
      for (var m = tuningMinMidi; m <= tuningMaxMidi; m++)
        if ((((m % 12) + 12) % 12) == ((pitchClass % 12) + 12) % 12) m,
    ];

/// 给定音高类在音域内的八度候选（升序）。
List<Note> octaveChoicesForPitchClass(int pitchClass) =>
    [for (final m in midiCandidatesForPitchClass(pitchClass)) Note(m)];

/// 在音域内找距 [referenceMidi] 最近的同音高类 MIDI；并列取较低音。
int nearestMidiForPitchClass(int pitchClass, int referenceMidi) {
  final candidates = midiCandidatesForPitchClass(pitchClass);
  var best = candidates.first;
  var bestDiff = (best - referenceMidi).abs();
  for (final m in candidates.skip(1)) {
    final d = (m - referenceMidi).abs();
    if (d < bestDiff || (d == bestDiff && m < best)) {
      best = m;
      bestDiff = d;
    }
  }
  return best;
}

/// 严格六音解析结果：成功时 [midis] 为 6→1 顺序的 MIDI；失败时 [error]
/// 含可定位说明、[errorIndex] 为原文本中的字符偏移。
class TuningParseResult {
  const TuningParseResult.ok(List<int> this.midis)
      : error = null,
        errorIndex = null;
  const TuningParseResult.error(this.error, this.errorIndex) : midis = null;

  final List<int>? midis;
  final String? error;
  final int? errorIndex;

  bool get ok => midis != null;
}

String _displayToken(String letter, String acc, int? octave) =>
    '$letter$acc${octave ?? ''}';

/// 严格解析六音文本（按第 6 弦 → 第 1 弦读取）。
///
/// 支持紧凑串、空白/连字符等分隔、ASCII/Unicode 升降号、可选八度。
/// 音名字母忽略大小写；ASCII 小写 `b` 紧跟音名时作降号，大写 `B` 始终
/// 作音名。必须从头到尾完整消费输入；缺音、多音、非法字符、越界均拒绝。
TuningParseResult parseSixNoteTuning(
  String input, {
  List<int> references = standardTuningMidis,
}) {
  if (input.trim().isEmpty) {
    return const TuningParseResult.error('请输入六个音名', 0);
  }
  bool isSep(String c) =>
      c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '-' || c == ',' || c == '/';
  bool isLetter(String c) {
    final u = c.toUpperCase();
    return u.length == 1 && u.compareTo('A') >= 0 && u.compareTo('G') <= 0;
  }

  final out = <int>[];
  var i = 0;
  while (true) {
    while (i < input.length && isSep(input[i])) {
      i++;
    }
    if (i >= input.length) break;
    if (out.length >= 6) {
      return TuningParseResult.error(
          '只需 6 个音，第 ${out.length + 1} 个音处有多余内容（第 ${i + 1} 个字符）', i);
    }
    final start = i;
    if (!isLetter(input[i])) {
      return TuningParseResult.error(
          '第 ${out.length + 1} 个音非法（第 ${i + 1} 个字符「${input[i]}」）', i);
    }
    final letter = input[i].toUpperCase();
    i++;
    var acc = '';
    if (i < input.length) {
      final c = input[i];
      if (c == '#' || c == '♯') {
        acc = '#';
        i++;
      } else if (c == 'b' || c == '♭') {
        acc = 'b';
        i++;
      }
    }
    if (i < input.length) {
      final c = input[i];
      if (c == '#' || c == '♯' || c == 'b' || c == '♭') {
        return TuningParseResult.error(
            '第 ${out.length + 1} 个音的升降号写法无法识别（第 ${i + 1} 个字符）', i);
      }
    }
    int? octave;
    if (i < input.length && _isDigit(input[i])) {
      final octStart = i;
      while (i < input.length && _isDigit(input[i])) {
        i++;
      }
      octave = int.tryParse(input.substring(octStart, i));
      if (octave == null) {
        return TuningParseResult.error(
            '第 ${out.length + 1} 个音的八度无法识别（第 ${octStart + 1} 个字符）', octStart);
      }
    }
    if (octave != null) {
      final midi = midiFromParts(letter, acc, octave);
      if (!isMidiInTuningRange(midi)) {
        return TuningParseResult.error(
            '第 ${out.length + 1} 个音 ${_displayToken(letter, acc, octave)} 超出音域'
            '（MIDI $tuningMinMidi–$tuningMaxMidi）',
            start);
      }
      out.add(midi);
    } else {
      final pc = pitchClassOf(letter, acc);
      final ref = references[out.length];
      out.add(nearestMidiForPitchClass(pc, ref));
    }
  }
  if (out.length < 6) {
    return TuningParseResult.error(
        '需要 6 个音，当前只有 ${out.length} 个（已到文本末尾）', input.length);
  }
  return TuningParseResult.ok(List<int>.unmodifiable(out));
}

bool _isDigit(String c) {
  return c.compareTo('0') >= 0 && c.compareTo('9') <= 0;
}

/// 达到高音提醒条件的弦号（6→1 顺序中返回弦号，从小到大排列）。
List<int> highNoteStringNumbers(
  List<int> midis, {
  int threshold = highNoteWarnSemitones,
}) {
  final out = <int>[];
  for (var i = 0; i < midis.length && i < standardTuningMidis.length; i++) {
    if (midis[i] - standardTuningMidis[i] >= threshold) {
      out.add(6 - i);
    }
  }
  return out;
}

/// 高音提醒文案；无提醒时返回空串。
String highNoteWarningText(
  List<int> midis, {
  int threshold = highNoteWarnSemitones,
}) {
  final strings = highNoteStringNumbers(midis, threshold: threshold);
  if (strings.isEmpty) return '';
  return '目标音偏高，请确认八度及琴弦适用范围。（第 ${strings.join('、')} 弦）';
}
