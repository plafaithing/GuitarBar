import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/ocr_text.dart';
import 'package:guitarbar/core/score/ocr_title.dart';

void main() {
  group('pickScoreTitle（页面上方最大字号一行）', () {
    test('取顶部 40% 内字号最大的一行', () {
      final lines = [
        const OcrLine('制谱：某某', 0.10, 0.30, 0.20, 0.015),
        const OcrLine('风之诗', 0.35, 0.08, 0.30, 0.050),
        const OcrLine('Tuning: DADGAD', 0.10, 0.20, 0.30, 0.020),
        const OcrLine('副标题', 0.30, 0.60, 0.30, 0.090), // 下方更大也不取
      ];
      expect(pickScoreTitle(lines), '风之诗');
    });

    test('上方没有文字 → null', () {
      expect(
          pickScoreTitle(const [OcrLine('正文', 0.1, 0.7, 0.2, 0.05)]), isNull);
      expect(pickScoreTitle(const []), isNull);
    });

    test('纯数字/符号/过长 → null', () {
      expect(pickScoreTitle(const [OcrLine('12345', 0.1, 0.1, 0.2, 0.05)]),
          isNull);
      expect(pickScoreTitle(const [OcrLine('♩ = 76', 0.1, 0.1, 0.2, 0.05)]),
          isNull);
      expect(
          pickScoreTitle(const [
            OcrLine('AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', 0.1, 0.1, 0.5,
                0.05)
          ]),
          isNull);
    });

    test('首尾空白清理', () {
      expect(
          pickScoreTitle(const [OcrLine('  Like A Star  ', 0.2, 0.05, 0.3, 0.04)]),
          'Like A Star');
    });
  });

  test('OcrLine.fromMap 解析原生返回', () {
    final l = OcrLine.fromMap(const {'text': '陽', 'x': 0.1, 'y': 0.2, 'w': 0.3, 'h': 0.04});
    expect(l.text, '陽');
    expect(l.x, closeTo(0.1, 1e-9));
    expect(l.h, closeTo(0.04, 1e-9));
  });
}
