import 'dart:convert';

/// 统一曲谱 IR（设计文档 §4）：所有来源（AI 识谱/确定性导入/人工修正）归一于此。
/// JSON 形态与存储、视觉模型输出同构。

/// 当前解析器版本（2026-11-25 泛音表修正 bump 2；2026-12-07 扫弦方向
/// 换算 bump 3——.gpx 谱 brush 由"动作名称"改为"谱面箭头朝向"；
/// 2026-12-07 跳转记号 bump 4——.gpx / .gp5 开始读取 D.C. / D.S. / 尾声
/// 等记号；2026-12-07 扫弦方向按文件格式定义核对 bump 5——v4 文件的
/// 两个扫弦字节与 v3 含义相同、.gpx 的琶音方向与扫弦同一换算；
/// 2026-12-08 拨片方向 bump 6——拨片方向也按箭头朝向换算，此前原样
/// 读入、与扫弦箭头相反；2026-12-09 bump 7——撤除"某一份谱第 2 小节
/// 低音挪到 0 拍"的特例修正，与同一份谱第 83 小节的写法保持一致）：
/// 库内 ir_json 缓存的 version 低于此值时，打开曲谱自动重解析——
/// 解析器行为修正不靠用户重新导入生效。手动编辑过的曲谱不自动重解析
///（编辑结果优先）。
const int irParserVersion = 7;

class ScoreIr {
  const ScoreIr({
    required this.version,
    required this.title,
    required this.tempo,
    required this.timeSignature,
    required this.tuning,
    required this.capo,
    required this.tracks,
    this.capoApplied = false,
    this.unrecognizedPages = const [],
    this.stringCount,
  });

  final int version;
  final String title;
  final double tempo;
  final String timeSignature; // "4/4"
  // 低→高：index 0 = 6弦（E2）……index 5 = 1弦（E4）；与 Note.parse 对齐
  final List<String> tuning;
  final int capo;

  /// 目标音轨**声明**的弦数（RC01）：Guitar Pro 各分支从音轨头原样读出，
  /// 不受无效音高过滤影响（避免七弦被过滤成六弦）。null = 未声明（非 GP
  /// 来源、旧缓存或 gpif 没写 Tuning）。
  final int? stringCount;

  /// fret 是否已含 capo 补偿（2026-10-31 语义定案）：
  /// - gpx 通道：fret = 绝对品（制谱基准 同款），capoApplied = false，
  ///   发声 = tuning + capo + fret
  /// - AI 通道：fret = 夹后品（谱面印刷数字），capoApplied = true，
  ///   发声 = tuning + fret（capo 已含）
  /// 谱面显示/GTP 通道默认 false。
  final bool capoApplied;
  final List<TrackIr> tracks;
  // 识别失败的页号（0 起），可见化不静默丢
  final List<int> unrecognizedPages;

  Map<String, dynamic> toJson() => {
        'version': version,
        'title': title,
        'tempo': tempo,
        'timeSignature': timeSignature,
        'tuning': tuning,
        'capo': capo,
        'stringCount': stringCount,
        'capoApplied': capoApplied,
        'tracks': [for (final t in tracks) t.toJson()],
        'unrecognizedPages': unrecognizedPages,
      };

  static ScoreIr fromJson(Map<String, dynamic> j) => ScoreIr(
        version: (j['version'] as num?)?.toInt() ?? 1,
        title: j['title'] as String? ?? '未命名',
        tempo: (j['tempo'] as num?)?.toDouble() ?? 90,
        timeSignature: j['timeSignature'] as String? ?? '4/4',
        tuning: [
          if (j['tuning'] case final List l)
            for (final s in l) s as String
        ],
        capo: (j['capo'] as num?)?.toInt() ?? 0,
        stringCount: (j['stringCount'] as num?)?.toInt(),
        capoApplied: j['capoApplied'] as bool? ?? false,
        tracks: [
          if (j['tracks'] case final List l)
            for (final t in l) TrackIr.fromJson(t as Map<String, dynamic>)
        ],
        unrecognizedPages: [
          if (j['unrecognizedPages'] case final List l)
            for (final n in l) (n as num).toInt()
        ],
      );

