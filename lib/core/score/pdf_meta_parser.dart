/// PDF 首页文字的练琴参数解析（纯 Dart，不依赖 Flutter，供导入时离线预填）。
///
/// 规格 3.3 第 2 条：只看首页文字的前 800 字符，识别调弦（预设名或
/// 显式六音串）、变调夹（Capo/变调夹 + 数字）与速度（BPM/Tempo/♩=N）。
/// 识别不到的部分为 null；整段文字为空、全空白或一项都没识别到时
/// 返回 null，不抛错（纯扫描件没有文字层，静默留空走人工配置）。
class PdfMeta {
  const PdfMeta({this.tuning, this.capo, this.bpm});

  /// 调弦音序列，从低音弦到高音弦，逗号分隔，形如 "D2,A2,D3,G3,A3,D4"，
  /// 与曲谱表 tuning 列、内置预设的写法一致。
  final String? tuning;

  /// 变调夹品数（0–12）。
  final int? capo;

  /// 速度（BPM，30–240）。
  final int? bpm;
}

PdfMeta? parsePdfMeta(String text, {required Map<String, String> knownTunings}) {
  if (text.trim().isEmpty) return null;
  final window = text.length > 800 ? text.substring(0, 800) : text;

  final tuning = _parseTuning(window, knownTunings);
  final capo = _parseCapo(window);
  final bpm = _parseBpm(window);

  if (tuning == null && capo == null && bpm == null) return null;
  return PdfMeta(tuning: tuning, capo: capo, bpm: bpm);
}

// ---------------------------------------------------------------------------
// 调弦
// ---------------------------------------------------------------------------

// 六音串的音名记号：字母 A–G（大小写皆可）+ 可选升降号（#/b/♯/♭）+
// 可选八度数字。记号之间必须有分隔（空格/逗号/斜杠），所以 "DADGAD"
// 这类连写词不会被当成六音串。
const _noteToken = '[A-Ga-g][#♯b♭]?\\d?';
const _noteSep = '[\\s,/]+';
// 前缀用环视不吞字符（与预设名匹配同款）：候选起点就是第一个音，
// 括号 / 语境词的邻近判定直接看它前后的字符。
final _sixNotesRe = RegExp(
    '(?<![A-Za-z0-9])($_noteToken(?:$_noteSep$_noteToken){5})'
    '(?=[^A-Za-z0-9]|\$)');

String? _parseTuning(String window, Map<String, String> knownTunings) {
  final presets = {
    for (final e in knownTunings.entries) e.key.trim(): e.value,
  };
  final preset = _matchPreset(window, knownTunings);
  // 先按原文匹配（保持原有行为）；原文认不到时才展开连写串再试。
  final six = _matchSixNotes(window) ?? _matchSixNotes(_expandGluedSix(window));
  // 优先级（2026-12-14 走查缺陷 6b）：带八度/括号的显式六音串最具体；
  // 其余情况预设名压过裸六字母序列（正文顺带出现的音名序列不抢明确
  // 标注的预设名）；只认到裸序列（有语境词佐证）时最后兜底。
  if (six != null && six.explicit) {
    return _canonicalTuning(six.tuning, presets);
  }
  if (preset != null) return preset;
  if (six != null) return _canonicalTuning(six.tuning, presets);
  // 五音补全（2026-12-15「Like A Star」实测：OCR 把调弦串的首个音 C
  // 认丢，只剩 5 个音）。唯一命中才采用，见 _completeFive。
  return _completeFive(window, presets);
}

/// 五音补全：OCR 丢了一个音时，从已知预设里找"删掉其中一个音后，音高类
/// 序列与候选完全一致"的预设。**必须唯一命中**才返回预设值——多个预设
/// 都说得通就放弃（宁可空着让用户补，不能猜错）。只在六音串和预设名
/// 都认不到时才走到这里。忽略八度：丢音场景下八度推断已不可靠，唯一性
/// 检查兜住误配。
String? _completeFive(String window, Map<String, String> presets) {
  final run = _matchRunPcs(window, 5);
  if (run == null) return null;
  final hits = <String>{};
  for (final e in presets.values) {
    final pcs = [for (final s in e.split(',')) _pcOfName(s)];
    if (pcs.length != 6 || pcs.contains(null)) continue;
    for (var skip = 0; skip < 6; skip++) {
      var same = true;
      for (var i = 0; i < 5; i++) {
        if (pcs[i < skip ? i : i + 1] != run[i]) {
          same = false;
          break;
        }
      }
      if (same) {
        hits.add(e);
        break;
      }
    }
  }
  return hits.length == 1 ? hits.first : null;
}

