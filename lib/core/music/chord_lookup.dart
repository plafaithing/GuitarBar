import 'chord_catalog.dart';
import 'note.dart';

/// 指法反查结果：一个候选和弦名及其与所点音的接近度。
/// [score] 越小越接近，0 = 所点音与和弦音完全一致且根音在低音位。
class ChordMatch {
  const ChordMatch(this.name, this.rootPc, this.suffix, this.qualityName,
      this.toneCount, this.score);
  final String name; // 显示名（如 'C'、'Am7'、'D5'）
  final int rootPc;
  final String suffix;
  final String qualityName; // 中文类型名（与浏览目录同源）
  final int toneCount; // 和弦音数（同分时先简单的和弦）
  final int score;
}

/// 指法反查（规格书 2.4）：把指板点选（低→高弦，null 不弹 / 0 空弦 /
/// 正数品位）在 [strings]（低→高，随 TuningState 当前调弦）下发声出的
/// pitch class 集合，与浏览目录全部类型 × 12 根音逐一比对接近度。
///
/// 接近度计分：和弦外音 ×4 + 缺音 ×2，根音不在所点音中再 +2，最低发音
/// 弦（低音位）不是根音再 +1——0 分即"根音原位的精确匹配"。同分先
/// 音数少的简单和弦，再按根音、后缀稳定排序。
List<ChordMatch> lookupChords(List<int?> picks, List<Note> strings,
    {int top = 6}) {
  final sounded = <int>{
    for (var i = 0; i < picks.length && i < strings.length; i++)
      if (picks[i] != null) (strings[i].midi + picks[i]!) % 12
  };
  if (sounded.isEmpty) return const [];
  // 低音位 = 最低的发音弦（sounded 非空保证存在）。
  var bassPc = 0;
  for (var i = 0; i < picks.length && i < strings.length; i++) {
    if (picks[i] != null) {
      bassPc = (strings[i].midi + picks[i]!) % 12;
      break;
    }
  }
  final out = <ChordMatch>[];
  for (final cat in chordCategories) {
    for (final sub in cat.subtypes) {
      for (var root = 0; root < 12; root++) {
        final tones = {for (final i in sub.intervals) (root + i) % 12};
        final score = sounded.difference(tones).length * 4 +
            tones.difference(sounded).length * 2 +
            (sounded.contains(root) ? 0 : 2) +
            (bassPc == root ? 0 : 1);
        out.add(ChordMatch(chordDisplayName(root, sub.suffix), root, sub.suffix,
            sub.name, sub.intervals.length, score));
      }
    }
  }
  out.sort((a, b) {
    var c = a.score.compareTo(b.score);
    if (c != 0) return c;
    c = a.toneCount.compareTo(b.toneCount);
    if (c != 0) return c;
    c = a.rootPc.compareTo(b.rootPc);
    if (c != 0) return c;
    return a.suffix.compareTo(b.suffix);
  });
  return out.take(top).toList();
}
