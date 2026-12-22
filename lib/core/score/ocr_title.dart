import 'ocr_text.dart';

/// 从版面识别结果里挑曲名（iOS 图片导入用；2026-12-22 用户定规则）：
/// **页面上方（顶部 40%）字号最大的一行**。识别不出、过长或不含任何
/// 字母/汉字（纯数字、符号、谱号等）时返回 null，交给用户自己填。
String? pickScoreTitle(List<OcrLine> lines) {
  final top = [
    for (final l in lines)
      if (l.y < 0.4 && l.text.trim().isNotEmpty) l
  ];
  if (top.isEmpty) return null;
  top.sort((a, b) => b.h.compareTo(a.h));
  final text = top.first.text.trim();
  if (text.isEmpty || text.length > 40) return null;
  if (!RegExp(r'[A-Za-z一-鿿]').hasMatch(text)) return null;
  return text;
}