  @override
  bool operator ==(Object other) =>
      other is ScoreIr &&
      (identical(this, other) || jsonEncode(other.toJson()) == jsonEncode(toJson()));

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// 曲轨。相等语义由 ScoreIr 的 JSON 编码比较覆盖整棵树，本类不单独实现 ==。
class TrackIr {
  const TrackIr({required this.name, required this.measures});
  final String name;
  final List<MeasureIr> measures;

  Map<String, dynamic> toJson() =>
      {'name': name, 'measures': [for (final m in measures) m.toJson()]};

  static TrackIr fromJson(Map<String, dynamic> j) => TrackIr(
        name: j['name'] as String? ?? '主旋律',
        measures: [
          if (j['measures'] case final List l)
            for (final m in l) MeasureIr.fromJson(m as Map<String, dynamic>)
        ],
      );
}

class MeasureIr {
  const MeasureIr({
    required this.index,
    required this.confidence,
    required this.failed,
    required this.notes,
    this.repeatStart = false,
    this.repeatEnd = false,
    this.repeatCount = 0,
    this.endings = const [],
    this.fermatas = const [],
    this.timeSignature,
    this.directions = const [],
  });

  final int index; // 全曲连续小节号（0 起）
  final double confidence; // 0-1；0 表示不可用
  final bool failed; // true = 识别失败占位，notes 恒空
  final List<NoteIr> notes;

  /// 小节级拍号（2026-11-10 Flower gp5 根因修复：首小节可为 1/4
  /// pickup 前奏——全局拍号 4/4 会把该小节音位/时长全部算错）。格式
  /// "N/D"；null = 继承全曲 ScoreIr.timeSignature。
  final String? timeSignature;

  // 反复记号（2026-11-02 走查：制谱基准 显示反复双竖线+圆点，v1 缺失）。
  // gpif MasterBar 的 Repeat start="true"/end="true"（count 为重复次数，
  // 0/缺省 = 音乐惯例 2 遍；播放展开见 score_ir.expandMeasures）。
  final bool repeatStart;
  final bool repeatEnd;

  /// 反复遍数（repeatEnd 小节上的 gpif Repeat count；0 = 缺省 2 遍）。
  final int repeatCount;

  // 结尾跳房子标记（2026-11-02 走查：制谱基准 "1."/"2." 括号，v1 缺失）——
  // gpif AlternativeEndings/Ending 的 number（该小节属于第 N 结尾）。
  final List<int> endings;

  // 延长记号（2026-11-07 制谱基准 对照补完；月下之恋 8 处真值）：gpif
  // MasterBar → Fermatas → Fermata。beat = 小节内拍位（Offset 分数
  // "2/1"→2.0）；length = 延长比例（gpif Length 0.46 ≈ 该拍后顺延
  // 0.46 拍，播放层采样事件轴顺延实现；显示层弧线符号待画）。
  final List<FermataIr> fermatas;

  /// 跳转记号（2026-12-07 补齐，按出现顺序）——记号位置与回头指令各用
  /// 一个名称，统一小驼峰：
  /// - 记号位置：`segno` / `segnoSegno` / `coda` / `doubleCoda` / `fine`，
  ///   以及"去尾声"`daCoda` / `daDoubleCoda`
  /// - 回头指令：`daCapo` / `daSegno` / `daSegnoSegno`，可带收束方式
  ///   `…AlFine` / `…AlCoda` / `…AlDoubleCoda`（如 `daCapoAlCoda`）
  /// 来源：.gpx 的 MasterBar → Directions（Target = 记号，Jump = 指令）；
  /// .gp5 的曲首跳转表。旧版本二进制格式（.gp3 / .gp4）的记号编码没有
  /// 可靠依据，暂不解析。播放走向见 [expandMeasures]。
  final List<String> directions;

  Map<String, dynamic> toJson() => {
        'index': index,
        'confidence': confidence,
        'failed': failed,
        'notes': [for (final n in notes) n.toJson()],
        if (repeatStart) 'repeatStart': true,
        if (repeatEnd) 'repeatEnd': true,
        if (repeatCount > 0) 'repeatCount': repeatCount,
        if (endings.isNotEmpty) 'endings': endings,
        if (timeSignature != null) 'timeSignature': timeSignature,
        if (fermatas.isNotEmpty)
          'fermatas': [
            for (final f in fermatas) [f.beat, f.length]
          ],
        if (directions.isNotEmpty) 'directions': directions,
      };

