import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/music/chord_catalog.dart';
import 'package:guitarbar/core/music/fingering.dart' show chordToneClasses;
import 'package:guitarbar/core/music/note.dart';
import 'package:guitarbar/core/music/scale.dart';
import 'package:guitarbar/core/music/builtin_tunings.dart';

void main() {
  test('大调音程', () {
    final pcs = scalePitchClasses(0, ScaleType.major); // C 大调
    expect(pcs, [0, 2, 4, 5, 7, 9, 11]);
  });

  test('五声与布鲁斯', () {
    expect(scalePitchClasses(9, ScaleType.minorPentatonic), [9, 0, 2, 4, 7]); // Am 五声 A C D E G
    expect(scalePitchClasses(4, ScaleType.blues), [4, 7, 9, 10, 11, 2]); // E 布鲁斯 E G A Bb B D，含降五音 Bb
  });

  test('多利亚、混合利底亚、和声小调音程', () {
    expect(scalePitchClasses(2, ScaleType.dorian), [2, 4, 5, 7, 9, 11, 0]); // D 多利亚 D E F G A B C
    expect(scalePitchClasses(7, ScaleType.mixolydian), [7, 9, 11, 0, 2, 4, 5]); // G 混合利底亚 G A B C D E F
    expect(scalePitchClasses(9, ScaleType.harmonicMinor), [9, 11, 0, 2, 4, 5, 8]); // A 和声小调 A B C D E F G#
  });

  test('degreeName 带升降号音级（唱名模式特征音用）', () {
    expect(degreeName(9, 0), '♭3'); // A 根音语境下 C = ♭3
    expect(degreeName(4, 10), '♭5'); // E 根音语境下 Bb = ♭5
    expect(degreeName(2, 0), '♭7'); // D 根音语境下 C = ♭7
    expect(degreeName(0, 0), '1'); // 根音自身 = 1
  });

  test('solfegeIndex 平行大调契约', () {
    expect(solfegeIndex(0, 0), 0); // C → Do
    expect(solfegeIndex(0, 11), 6); // B → Si
    expect(solfegeIndex(0, 1), -1); // C# 不在 C 大调
    expect(solfegeIndex(9, 0), -1); // A 小调语境下 C 不在平行大调 A 大调内
  });

  test('指板网格：Standard C 大调', () {
    final std = builtinTunings.firstWhere((t) => t.name == 'Standard');
    final grid = fretboardGrid(std.strings, 0, ScaleType.major, frets: 12);
    expect(grid[0][8], 48); // 6 弦 8 品 = C3
    expect(grid[1][3], 48); // 5 弦 3 品 = C3
    expect(grid[0][2], null); // 6 弦 2 品 = F# 不在 C 大调（E 空弦在调内）
  });

  test('Drop D 下 6 弦空弦是 D', () {
    final dropD = builtinTunings.firstWhere((t) => t.name == 'Drop D');
    final grid = fretboardGrid(dropD.strings, 2, ScaleType.major, frets: 12); // D 大调
    expect(grid[0][0], Note.parse('D2').midi);
  });

  group('顺阶和弦 scaleChords', () {
    test('七声调式：每个和弦的组成音是音阶内隔级叠置的三个音', () {
      const modes = [
        ScaleType.major,
        ScaleType.naturalMinor,
        ScaleType.dorian,
        ScaleType.mixolydian,
        ScaleType.harmonicMinor,
      ];
      for (final type in modes) {
        for (final root in [0, 2, 9]) {
          final pcs = scalePitchClasses(root, type);
          final chords = scaleChords(root, type);
          expect(chords.length, 7, reason: type.label);
          for (var i = 0; i < 7; i++) {
            // 第 i 级上的三和弦：第 i、i+2、i+4 级（超出七级时高八度接上）。
            final expected = {pcs[i], pcs[(i + 2) % 7], pcs[(i + 4) % 7]};
            final chord = chords[i];
            expect(chord.rootPc, pcs[i], reason: '${type.label} 第 ${i + 1} 级');
            expect(
                chordToneClasses(browseChord(chord.rootPc, chord.suffix)),
                expected,
                reason: '${type.label} 第 ${i + 1} 级');
          }
        }
      }
    });

    test('级数标记与后缀（以 C 为根音）', () {
      String row(ScaleType t) => scaleChords(0, t)
          .map((c) => '${c.roman}${c.suffix.isEmpty ? '' : ' ${c.suffix}'}')
          .join(' | ');
      expect(row(ScaleType.major), 'I | ii m | iii m | IV | V | vi m | vii° dim');
      expect(row(ScaleType.naturalMinor),
          'i m | ii° dim | ♭III | iv m | v m | ♭VI | ♭VII');
      expect(row(ScaleType.dorian),
          'i m | ii m | ♭III | IV | v m | vi° dim | ♭VII');
      expect(row(ScaleType.mixolydian),
          'I | ii m | iii° dim | IV | v m | vi m | ♭VII');
      expect(row(ScaleType.harmonicMinor),
          'i m | ii° dim | ♭III+ aug | iv m | V | ♭VI | vii° dim');
    });

    test('五声与布鲁斯：常用伴奏和弦的根音与后缀', () {
      expect(
          scaleChords(0, ScaleType.majorPentatonic)
              .map((c) => (c.roman, c.rootPc, c.suffix)),
          [('I', 0, ''), ('ii', 2, 'm'), ('IV', 5, ''), ('V', 7, ''), ('vi', 9, 'm')]);
      expect(
          scaleChords(0, ScaleType.minorPentatonic)
              .map((c) => (c.roman, c.rootPc, c.suffix)),
          [('i', 0, 'm'), ('♭III', 3, ''), ('iv', 5, 'm'), ('v', 7, 'm'), ('♭VII', 10, '')]);
      expect(
          scaleChords(0, ScaleType.blues)
              .map((c) => (c.roman, c.rootPc, c.suffix)),
          [('I7', 0, '7'), ('IV7', 5, '7'), ('V7', 7, '7'), ('i', 0, 'm'), ('iv', 5, 'm')]);
    });

    test('换根音后整体移调；所有后缀都能交给 browseChord', () {
      for (final type in ScaleType.values) {
        for (final root in [0, 5, 11]) {
          for (final c in scaleChords(root, type)) {
            expect(c.rootPc, inInclusiveRange(0, 11));
            expect(chordToneClasses(browseChord(c.rootPc, c.suffix)), isNotEmpty);
          }
        }
      }
      expect(scaleChords(5, ScaleType.major).map((c) => c.rootPc),
          [5, 7, 9, 10, 0, 2, 4]);
    });

    test('卡片标题：七声调式叫"同调顺阶和弦"，五声和布鲁斯叫"常用伴奏和弦"', () {
      for (final type in ScaleType.values) {
        final diatonic = scaleChords(0, type).length == 7;
        expect(scaleChordTitle(type), diatonic ? '同调顺阶和弦' : '常用伴奏和弦');
      }
    });
  });
}
