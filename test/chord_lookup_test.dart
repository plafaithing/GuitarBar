import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/music/builtin_tunings.dart';
import 'package:guitarbar/core/music/chord_lookup.dart';

/// 'x32010' 风格记法 → 按弦表（低→高；x = 不弹）。
List<int?> picksOf(String s) =>
    [for (final c in s.split('')) c == 'x' ? null : int.parse(c)];

void main() {
  test('标准调弦 x32010 反查 C（精确匹配）', () {
    final std = builtinTunings.firstWhere((t) => t.name == 'Standard');
    final m = lookupChords(picksOf('x32010'), std.strings);
    expect(m, isNotEmpty);
    expect(m.first.name, 'C');
    expect(m.first.score, 0);
    expect(m.length, lessThanOrEqualTo(6));
  });

  test('DADGAD 000200 反查 D5（精确匹配）', () {
    // DADGAD 空弦 D-A-D + 3 弦 2 品 = A → 发 D、A 两音，即 D 五度强和弦。
    final dadgad = builtinTunings.firstWhere((t) => t.name == 'DADGAD');
    final m = lookupChords(picksOf('000200'), dadgad.strings);
    expect(m.first.name, 'D5');
    expect(m.first.score, 0);
  });

  test('Am 指法 x02210 反查 Am', () {
    final std = builtinTunings.firstWhere((t) => t.name == 'Standard');
    expect(
        lookupChords(picksOf('x02210'), std.strings).first.name, 'Am');
  });

  test('全不弹无结果', () {
    final std = builtinTunings.firstWhere((t) => t.name == 'Standard');
    expect(
        lookupChords(
            const [null, null, null, null, null, null], std.strings),
        isEmpty);
  });

  test('高音两根空弦（B+E）反查 E5', () {
    final std = builtinTunings.firstWhere((t) => t.name == 'Standard');
    final m = lookupChords(picksOf('xxxx00'), std.strings);
    // 只发 B、E 两音：五度强和弦 E5 最接近（根音 E 在所点音中）。
    expect(m.first.name, 'E5');
    expect(m.first.score, 1); // 低音位是 B 不是根音 E，仅差这一分
  });
}