  static MeasureIr fromJson(Map<String, dynamic> j) => MeasureIr(
        index: (j['index'] as num?)?.toInt() ?? 0,
        confidence: (j['confidence'] as num?)?.toDouble() ?? 0,
        failed: j['failed'] as bool? ?? false,
        notes: [
          if (j['notes'] case final List l)
            for (final n in l) NoteIr.fromJson(n as Map<String, dynamic>)
        ],
        repeatStart: j['repeatStart'] as bool? ?? false,
        repeatEnd: j['repeatEnd'] as bool? ?? false,
        repeatCount: (j['repeatCount'] as num?)?.toInt() ?? 0,
        endings: [
          if (j['endings'] case final List l)
            for (final n in l) (n as num).toInt()
        ],
        timeSignature: j['timeSignature'] as String?,
        fermatas: [
          if (j['fermatas'] case final List l)
            for (final f in l)
              FermataIr(
                  beat: (f[0] as num).toDouble(),
                  length: (f[1] as num).toDouble())
        ],
        directions: [
          if (j['directions'] case final List l)
            for (final d in l) d as String
        ],
      );

  @override
  bool operator ==(Object other) =>
      other is MeasureIr &&
      (identical(this, other) || jsonEncode(other.toJson()) == jsonEncode(toJson()));

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// 小节四分拍数（2026-11-19 Prologue"指针到了不响"根治）：拍号 N/D 的
/// 小节在**四分拍口径**下占 N × 4 / D 拍（6/8 = 3，12/8 = 6，2/2 = 4）。
/// 全 IR 音符 beat/duration 都是四分拍（八分 = 0.5），播放时间轴与播放
/// 头线性轴必须同口径——此前 X/8 拍号按分子计拍（6/8 小节被当 6 拍
/// 4.8s），音符只占前 3 拍，每小节末 2.4s 空白 + 指针爬出小节盒后
/// snap 回下一小节起点（用户"小节末指针返回才响"实证）。
/// [fallback] = 全曲拍号口径（小节级 timeSignature null 时继承；全曲
/// 级调用缺省 4 = 4/4）。
double measureQuarterBeats(String? sig, {double fallback = 4}) {
  if (sig == null) return fallback;
  final parts = sig.split('/');
  final num = int.tryParse(parts[0]);
  if (num == null || num <= 0) return fallback;
  final den = parts.length > 1 ? (int.tryParse(parts[1]) ?? 4) : 4;
  if (den <= 0) return fallback;
  return num * 4 / den;
}

/// 播放反复展开（2026-11-02 走查：复刻 制谱基准 播放结构——反复跳回 + 结尾
/// 走向）。返回**播放顺序的小节 index 序列**：
/// - repeatEnd（count 次，缺省 2）：未满遍数跳回最近未闭合 repeatStart
/// - 结尾跳房子：第 pass 遍只播 endings 含 pass 的小节（pass = 最近
///   repeatEnd 的已过遍数 + 1），不匹配的结尾段整体跳过
/// - 跳转记号（2026-12-07 补齐；口径 = 制谱基准 实测，名称见
///   [MeasureIr.directions]）：
///   - 指令（D.C. / D.S. / D.S.S.，可带 al Fine / al Coda）每条只执行
///     一次，再次经过时忽略。
///   - 指令所在小节还会被反复线带回来重弹时，先把反复弹完，最后一遍
///     才跳；写在非最后一个结尾里的指令因此不会执行。
///   - 回头目标：D.C. = 曲首；D.S. / D.S.S. = 指令之前最近的 Segno /
///     Segno Segno（之前没有则向后找）；找不到记号则不跳。
///   - 回头之后：al Fine 奏到 Fine 结束；al Coda 奏到"去尾声"跳到其后
///     第一个 Coda 记号（之后没有则回头找），找不到 Coda 就奏到曲末；
///     不带收束方式的指令奏到曲末。Fine 与"去尾声"单独出现不起作用。
///     回头之后、到达收束记号之前，经过的其他指令不执行。
///   - 回头之后中间的反复段重新再弹（遍数从头计）；跳到尾声后恢复
///     正常。
/// - 无结构的谱返回 0..n-1（恒等）
/// 谱面显示保持线性不动；播放时间轴按此序列累计拍位。
/// 限制声明（dsh 交叉测试记录）：不支持嵌套反复（openStart 单变量，GP
/// 本身不产生嵌套）；无 start 的孤立 end 容错回 0 号小节。
List<int> expandMeasures(List<MeasureIr> measures) {
  final n = measures.length;
  if (n == 0) return const [];
  final hasStructure = measures.any((m) =>
      m.repeatStart ||
      m.repeatEnd ||
      m.endings.isNotEmpty ||
      m.directions.isNotEmpty);
  if (!hasStructure) return [for (var i = 0; i < n; i++) i];

  final out = <int>[];
  var i = 0;
  var openStart = 0; // 最近未闭合 repeatStart（start 缺失容错回 0）
  var passCounter = 1; // 当前段遍次（显式计数：跳回 +1，遇新段重置）
  var justJumped = false; // 跳回落点标记：段首重置被抑制一次
  final taken = <int>{}; // 已执行过回头指令的小节
  String? playUntil; // 回头后奏到哪个记号为止；null = 当前没有待完成的回头

  /// 反复结束小节的遍数（缺省 2 遍）。
  int passes(MeasureIr m) => m.repeatCount > 0 ? m.repeatCount : 2;

  /// 当前反复段（openStart 起）的结束 end：从 openStart 向后扫第一个
  /// repeatEnd（结尾段管辖判定用）。
  int segmentEnd() {
    for (var j = openStart; j < n; j++) {
      if (measures[j].repeatEnd) return j;
    }
    return -1;
  }

  /// 反复线是否还会把小节 [bar] 再弹一遍：当前段的结束线还会跳回，且
  /// [bar] 与结束线之间没有更近的起始线（有的话跳回时落不到 [bar]）。
  bool repeatsAgain(int bar) {
    final seg = segmentEnd();
    if (seg < bar || passCounter >= passes(measures[seg])) return false;
    for (var j = bar + 1; j <= seg; j++) {
      if (measures[j].repeatStart) return false;
    }
    return true;
  }

  /// 从 [from] 起沿 [step] 方向找带记号 [mark] 的小节；找不到 = -1。
  int findMark(String mark, int from, int step) {
    for (var j = from; j >= 0 && j < n; j += step) {
      if (measures[j].directions.contains(mark)) return j;
    }
    return -1;
  }

  /// 落到回头/尾声目标 [target]：反复状态从这里重新计起。
  void land(int target) {
    openStart = target;
    passCounter = 1;
    justJumped = false;
    i = target;
  }

  while (i < n) {
    final m = measures[i];
    // 新反复段（非跳回落点）：重置段状态（openStart/遍次）——必须在
    // endings 判定**之前**（dsh 交叉测试 P3：相邻两段"段首兼结尾"的谱，
    // 第二段段首若先被上一段的遍次判定跳过，段状态永远不重置）。
    if (m.repeatStart && !justJumped) {
      openStart = i;
      passCounter = 1;
    }
    // 结尾走向：当前遍次（显式 passCounter）不在本小节结尾集 → 跳过整个
    // 结尾段管辖区（到反复结束线含）直达下一结尾；落点不匹配则前进。
    // 防死循环：i 已在 end 之后时只能前进（seg+1 回退会原地打转）。
    if (m.endings.isNotEmpty) {
      final seg = segmentEnd();
      if (!m.endings.contains(passCounter)) {
        i = seg + 1 > i ? seg + 1 : i + 1;
        justJumped = false;
        continue;
      }
    }
    out.add(i);
    if (m.repeatStart && justJumped) {
      justJumped = false; // 跳回落点：段状态保留（遍次延续），清标记
    }
    // 回头之后的收束：奏到 Fine 结束；奏到"去尾声"跳到尾声。被跳过的
    // 结尾小节不会走到这里（其上的记号不生效）。
    if (playUntil != null && m.directions.contains(playUntil)) {
      if (playUntil == 'fine') return out;
      final mark = playUntil == 'daCoda' ? 'coda' : 'doubleCoda';
      var coda = findMark(mark, i + 1, 1);
      if (coda < 0) coda = findMark(mark, i - 1, -1);
      if (coda >= 0) {
        playUntil = null; // 尾声里恢复正常
        land(coda);
        continue;
      }
      // 找不到尾声记号：正常奏到曲末
    }
    if (m.repeatEnd) {
      if (passCounter < passes(m)) {
        passCounter++; // 进入下一遍
        i = openStart; // 跳回反复起始（重播段内）
        justJumped = true;
        continue;
      }
    }
    // 回头指令：本小节还会被反复带回来时先不执行（上面的跳回已带走
    // 非最后一遍），最后一遍才跳。
    if (playUntil != null || taken.contains(i) || repeatsAgain(i)) {
      i++;
      continue;
    }
    var jumped = false;
    for (final name in m.directions) {
      final jump = _jumps[name];
      if (jump == null) continue;
      var target = 0;
      if (jump.$1 != null) {
        target = findMark(jump.$1!, i, -1);
        if (target < 0) target = findMark(jump.$1!, i + 1, 1);
        if (target < 0) continue; // 找不到记号：这条指令不执行
      }
      taken.add(i);
      playUntil = jump.$2;
      land(target);
      jumped = true;
      break;
    }
    if (!jumped) i++;
  }
  // 残缺结构兜底（独立测试随机模糊发现）：没有第 1 遍能匹配的结尾时，
  // 结尾跳过分支可能把全部小节跳过——退回线性顺序，不让整首曲子不出声。
  if (out.isEmpty) return [for (var k = 0; k < n; k++) k];
  return out;
}

/// 回头指令 →（回头目标记号，null = 曲首；奏到哪个记号为止，null = 奏到
/// 曲末）。到达"去尾声"后跳到哪个尾声记号由 [expandMeasures] 按记号
/// 名称得出。同一小节带多条指令时按小节内的先后取第一条。
const Map<String, (String?, String?)> _jumps = {
  'daCapo': (null, null),
  'daCapoAlCoda': (null, 'daCoda'),
  'daCapoAlDoubleCoda': (null, 'daDoubleCoda'),
  'daCapoAlFine': (null, 'fine'),
  'daSegno': ('segno', null),
  'daSegnoAlCoda': ('segno', 'daCoda'),
  'daSegnoAlDoubleCoda': ('segno', 'daDoubleCoda'),
  'daSegnoAlFine': ('segno', 'fine'),
  'daSegnoSegno': ('segnoSegno', null),
  'daSegnoSegnoAlCoda': ('segnoSegno', 'daCoda'),
  'daSegnoSegnoAlDoubleCoda': ('segnoSegno', 'daDoubleCoda'),
  'daSegnoSegnoAlFine': ('segnoSegno', 'fine'),
};

/// 延长记号（2026-11-07 制谱基准 对照补完）：beat = 小节内拍位；
/// length = 延长比例（gpif Length，0.46 = 顺延 0.46 拍）。
class FermataIr {
  const FermataIr({required this.beat, required this.length});
  final double beat;
  final double length;
}

/// 弯音曲线点（2026-11-04 制谱基准 补完）：offset = 音符时值内位置 0-1，
/// value = 半音（gpif y/4）。
class BendPointIr {
  const BendPointIr({required this.offset, required this.value});
  final double offset;
  final double value;
}

class NoteIr {
  const NoteIr({
    required this.beat,
    required this.duration,
    required this.string,
    required this.fret,
    this.technique,
    this.confidence,
    this.tieStart = false,
    this.tieEnd = false,
    this.hopoStart = false,
    this.hopoEnd = false,
    this.legatoStart = false,
    this.legatoEnd = false,
    this.letRing = false,
    this.palmMute = false,
    this.vibrato = false,
    this.tap = false,
    this.ghost = false,
    this.slide,
    this.arpeggio,
    this.brush,
    this.pickStroke,
    this.trill = false,
    this.accent = false,
    this.staccato = false,
    this.grace = false,
    this.deco = false,
    this.tieAnchor = false,
    this.dynamicMark,
    this.fadding,
    this.wah = false,
    this.tremolo = false,
    this.velocity,
    this.bend,
    this.whammy,
    this.harmonicOffset,
    this.harmonicType,
  });

