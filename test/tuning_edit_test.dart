import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/music/builtin_tunings.dart';
import 'package:guitarbar/core/music/note.dart';
import 'package:guitarbar/core/music/tuning_edit.dart';

void main() {
  group('T06 六音串多种写法', () {
    const expected = [38, 45, 50, 54, 59, 62];
    for (final s in [
      'DADF#BD',
      'D A D F♯ B D',
      'D-A-D-Gb-B-D',
      'D2 A D3 G♭3 B3 D4',
    ]) {
      test('解析 "$s"', () {
        final r = parseSixNoteTuning(s);
        expect(r.ok, isTrue, reason: r.error);
        expect(r.midis, expected);
      });
    }
  });

  test('T07 A1 开头按最近音规则仍为 A1', () {
    final r = parseSixNoteTuning('A1 E2 A2 D3 F#3 B3');
    expect(r.ok, isTrue, reason: r.error);
    expect(r.midis, [33, 40, 45, 50, 54, 59]);
    // 不写八度时按最近音得到 A2，不擅自猜 Drop A。
    final r2 = parseSixNoteTuning('A E2 A2 D3 F#3 B3');
    expect(r2.midis!.first, 45);
  });

  group('T08 严格解析拒绝非法输入', () {
    for (final s in ['DADGB', 'DADGBEE', 'DA!DGBE', '', 'A99 E2 A2 D3 F#3 B3']) {
      test('拒绝 "$s"', () {
        final r = parseSixNoteTuning(s);
        expect(r.ok, isFalse);
        expect(r.error, isNotNull);
        expect(r.errorIndex, isNotNull);
        expect(r.error, isNotEmpty);
      });
    }

    test('错误可定位到音序位置', () {
      final missing = parseSixNoteTuning('DADGB');
      expect(missing.error, contains('6'));
      final extra = parseSixNoteTuning('DADGBEE');
      expect(extra.error, contains('7'));
      final bad = parseSixNoteTuning('DA!DGBE');
      expect(bad.error, contains('第 3 个音'));
      expect(bad.errorIndex, 2);
      final range = parseSixNoteTuning('A99 E2 A2 D3 F#3 B3');
      expect(range.error, contains('第 1 个音'));
      expect(range.error, contains('超出音域'));
    });
  });

  group('T09 音高转换', () {
    test('标准音往返无损', () {
      for (final m in standardTuningMidis) {
        final n = Note(m);
        expect(Note.parse(n.name).midi, m);
      }
      expect(standardTuningMidis, [40, 45, 50, 55, 59, 64]);
    });

    test('B♯2 = 48、C♭3 = 47', () {
      expect(midiFromParts('B', '#', 2), 48);
      expect(midiFromParts('B', '♯', 2), 48);
      expect(midiFromParts('C', 'b', 3), 47);
      expect(midiFromParts('C', '♭', 3), 47);
    });

    test('等距候选取较低音', () {
      expect(nearestMidiForPitchClass(10, 40), 34);
      expect(nearestMidiForPitchClass(10, 40), isNot(46));
      expect(nearestMidiForPitchClass(4, 40), 40); // E2
      expect(nearestMidiForPitchClass(2, 64), 62); // D4 而非 D5
    });

    test('音域内候选与八度列表', () {
      expect(midiCandidatesForPitchClass(4).first, 28); // E1
      expect(midiCandidatesForPitchClass(4).last, 88); // E6
      final e = octaveChoicesForPitchClass(4).map((n) => n.name).toList();
      expect(e.first, 'E1');
      expect(e.last, 'E6');
      for (final m in midiCandidatesForPitchClass(0)) {
        expect(m, inInclusiveRange(28, 88));
      }
      expect(midiCandidatesForPitchClass(2).first, greaterThanOrEqualTo(28));
      expect(midiCandidatesForPitchClass(2).last, lessThanOrEqualTo(88));
    });
  });

  group('T19 音域边界', () {
    test('E1=28、E6=88 可用；D#1=27、F6=89 越界', () {
      expect(midiFromParts('E', '', 1), 28);
      expect(midiFromParts('E', '', 6), 88);
      expect(midiFromParts('D', '#', 1), 27);
      expect(midiFromParts('F', '', 6), 89);
      expect(isMidiInTuningRange(28), isTrue);
      expect(isMidiInTuningRange(88), isTrue);
      expect(isMidiInTuningRange(27), isFalse);
      expect(isMidiInTuningRange(89), isFalse);
      for (final m in [28, 88]) {
        expect(Note(m).name.isNotEmpty, isTrue);
      }
    });

    test('六根弦逐一可接受 E1 与 E6，并拒绝 D♯1 / F6', () {
      for (var i = 0; i < 6; i++) {
        final okLow = [...standardTuningMidis];
        okLow[i] = 28;
        final textOkLow = [for (final m in okLow) Note(m).name].join(' ');
        expect(parseSixNoteTuning(textOkLow).midis?[i], 28);
        final okHigh = [...standardTuningMidis];
        okHigh[i] = 88;
        final textOkHigh = [for (final m in okHigh) Note(m).name].join(' ');
        expect(parseSixNoteTuning(textOkHigh).midis?[i], 88);
        // 显式越界无论在哪根弦都拒绝。
        final namesLow = [for (final m in standardTuningMidis) Note(m).name];
        namesLow[i] = 'D#1';
        expect(parseSixNoteTuning(namesLow.join(' ')).ok, isFalse);
        final namesHigh = [for (final m in standardTuningMidis) Note(m).name];
        namesHigh[i] = 'F6';
        expect(parseSixNoteTuning(namesHigh.join(' ')).ok, isFalse);
      }
    });
  });

  group('T11 高音提醒阈值', () {
    test('高于本弦标准音至少 3 半音提醒，恢复后消失', () {
      expect(highNoteWarningText(standardTuningMidis), isEmpty);
      final g4 = [...standardTuningMidis]..[5] = 67; // E4 -> G4 +3
      expect(highNoteStringNumbers(g4), [1]);
      expect(highNoteWarningText(g4), contains('第 1 弦'));
      expect(highNoteWarningText(g4), contains('目标音偏高'));
      final fs4 = [...standardTuningMidis]..[5] = 66; // +2 不提醒
      expect(highNoteWarningText(fs4), isEmpty);
      // 阈值可配置。
      expect(highNoteStringNumbers(fs4, threshold: 2), [1]);
      final multi = [...standardTuningMidis];
      multi[0] = 45; // 6 弦 A2 +5
      multi[5] = 67; // 1 弦 G4 +3
      expect(highNoteWarningText(multi), contains('第 6、1 弦'));
    });
  });

  test('T17 内置 Drop A 保留 A1（MIDI 33）', () {
    final dropA = builtinTunings.firstWhere((t) => t.name == 'Drop A');
    expect(dropA.strings.first.midi, 33);
    expect(dropA.strings.map((n) => n.midi).toList(),
        [33, 40, 45, 50, 54, 59]);
  });
}