/// 任意个音名的连写串（count 个），门槛与六音串相同：带八度、括号包裹、
/// 或靠近调弦语境词。返回音高类序列；没有候选返回 null。
List<int>? _matchRunPcs(String window, int count) {
  final re = RegExp(
      '(?<![A-Za-z0-9])($_noteToken(?:$_noteSep$_noteToken){${count - 1}})'
      '(?=[^A-Za-z0-9]|\$)');
  for (final m in re.allMatches(window)) {
    final tokens = m.group(1)!.split(RegExp(_noteSep));
    if (tokens.length != count) continue;
    final prev = m.start > 0 ? window[m.start - 1] : '';
    final after = window.substring(m.end).trimLeft();
    const open = '([{（';
    const close = ')]}）';
    final bracketed = prev != '' &&
        open.contains(prev) &&
        after.isNotEmpty &&
        close.contains(after[0]);
    final hasOctave = tokens.any((t) => t.contains(RegExp(r'\d')));
    if (!(hasOctave || bracketed) &&
        _ctxGap(window, m.start, m.end) > _ctxNearLimit) {
      continue;
    }
    final pcs = <int>[];
    for (final t in tokens) {
      final tm = RegExp('^([A-Ga-g])([#♯b♭])?(\\d?)\$').firstMatch(t);
      if (tm == null) return null;
      pcs.add(_pitchClass(tm.group(1)!.toUpperCase(), tm.group(2) ?? ''));
    }
    return pcs;
  }
  return null;
}

// 调弦语境词（tuning / tune / 调弦）：有它们出现时，预设名与六音串都
// 只认离语境词近的命中（2026-12-14 走查缺陷 5a/6a）。tun* 放宽到
// 字母容错：OCR 会把 "Tuning" 认成 "Tunmg"（2026-12-15 曲库实测）。
final _tuningCtxRe = RegExp('(?<![A-Za-z])(?:tun[a-z0-9]{0,4}|调弦)(?![A-Za-z])',
    caseSensitive: false);

// 候选与语境词算"靠近"的最大间隔（字符数，相邻为 0）。
const _ctxNearLimit = 16;

// 候选区间与调弦语境词的最近间隔；没有语境词返回大数。
int _ctxGap(String window, int start, int end) {
  var best = 1 << 30;
  for (final c in _tuningCtxRe.allMatches(window)) {
    int g;
    if (start >= c.end) {
      g = start - c.end;
    } else if (c.start >= end) {
      g = c.start - end;
    } else {
      g = 0;
    }
    if (g < best) best = g;
  }
  return best;
}

/// 已知预设名的整词匹配（不区分大小写）。单字母名不参与匹配，
/// 避免把普通句子里单独一个 "D" 之类误当预设名。
///
/// 命中位置的裁决（2026-12-14 走查缺陷 5a）：文字里出现调弦语境词时，
/// 只认离语境词最近的命中；没有语境词时沿用"出现位置最早"（调弦标注
/// 通常先出现）。同位并列（如 "Open D Minor" 与 "Open D"）取名字更长的。
///
/// 防误填（2026-12-15 走查 Q1，用户口径"宁漏勿错"）：命中还必须
/// ①靠近调弦语境词，或 ②所在行几乎只由该名字构成（其余可见字符 ≤4）
/// ——正文词 "Standard notation"、"Open G chord" 不再被当成调弦。
String? _matchPreset(String window, Map<String, String> knownTunings) {
  String? best;
  var bestGap = 1 << 30;
  var bestStart = 1 << 30;
  var bestLen = -1;
  final presets = {
    for (final e in knownTunings.entries) e.key.trim(): e.value,
  };
  final names = presets.keys.where((n) => n.length >= 2).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final name in names) {
    // 用环视而不是 \b：预设名可能以非字母字符结尾（如 "Nashville (High Strung)"）。
    final re = RegExp('(?<![A-Za-z0-9])${RegExp.escape(name)}(?![A-Za-z0-9])',
        caseSensitive: false);
    final hits = [
      for (final m in re.allMatches(window)) (m.start, m.end),
      // OCR 单字符误差容错（2026-12-15「Ape in Snow」实测：Standard 的
      // t 被认成 ± → "S±andard"）。只对不含空格、长度 ≥6 的预设名做，
      // 距离 ≤1；短名不做（误配风险高）。
      ..._fuzzyHits(window, name),
    ];
    for (final (start, end) in hits) {
      final gap = _ctxGap(window, start, end);
      if (!_presetContextOk(window, start, end, gap)) continue;
      if (gap < bestGap ||
          (gap == bestGap &&
              (start < bestStart ||
                  (start == bestStart && name.length > bestLen)))) {
        best = presets[name];
        bestGap = gap;
        bestStart = start;
        bestLen = name.length;
      }
    }
  }
  return best;
}