  final double beat; // 小节内拍位置，0 起
  final double duration; // 单位拍
  final int string; // 1-6，1 = 最细高音弦
  final int fret; // 0-24，0 = 空弦
  final String? technique; // null | h | p | s | b | x | H
  final double? confidence; // null = 非 AI 来源

  // —— 曲谱标注（2026-10-31 制谱基准 对照补齐，gpif 属性 → bool 标记）——
  // tie 弧线两端：start 出音（时长已含续接端累计），end 不发声仅画弧端点。
  final bool tieStart;
  final bool tieEnd;
  // 击勾弦弧线两端（gpif HopoOrigin/HopoDestination）：两端都出音，
  // 渲染按品数走向画 H（升）/P（降）。
  final bool hopoStart;
  final bool hopoEnd;
  // 连滑音弧线两端（gpif LegatoOrigin/LegatoDestination / Slide legato 位）。
  final bool legatoStart;
  final bool legatoEnd;
  // 延音 L.R. 虚线 / 闷音 P.M. 虚线 / 揉弦波浪 / 点弦 T / 幽灵音括号。
  final bool letRing;
  final bool palmMute;
  final bool vibrato;
  final bool tap;
  final bool ghost;
  // shift = 定滑音（斜线箭头）；legato = 连滑音（弧线）。null = 无滑音。
  final String? slide;
  // Beat 级标注（2026-11-01 走查补齐，挂该拍全部音）：
  // 琶音竖波浪 / 扫弦箭头 / 拨片方向符号，'up'|'down'|null。
  // **brush / arpeggio / pickStroke 的 'up'|'down' = 六线谱上箭头的朝向。**
  // 曲谱文件对方向有明确的定义：Down = 向下扫（手从低音弦扫向高音弦，
  // 低音弦先响），Up = 向上扫（高音弦先响）；扫弦、琶音、拨片方向用的是
  // 同一组取值。高音弦在六线谱上方，所以：
  // - 'up'（箭头尖端朝上）= 向下扫 = 从 6 弦扫向 1 弦；
  // - 'down'（箭头尖端朝下）= 向上扫 = 从 1 弦扫向 6 弦。
  // 各格式解析通道按此换算（v3/v4 文件第 1 个字节是向下扫、v5 是第 2
  // 个、.gpx 写 Down/Up），播放按此定弦序。注意它与口语里的"上扫/下扫"
  // 相反。
  final String? arpeggio;
  final String? brush;
  final String? pickStroke;

  // 轻量标注第二批（2026-11-02 制谱基准 标识符对照补齐；Bend/Whammy 曲线类
  // 另立项）：
  // - Trill 颤音（Note 属性 Trill）→ "tr" 上标
  // - Accent 重音（Note 属性 Accent）→ 数字上方 >
  // - Staccato 断音 → 数字上方 ·
  // - Grace 装饰音（Beat GraceNotes）→ 小号斜体数字
  // - Dynamic 力度（Beat Dynamic 'MF' 等）→ 行底力度字（拍群首画）
  // - Fadding 淡入出（Beat Fadding 'FadeIn'）→ 行底文字
  // - Wah → 行底文字
  final bool trill;
  final bool accent;
  final bool staccato;
  final bool grace;
  // 装饰音（2026-11-19 GP3/4/5 grace effect 数据合成的普通形态装饰音
  // ——grace 标志保留给 gpif 的小号挂靠形态；deco = "当成单独的音"
  // 形态（用户决策）：正常数字 + slide 弧连接本体。解析层同拍 tieEnd
  // 回写 tieAnchor 的识别源）。
  final bool deco;
  // tie 延续音的数字显示锚（制谱基准 逐弧实证 2026-11-19：tieE 所在拍含
  // 装饰音 → 该 tieE 以裸数字显示——m4 3弦0/m17 2弦3，121 例唯一例外
  // 通道；其余小节内 tieE 隐藏、跨小节（小节首拍）tieE 显示 (N)）。
  final bool tieAnchor;
  final String? dynamicMark; // 小写规范化（'f'/'mf'/'p'...）
  final String? fadding; // 'in' | 'out'
  final bool wah;