/// 模糊命中：长度 ≥6、不含空格的预设名，与"连续非空白 token"（去首尾
/// 标点后）编辑距离 ≤1。返回命中区间。
List<(int, int)> _fuzzyHits(String window, String name) {
  if (name.length < 6 || name.contains(' ')) return const [];
  final lower = name.toLowerCase();
  final out = <(int, int)>[];
  for (final m in RegExp(r'\S+').allMatches(window)) {
    final raw = m.group(0)!;
    // 去首尾非字母数字（OCR 常把标点黏在词上）。
    var s = 0;
    var e = raw.length;
    while (s < e && !RegExp('[A-Za-z0-9]').hasMatch(raw[s])) {
      s++;
    }
    while (e > s && !RegExp('[A-Za-z0-9]').hasMatch(raw[e - 1])) {
      e--;
    }
    if (e - s < 6) continue;
    final token = raw.substring(s, e).toLowerCase();
    if ((token.length - lower.length).abs() > 1) continue;
    if (_editDistanceAtMost1(token, lower)) {
      out.add((m.start + s, m.start + e));
    }
  }
  return out;
}

/// 单词的编辑距离是否 ≤1（1 次替换 / 插入 / 删除）。
bool _editDistanceAtMost1(String a, String b) {
  if (a == b) return true;
  if ((a.length - b.length).abs() > 1) return false;
  var i = 0;
  while (i < a.length && i < b.length && a[i] == b[i]) {
    i++;
  }
  if (a.length == b.length) {
    return a.substring(i + 1) == b.substring(i + 1);
  }
  if (a.length == b.length + 1) {
    return a.substring(i + 1) == b.substring(i);
  }
  return a.substring(i) == b.substring(i + 1);
}

/// 预设名命中的上下文门槛（见 _matchPreset 注释）：
/// 靠近语境词（子串级）或命中所在行的形状像调弦标注。行形状的判据
/// （阈值来自真实写法与误填样本）：
/// - 名字**之后**不能还有普通英文/数字词（"Standard notation"、
///   "Open G chord" 这类正文说法被排除；行尾标点允许）；
/// - 名字之前允许短前缀（"Guitar: " / "Tuning: " / "6-1 " 一类），
///   可见字符不超过 12 个。
bool _presetContextOk(String window, int start, int end, int gap) {
  if (gap <= _ctxNearLimit) return true;
  var lineStart = start;
  while (lineStart > 0 &&
      window[lineStart - 1] != '\n' &&
      window[lineStart - 1] != '\r') {
    lineStart--;
  }
  var lineEnd = end;
  while (lineEnd < window.length &&
      window[lineEnd] != '\n' &&
      window[lineEnd] != '\r') {
    lineEnd++;
  }
  final visible = RegExp('[A-Za-z0-9]');
  final after = visible.allMatches(window.substring(end, lineEnd)).length;
  if (after > 0) return false;
  final before = visible.allMatches(window.substring(lineStart, start)).length;
  return before <= 12;
}