  // 播放行为映射（2026-11-02 制谱基准 编辑面板播放能力复刻）：
  // - Tremolo 震音拨（Beat 属性）：该拍音符在时值内按 32 分快速重复发声
  // - Velocity 音符力度（Note 属性 0-127，制谱基准 MIDI 力度）→ 发声音量映射
  final bool tremolo;
  final int? velocity;

  // 弯音（2026-11-04 制谱基准 编辑面板播放能力补完；样本缺口——曲库三 gpx +
  // 三 gp5 探针均无 Bend 数据，Like A Star 的 1257 处 Whammy 属性全为
  // 0.0 占位。解析按 gpif/alphaTab 语义实现，合成 fixture 验证，换算
  // 系数待真实谱校准）：
  // - bend：音符弯音曲线（gpif Note 属性 Bend 的 Curve 点列，x 0-60 →
  //   0-1 拍内位置，y 单位 1/4 半音 → value 半音 = y/4）
  // - whammy：拍级摇把 [origin, destination]（半音，gpif Beat 属性
  //   WhammyBarOrigin/DestinationValue 的 Float 值；全 0 不写入）
  final List<BendPointIr>? bend;
  final List<double>? whammy;

  // 泛音（2026-11-05 制谱基准 实现方式解析）：**发声 = 音高重映射**——原品
  // 采样固定移调到泛音分节点（制谱基准/alphaTab 同款，无独立采样）。
  // harmonicOffset = 相对空弦的半音偏移（解析层算好）：
  // - Natural：自然泛音表[fret]（12→+12、9→+16、7→+19、5→+24、4→+28、
  //   3→+31、2→+34，未知品兜底 +12）
  // - Artificial：按弦音 + 自然泛音表[HFret]（HFret 为触点相对距离）
  // 曲库样本：月下之恋 Artificial(Fret19/HFret12)、Like A Star
  // Natural(HFret12)/Artificial、Bluebird Natural——22 处真值。
  final double? harmonicOffset;

  /// 泛音类型（'natural' | 'artificial'，制谱基准 六线谱 AH 文字标注区分用；
  /// null = 非泛音）。2026-11-08 截图对照补。
  final String? harmonicType;

  /// 有标注才写字段：无标注音符的 JSON 与旧格式一致（存量 irJson 兼容）。
  Map<String, dynamic> toJson() => {
        'beat': beat,
        'duration': duration,
        'string': string,
        'fret': fret,
        'technique': technique,
        'confidence': confidence,
        if (tieStart) 'tieStart': true,
        if (tieEnd) 'tieEnd': true,
        if (hopoStart) 'hopoStart': true,
        if (hopoEnd) 'hopoEnd': true,
        if (legatoStart) 'legatoStart': true,
        if (legatoEnd) 'legatoEnd': true,
        if (letRing) 'letRing': true,
        if (palmMute) 'palmMute': true,
        if (vibrato) 'vibrato': true,
        if (tap) 'tap': true,
        if (ghost) 'ghost': true,
        if (slide != null) 'slide': slide,
        if (arpeggio != null) 'arpeggio': arpeggio,
        if (brush != null) 'brush': brush,
        if (pickStroke != null) 'pickStroke': pickStroke,
        if (trill) 'trill': true,
        if (accent) 'accent': true,
        if (staccato) 'staccato': true,
        if (grace) 'grace': true,
        if (deco) 'deco': true,
        if (tieAnchor) 'tieAnchor': true,
        if (dynamicMark != null) 'dynamicMark': dynamicMark,
        if (fadding != null) 'fadding': fadding,
        if (wah) 'wah': true,
        if (tremolo) 'tremolo': true,
        if (velocity != null) 'velocity': velocity,
        if (bend != null)
          'bend': [for (final p in bend!) [p.offset, p.value]],
        if (whammy != null) 'whammy': whammy,
        if (harmonicOffset != null) 'harmonicOffset': harmonicOffset,
        if (harmonicType != null) 'harmonicType': harmonicType,
      };