/// 显式六音串：六个音名，八度可带可不带，分隔可为空格/逗号/斜杠，
/// 可被括号包着。制谱软件习惯从高音弦写到低音弦，检测到按音高从高到低
/// 排列时反转为从低到高存储。
///
/// 收紧（2026-12-14 走查缺陷 6a）：只有当候选靠近调弦语境词（含
/// "Tuning:" / "调弦：" 这类冒号标注——语境词就在冒号前）、任一音带
/// 八度数字、或被括号明确包着时才当成调弦，否则不认——音阶行
/// "C D E F G A"、一列和弦名这类普通字母序列不再误判。返回（调弦串，
/// 是否明确标注）：明确标注 = 带八度或括号包裹（不靠语境词佐证）。
({String tuning, bool explicit})? _matchSixNotes(String window) {
  for (final m in _sixNotesRe.allMatches(window)) {
    final tokens = m.group(1)!.split(RegExp(_noteSep));
    if (tokens.length != 6) continue;
    // 括号包裹：候选两侧紧邻成对括号。
    final prev = m.start > 0 ? window[m.start - 1] : '';
    final after = window.substring(m.end).trimLeft();
    const open = '([{（';
    const close = ')]}）';
    final bracketed = prev != '' &&
        open.contains(prev) &&
        after.isNotEmpty &&
        close.contains(after[0]);
    final hasOctave = tokens.any((t) => t.contains(RegExp(r'\d')));
    final explicit = hasOctave || bracketed;
    if (!explicit && _ctxGap(window, m.start, m.end) > _ctxNearLimit) {
      continue;
    }

    final tokenRe = RegExp('^([A-Ga-g])([#♯b♭])?(\\d?)\$');
    final parsed = <(String, String, int?)>[]; // (字母, 升降号, 八度?)
    for (final t in tokens) {
      final tm = tokenRe.firstMatch(t);
      if (tm == null) return null;
      final oct = tm.group(3)!.isEmpty ? null : int.parse(tm.group(3)!);
      parsed.add((tm.group(1)!.toUpperCase(), tm.group(2) ?? '', oct));
    }

    // 标准调弦（从低到高 E2 A2 D3 G3 B3 E4）各弦的 midi。
    const std = [40, 45, 50, 55, 59, 64];
    int midiOf(String letter, String acc, int oct) =>
        12 * (oct + 1) + _pitchClass(letter, acc);

    List<int> assigned(bool reversed) {
      final list = reversed ? parsed.reversed.toList() : parsed;
      return [
        for (var i = 0; i < 6; i++)
          list[i].$3 != null
              ? midiOf(list[i].$1, list[i].$2, list[i].$3!)
              // 最低音弦与输出循环同一条"不高于 E2"的规则（缺陷 5a），
              // 否则反转判定会把降低较多的调弦串整体翻过来。
              : (i == 0
                  ? _lowestOctaveFor(_pitchClass(list[i].$1, list[i].$2))
                  : _nearestMidi(_pitchClass(list[i].$1, list[i].$2), std[i])),
      ];
    }

    // 数“低→高排列里 midi 下降”的相邻对：真实的六根弦几乎单调升高，
    // 原文是从高到低写时反转会明显更单调；两个方向一样差（对称调弦等
    // 无法判断）时按原文顺序保留。
    int violations(List<int> m) {
      var v = 0;
      for (var i = 0; i < 5; i++) {
        if (m[i] > m[i + 1]) v++;
      }
      return v;
    }

    final reversed = violations(assigned(true)) < violations(assigned(false));
    final list = reversed ? parsed.reversed.toList() : parsed;

    final out = <String>[];
    for (var i = 0; i < 6; i++) {
      final (letter, acc, oct) = list[i];
      // 缺八度的音：取与标准调弦同一根弦的音高最近的八度（相差不超过
      // 七个半音的范围里选最近；正好差六个半音时取低八度）。最低音弦
      // 例外：不高于标准最低音 E2——降低较多的低音弦（如 Drop A 的
      // 低音 A 取 A1）不抬高一个八度（2026-12-14 走查缺陷 5a）。已写
      // 八度的音保持作者写法。
      final pc = _pitchClass(letter, acc);
      final o = oct ?? (i == 0 ? _lowestOctaveFor(pc) : _octaveFor(pc, std[i]));
      // 升降号统一成 ASCII（♯→#、♭→b），与曲谱表 tuning 列写法一致。
      final a = acc.replaceAll('♯', '#').replaceAll('♭', 'b');
      out.add('$letter$a$o');
    }
    return (tuning: out.join(','), explicit: explicit);
  }
  return null;
}

/// 连写六音串展开：iPad 的 Vision 会把调弦音名连写、♯ 认成 `*`
/// （2026-12-23 真机实测："Tuning （6-1） DAD F*BD Capo 3"）。把靠近调弦
/// 语境词的连写串展开成空格分隔的写法，再走原有的六音串匹配。
/// 只认大写音名、整段恰好 6 个音——连写没有分隔，误判风险高于空格写法，
/// 所以必须靠近语境词。
String _expandGluedSix(String window) {
  final re = RegExp(
      '(?<![A-Za-z0-9])([A-G][#♯＃*b♭]?\\d?(?:[ \\t,/]*[A-G][#♯＃*b♭]?\\d?){5})'
      '(?![A-Za-z0-9])');
  return window.replaceAllMapped(re, (m) {
    if (_ctxGap(window, m.start, m.end) > _ctxNearLimit) return m.group(0)!;
    return RegExp('[A-G][#♯＃*b♭]?\\d?')
        .allMatches(m.group(1)!)
        .map((x) => x
            .group(0)!
            .replaceAll('♯', '#')
            .replaceAll('＃', '#')
            .replaceAll('*', '#'))
        .join(' ');
  });
}