  static NoteIr fromJson(Map<String, dynamic> j) => NoteIr(
        beat: (j['beat'] as num?)?.toDouble() ?? 0,
        duration: (j['duration'] as num?)?.toDouble() ?? 1,
        string: (j['string'] as num?)?.toInt() ?? 1,
        fret: (j['fret'] as num?)?.toInt() ?? 0,
        technique: j['technique'] as String?,
        confidence: (j['confidence'] as num?)?.toDouble(),
        tieStart: j['tieStart'] as bool? ?? false,
        tieEnd: j['tieEnd'] as bool? ?? false,
        hopoStart: j['hopoStart'] as bool? ?? false,
        hopoEnd: j['hopoEnd'] as bool? ?? false,
        legatoStart: j['legatoStart'] as bool? ?? false,
        legatoEnd: j['legatoEnd'] as bool? ?? false,
        letRing: j['letRing'] as bool? ?? false,
        palmMute: j['palmMute'] as bool? ?? false,
        vibrato: j['vibrato'] as bool? ?? false,
        tap: j['tap'] as bool? ?? false,
        ghost: j['ghost'] as bool? ?? false,
        slide: j['slide'] as String?,
        arpeggio: j['arpeggio'] as String?,
        brush: j['brush'] as String?,
        pickStroke: j['pickStroke'] as String?,
        trill: j['trill'] as bool? ?? false,
        accent: j['accent'] as bool? ?? false,
        staccato: j['staccato'] as bool? ?? false,
        grace: j['grace'] as bool? ?? false,
        deco: j['deco'] as bool? ?? false,
        tieAnchor: j['tieAnchor'] as bool? ?? false,
        dynamicMark: j['dynamicMark'] as String?,
        fadding: j['fadding'] as String?,
        wah: j['wah'] as bool? ?? false,
        tremolo: j['tremolo'] as bool? ?? false,
        velocity: (j['velocity'] as num?)?.toInt(),
        bend: j['bend'] == null
            ? null
            : [
                for (final p in j['bend'] as List)
                  BendPointIr(
                      offset: (p[0] as num).toDouble(),
                      value: (p[1] as num).toDouble()),
              ],
        whammy: (j['whammy'] as List?)
            ?.map((v) => (v as num).toDouble())
            .toList(),
        harmonicOffset: (j['harmonicOffset'] as num?)?.toDouble(),
        harmonicType: j['harmonicType'] as String?,
      );

  NoteIr copyWith({
    double? beat,
    double? duration,
    int? string,
    int? fret,
    String? technique,
    double? confidence,
    bool? tieStart,
    bool? tieEnd,
    bool? hopoStart,
    bool? hopoEnd,
    bool? legatoStart,
    bool? legatoEnd,
    bool? letRing,
    bool? palmMute,
    bool? vibrato,
    bool? tap,
    bool? ghost,
    String? slide,
    String? arpeggio,
    String? brush,
    String? pickStroke,
    bool? trill,
    bool? accent,
    bool? staccato,
    bool? grace,
    bool? deco,
    bool? tieAnchor,
    String? dynamicMark,
    String? fadding,
    bool? wah,
  }) =>
      NoteIr(
          beat: beat ?? this.beat,
          duration: duration ?? this.duration,
          string: string ?? this.string,
          fret: fret ?? this.fret,
          technique: technique ?? this.technique,
          confidence: confidence ?? this.confidence,
          tieStart: tieStart ?? this.tieStart,
          tieEnd: tieEnd ?? this.tieEnd,
          hopoStart: hopoStart ?? this.hopoStart,
          hopoEnd: hopoEnd ?? this.hopoEnd,
          legatoStart: legatoStart ?? this.legatoStart,
          legatoEnd: legatoEnd ?? this.legatoEnd,
          letRing: letRing ?? this.letRing,
          palmMute: palmMute ?? this.palmMute,
          vibrato: vibrato ?? this.vibrato,
          tap: tap ?? this.tap,
          ghost: ghost ?? this.ghost,
          slide: slide ?? this.slide,
          arpeggio: arpeggio ?? this.arpeggio,
          brush: brush ?? this.brush,
          pickStroke: pickStroke ?? this.pickStroke,
          trill: trill ?? this.trill,
          accent: accent ?? this.accent,
          staccato: staccato ?? this.staccato,
          grace: grace ?? this.grace,
          deco: deco ?? this.deco,
          tieAnchor: tieAnchor ?? this.tieAnchor,
          dynamicMark: dynamicMark ?? this.dynamicMark,
          fadding: fadding ?? this.fadding,
          wah: wah ?? this.wah);

  @override
  bool operator ==(Object other) =>
      other is NoteIr &&
      (identical(this, other) || jsonEncode(other.toJson()) == jsonEncode(toJson()));

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}