/// 缺八度的最低音弦的八度：不高于标准最低音 E2（midi 40），取 ≤40 的
/// 最大候选（返回八度号）。
int _lowestOctaveFor(int pc) => (40 - (40 - pc) % 12) ~/ 12 - 1;

/// 六音串结果与已知预设值按**含八度的音高**比对（Eb ≡ D# 等音归一）：
/// 命中时改用预设值的规范写法——曲谱表按写法匹配预设名，文字里的降号
/// 写法串否则对不上按升号记法保存的预设（2026-12-14 走查缺陷 6c）。
/// 八度必须一致（2026-12-15 走查 D4）：Nashville (High Strung)
/// （E3 A3 D4 G4 B4 E5）与 Standard（E2…E4）音高类相同，只比音高类会
/// 被折叠成 Standard。任一侧有音解析不了时原样返回。
String _canonicalTuning(String tuning, Map<String, String> presets) {
  final mids = [for (final s in tuning.split(',')) _midiOfName(s)];
  if (mids.length != 6 || mids.contains(null)) return tuning;
  for (final v in presets.values) {
    final vm = [for (final s in v.split(',')) _midiOfName(s)];
    if (vm.length != 6 || vm.contains(null)) continue;
    var same = true;
    for (var i = 0; i < 6; i++) {
      if (mids[i] != vm[i]) {
        same = false;
        break;
      }
    }
    if (same) return v;
  }
  return tuning;
}

// 单个音名（如 "D#2"、"Eb3"，八度必带）的 midi；解析不了返回 null。
int? _midiOfName(String name) {
  final m = RegExp('^([A-Ga-g])([#♯b♭])?(\\d)\$').firstMatch(name.trim());
  if (m == null) return null;
  final pc = _pitchClass(m.group(1)!.toUpperCase(), m.group(2) ?? '');
  return 12 * (int.parse(m.group(3)!) + 1) + pc;
}

// 单个音名的音高类（0–11，八度可有可无）；解析不了返回 null。
// 五音补全只比音高类（见 _completeFive 的注释）。
int? _pcOfName(String name) {
  final m = RegExp('^([A-Ga-g])([#♯b♭])?').firstMatch(name.trim());
  if (m == null) return null;
  return _pitchClass(m.group(1)!.toUpperCase(), m.group(2) ?? '');
}

int _pitchClass(String letter, String acc) {
  const base = {'C': 0, 'D': 2, 'E': 4, 'F': 5, 'G': 7, 'A': 9, 'B': 11};
  var pc = base[letter]!;
  if (acc == '#' || acc == '♯') pc++;
  if (acc == 'b' || acc == '♭') pc--;
  return pc;
}

/// 距参考音最近的 midi（并列时取更低者）。
int _nearestMidi(int pc, int ref) {
  var best = 0;
  var bestDiff = 1 << 30;
  for (var oct = -1; oct <= 8; oct++) {
    final m = 12 * (oct + 1) + pc;
    final d = (m - ref).abs();
    if (d < bestDiff || (d == bestDiff && m < best)) {
      best = m;
      bestDiff = d;
    }
  }
  return best;
}

int _octaveFor(int pc, int ref) {
  final m = _nearestMidi(pc, ref);
  return m ~/ 12 - 1;
}

// ---------------------------------------------------------------------------
// 变调夹
// ---------------------------------------------------------------------------

// "Capo 2" / "Capo: 2" / "capo at 2" / "Capo@2" / "变调夹 2" / "Capo=3"。
// 分隔只允许空格/制表符/冒号/等号/句点类，不跨行，避免把几行之外的数字
// 当成品数。等号和全角句点都是系统 OCR 的实际输出（谱面写 "Capo=3fr"，
// OCR 输出 "Capo=3f"；"Capo • 2" 一类；2026-12-15 曲库样本实测）。
// capo / 变调夹 允许字母 / 字之间有空格（OCR 把 "Capo" 拆成 "Ca po"；
// 加空格容错不会误配普通英文词）。括号与破折号分隔的写法也认
// （"Capo (3)" / "Capo – 3"，2026-12-15 走查 Q5）。
final _capoRe = RegExp(
    '(?:c[ \\t]?a[ \\t]?p[ \\t]?o|变[ \\t]?调[ \\t]?夹)[ \\t]*'
    '(?:at[ \\t]*|@|[:：=＝.．。·(（\\-–—][ \\t]*)?(\\d+)',
    caseSensitive: false);

int? _parseCapo(String window) {
  for (final m in _capoRe.allMatches(window)) {
    // tryParse：超长数字串不能让整段解析抛错（2026-12-15 走查 D5）。
    final v = int.tryParse(m.group(1)!);
    if (v != null && v >= 0 && v <= 12) return v;
  }
  return null;
}

// ---------------------------------------------------------------------------
// 速度
// ---------------------------------------------------------------------------

// "BPM 96" / "BPM: 96" / "Tempo 108" / "♩=96" / "♩ = 96" / "q = 96"。
// ♩ 是四分音符符号 U+2669；字母 q 需要前面不是别的字母（防止 "Torq=96"）。
// • 是 iPad 的 Vision 把 ♩ 认成的符号（2026-12-23「陽」实测 "•= 76"）。
final _bpmRe = RegExp(
    '(?<![A-Za-z])(?:bpm|tempo)(?![A-Za-z])[ \\t]*[:：]?[ \\t]*(\\d+)'
    '|(?<![A-Za-z])[q♩•][ \\t]*=[ \\t]*(\\d+)',
    caseSensitive: false);

// OCR 把 ♩ 符号认丢后的整行 "= 76"（2026-12-15「陽」实测：系统 OCR
// 输出单独一行 "= 76"，符号本身不出现）。整行只有可选音符字母 + 等号 +
// 数字才算——谱面里的指法/和弦行不会是这个形状。
final _bpmEqLineRe = RegExp(
    r'^[ \t]*[♩qJjQ•]?[ \t]*[=＝][ \t]*(\d{1,3})[ \t]*$',
    multiLine: true);

// 速度表情词：制谱软件常写 "Freely ♩=75"。OCR 可能把 "♩ =" 整个认丢
// （2026-12-15「Ape in Snow」实测只剩 "Freely 」" 和远处单独的 "75"），
// 此时按"速度词附近独立成行的数字"兜底。
final _tempoWordRe = RegExp(
    '(?<![A-Za-z])(freely|slowly|moderato|andante|adagio|allegro|presto|'
    'lento|vivace|grave|larghetto|rubato|ritenuto)(?![A-Za-z])',
    caseSensitive: false);

int? _parseBpm(String window) {
  for (final m in _bpmRe.allMatches(window)) {
    // 范围写法不认（2026-12-15 走查 Q4）：「BPM 90-120」这类练习建议
    // 不能被当成速度，尤其不能压过后面真正的「♩=76」。
    final tail = window.substring(
        m.end, m.end + 3 > window.length ? window.length : m.end + 3);
    if (RegExp(r'^[ \t]*[-–—~]').hasMatch(tail)) continue;
    // tryParse：超长数字串不能让整段解析抛错（2026-12-15 走查 D5）。
    final v = int.tryParse((m.group(1) ?? m.group(2))!);
    if (v != null && v >= 30 && v <= 240) return v;
  }
  for (final m in _bpmEqLineRe.allMatches(window)) {
    final v = int.tryParse(m.group(1)!);
    if (v != null && v >= 30 && v <= 240) return v;
  }
  return _bpmNearTempoWord(window);
}

/// 速度词行及其后两行里的"独立成行数字"（整行只有数字）；范围仍 30–240。
/// 行序是按版面坐标排过的（见 ocr_reader.cpp），速度词与它的数字通常
/// 相邻。小节号常 <30 会被挡掉；≥30 的小节号有理论误判风险，与速度
/// 词同页出现的概率很低（2026-12-15 用户口径：宁漏勿错，但速度词旁的
/// 数字属于强信号）。
int? _bpmNearTempoWord(String window) {
  final lines = window.split(RegExp(r'\r\n|\r|\n'));
  final numLine = RegExp(r'^[ \t]*(\d{1,3})[ \t]*$');
  for (var i = 0; i < lines.length; i++) {
    if (!_tempoWordRe.hasMatch(lines[i])) continue;
    for (var j = i; j <= i + 2 && j < lines.length; j++) {
      final m = numLine.firstMatch(lines[j]);
      if (m == null) continue;
      final v = int.tryParse(m.group(1)!);
      if (v != null && v >= 30 && v <= 240) return v;
    }
  }
  return null;
}
