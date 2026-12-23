import 'package:flutter_test/flutter_test.dart';
import 'package:guitarbar/core/score/pdf_meta_parser.dart';

// 调用方传入的"预设名 → 调弦音序列"（内置预设 + 用户自定义），格式与
// 曲谱表 tuning 列一致：从低音弦到高音弦，逗号分隔，带八度。
const knownTunings = {
  'DADGAD': 'D2,A2,D3,G3,A3,D4',
  'Drop D': 'D2,A2,D3,G3,B3,E4',
  'Open D': 'D2,A2,D3,F#3,A3,D4',
  'Open D Minor': 'D2,A2,D3,F3,A3,D4',
  'Half Step Down': 'Eb2,Ab2,Db3,Gb3,Bb3,Eb4',
  'Drop C': 'C2,G2,C3,F3,A3,D4',
  'Standard': 'E2,A2,D3,G3,B3,E4',
  'Nashville (High Strung)': 'E3,A3,D4,G4,B4,E5',
};

void main() {
  group('预设名识别', () {
    test('Tuning: DADGAD', () {
      final m = parsePdfMeta('Tuning: DADGAD', knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,G3,A3,D4');
    });

    test('不区分大小写', () {
      final m = parsePdfMeta('tuning: dadgad', knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,G3,A3,D4');
    });

    test('Drop D', () {
      final m = parsePdfMeta('Guitar: Drop D\nStandard notation',
          knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,G3,B3,E4');
    });

    test('Open D 优先匹配更长的预设名', () {
      // "Open D Minor" 比 "Open D" 长，应匹配到 Open D Minor 而不是 Open D。
      final m = parsePdfMeta('Open D Minor', knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,F3,A3,D4');
    });

    test('预设名不会在普通单词里被误匹配', () {
      // "Drop Dead" 里 "Drop D" 后面紧跟字母，不是整词。
      final m = parsePdfMeta('The song drops dead notes', knownTunings: knownTunings);
      expect(m?.tuning, isNull);
    });

    test('单字母预设名不参与匹配', () {
      final m = parsePdfMeta('Key of D', knownTunings: {
        ...knownTunings,
        'D': 'D2,A2,D3,G3,A3,D4',
      });
      expect(m, isNull);
    });

    test('有调弦语境词时只认语境词旁的预设名（缺陷 5a：Standard notation 不误判）',
        () {
      // DADGAD 谱首页先写"五线谱记法"的英文说法，再标调弦。
      final m = parsePdfMeta('Standard notation\nTuning: DADGAD',
          knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,G3,A3,D4');
    });

    test('没有语境词时保持"出现位置最早"（与收紧前一致）', () {
      final m = parsePdfMeta('Guitar: Open D\nStandard notation',
          knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,F#3,A3,D4');
    });
  });

  group('六音串识别', () {
    test('带八度、从低到高写', () {
      final m = parsePdfMeta(
          '(D2 A2 D3 F#3 A3 D4)', knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,F#3,A3,D4');
    });

    test('带八度、从高到低写，反转存储', () {
      // 制谱软件习惯从高音弦写到低音弦。
      final m = parsePdfMeta(
          'Tuning (E4 B3 G3 D3 A2 E2)', knownTunings: knownTunings);
      expect(m?.tuning, 'E2,A2,D3,G3,B3,E4');
    });

    test('不带八度、从低到高写', () {
      final m = parsePdfMeta('Tuning: D A D G A D', knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,G3,A3,D4');
    });

    test('不带八度、从高到低写，反转后按标准调弦定八度', () {
      // 收紧后（缺陷 6a）：裸字母序列必须带调弦语境词才当调弦。
      final m = parsePdfMeta('Tuning: E B G D A E', knownTunings: knownTunings);
      expect(m?.tuning, 'E2,A2,D3,G3,B3,E4');
    });

    test('音阶字母串不误判为调弦串（缺陷 6a）', () {
      // 六个裸音名字母、无语境词、无八度、无括号标注：音阶行 / 和弦名
      // 一类的普通序列不再当成调弦。
      expect(
        parsePdfMeta('The scale goes C D E F G A', knownTunings: knownTunings)
            ?.tuning,
        isNull,
      );
      expect(
        parsePdfMeta('Chords: C D E F G A', knownTunings: knownTunings)?.tuning,
        isNull,
      );
    });

    test('带八度的音阶字母串仍算显式调弦串（收紧不误伤）', () {
      final m = parsePdfMeta('Notes: C3 D3 E3 F3 G3 A3',
          knownTunings: knownTunings);
      expect(m?.tuning, 'C3,D3,E3,F3,G3,A3');
    });

    test('逗号分隔与 Unicode 升降号', () {
      // 半音下调，♭ 记号统一输出为 b。
      final m = parsePdfMeta(
          'Tuning: E♭2,A♭2,D♭3,G♭3,B♭3,E♭4', knownTunings: knownTunings);
      expect(m?.tuning, 'Eb2,Ab2,Db3,Gb3,Bb3,Eb4');
    });

    test('缺八度的音按同一根弦最近的八度补齐', () {
      // Drop C 写成六音：C G C F A D → C2,G2,C3,F3,A3,D4。
      final m = parsePdfMeta('Drop C tuning: C G C F A D',
          knownTunings: knownTunings);
      expect(m?.tuning, 'C2,G2,C3,F3,A3,D4');
    });

    test('缺八度的最低音弦不高于标准最低音：Drop A 低音取 A1（缺陷 5a）', () {
      // 低音 A 离 A2 更近，但降低较多的低音弦不抬高一个八度。
      final m = parsePdfMeta('Tuning: A E A D G B', knownTunings: knownTunings);
      expect(m?.tuning, 'A1,E2,A2,D3,G3,B3');
    });

    test('预设名与裸字母序列并存时取预设名（缺陷 6b）', () {
      // 同一段里预设名明确标注，正文另有靠近语境词的裸音名字母序列。
      final m = parsePdfMeta(
          'Tuning: DADGAD\nTune the strings D G D G A D gradually',
          knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,G3,A3,D4');
    });

    test('降号写法的六音串按音高等同到升号记法的预设值（缺陷 6c）', () {
      // 文字用降号（Eb ≡ D#）：识别结果对不上按升号记法保存的预设，
      // 按音高等同后回填预设的规范写法。
      final m = parsePdfMeta('Tuning: Eb Ab Db Gb Bb Eb', knownTunings: {
        'Sharp Half Down': 'D#2,G#2,C#3,F#3,A#3,D#4',
      });
      expect(m?.tuning, 'D#2,G#2,C#3,F#3,A#3,D#4');
    });

    test('斜杠分隔', () {
      // 收紧后（缺陷 6a）：裸串要有语境词。
      final m = parsePdfMeta('Tuning: D/A/D/G/A/D', knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,G3,A3,D4');
    });

    test('同时出现预设名与六音串时以六音串为准', () {
      final m = parsePdfMeta('Tuning: DADGAD (D2 A2 D3 G3 B3 E4)',
          knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,G3,B3,E4');
    });
  });

  group('连写六音串（2026-12-23 iPad Vision 实测）', () {
    test('Tuning （6-1） DAD F*BD Capo 3：连写 + * 当升号', () {
      // iPad 上 Vision 的原始输出：音名连写、♯ 认成 *、♩ 认成 •。
      final m = parsePdfMeta(
          '陽\nComposed & transcribed by Yemin Wang\n'
          'Tuning （6-1） DAD F*BD Capo 3\n•= 76\nAA1',
          knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,F#3,B3,D4');
      expect(m?.capo, 3);
      expect(m?.bpm, 76);
    });

    test('整段连写也认', () {
      expect(
          parsePdfMeta('Tuning: DADF#BD', knownTunings: knownTunings)?.tuning,
          'D2,A2,D3,F#3,B3,D4');
    });

    test('离语境词远的连写词不认（防误判）', () {
      expect(
          parsePdfMeta('Tuning: nothing here\nThe word FACADE is far away',
                  knownTunings: knownTunings)
              ?.tuning,
          isNull);
    });

    test('不是恰好 6 个音的连写不认', () {
      expect(
          parsePdfMeta('Tuning: DADF#BDE', knownTunings: knownTunings)?.tuning,
          isNull);
    });
  });

  group('变调夹', () {
    test('Capo 2', () {
      expect(parsePdfMeta('Capo 2', knownTunings: knownTunings)?.capo, 2);
    });

    test('Capo: 2 / capo at 3 / 变调夹 4', () {
      expect(parsePdfMeta('Capo: 2', knownTunings: knownTunings)?.capo, 2);
      expect(parsePdfMeta('capo at 3', knownTunings: knownTunings)?.capo, 3);
      expect(parsePdfMeta('变调夹 4', knownTunings: knownTunings)?.capo, 4);
    });

    test('超出 0–12 范围被忽略', () {
      expect(parsePdfMeta('Capo 14', knownTunings: knownTunings)?.capo, isNull);
      // 超范围的被跳过后，取范围内那个。
      expect(
          parsePdfMeta('Capo 14, Capo 5', knownTunings: knownTunings)?.capo, 5);
    });
  });

  group('速度', () {
    test('BPM 96 与 BPM: 96', () {
      expect(parsePdfMeta('BPM 96', knownTunings: knownTunings)?.bpm, 96);
      expect(parsePdfMeta('BPM: 96', knownTunings: knownTunings)?.bpm, 96);
    });

    test('Tempo: 108', () {
      expect(parsePdfMeta('Tempo: 108', knownTunings: knownTunings)?.bpm, 108);
    });

    test('♩=96 与 ♩ = 96', () {
      expect(parsePdfMeta('♩=96', knownTunings: knownTunings)?.bpm, 96);
      expect(parsePdfMeta('♩ = 96', knownTunings: knownTunings)?.bpm, 96);
    });

    test('字母 q 的写法', () {
      expect(parsePdfMeta('q = 96', knownTunings: knownTunings)?.bpm, 96);
      // 单词里的 q 不算。
      expect(parsePdfMeta('Torq=96', knownTunings: knownTunings)?.bpm, isNull);
    });

    test('出现多个时取第一个', () {
      expect(
        parsePdfMeta('BPM 90, Tempo 120', knownTunings: knownTunings)?.bpm,
        90,
      );
    });

    test('超出 30–240 范围被忽略', () {
      expect(parsePdfMeta('BPM 300', knownTunings: knownTunings)?.bpm, isNull);
      expect(parsePdfMeta('BPM 10', knownTunings: knownTunings)?.bpm, isNull);
    });
  });

  group('空文字安全返回 null', () {
    test('空字符串', () {
      expect(parsePdfMeta('', knownTunings: knownTunings), isNull);
    });

    test('全空白', () {
      expect(parsePdfMeta('   \n\t  ', knownTunings: knownTunings), isNull);
    });

    test('扫描件提取到的空文本', () {
      expect(parsePdfMeta('\n', knownTunings: knownTunings), isNull);
    });

    test('有文字但什么都没识别到', () {
      expect(
        parsePdfMeta('美丽的旋律，献给最爱的人。', knownTunings: knownTunings),
        isNull,
      );
    });
  });

  test('模拟真实首页：调弦、变调夹、速度三项齐全', () {
    const page = '''
午后的风
改编自吉他独奏曲

Tuning: DADGAD
Capo 2
Tempo: 84

第 1 小节起为前奏，请注意低音的走向。
''';
    final m = parsePdfMeta(page, knownTunings: knownTunings);
    expect(m?.tuning, 'D2,A2,D3,G3,A3,D4');
    expect(m?.capo, 2);
    expect(m?.bpm, 84);
  });

  test('只识别到部分项时其余为 null，但整体不为 null', () {
    final m = parsePdfMeta('Capo 3', knownTunings: knownTunings);
    expect(m, isNotNull);
    expect(m?.tuning, isNull);
    expect(m?.capo, 3);
    expect(m?.bpm, isNull);
  });

  // —— 系统 OCR 的真实输出形状（2026-12-15 用曲库样本实测，脱敏）——
  // OCR 会把标点认成全角、把 "Capo=3fr" 吃成 "Capo=3f"、把 ♩ 符号认丢
  // 只留 "= 76" 整行；这些形状都要能识别，且不能误填。

  group('OCR 输出形状', () {
    test('六音串带调弦语境词 + Capo 等号写法', () {
      const page = 'Tuning （ 6 一 1 ） D A D F# B D Capo 3';
      final m = parsePdfMeta(page, knownTunings: knownTunings);
      expect(m?.tuning, 'D2,A2,D3,F#3,B3,D4', reason: 'DADF#BD 按音高还原八度');
      expect(m?.capo, 3);
    });

    test('全角冒号的 Standard / Capo=2f', () {
      const page = 'Tuning ： Standard\nCapo ： 2f';
      final m = parsePdfMeta(page, knownTunings: knownTunings);
      expect(m?.tuning, 'E2,A2,D3,G3,B3,E4');
      expect(m?.capo, 2);
    });

    test('Capo 等号（无空格）', () {
      expect(parsePdfMeta('capo=3f', knownTunings: knownTunings)?.capo, 3);
      expect(parsePdfMeta('Capo＝4', knownTunings: knownTunings)?.capo, 4);
    });

    test('OCR 拆字 / 全角句点分隔：Ca po=3f、Capo ． 2f', () {
      expect(parsePdfMeta('Ca po=3f', knownTunings: knownTunings)?.capo, 3);
      expect(parsePdfMeta('Capo ． 2f', knownTunings: knownTunings)?.capo, 2);
      expect(parsePdfMeta('C A P O = 4', knownTunings: knownTunings)?.capo, 4);
      // 不把普通英文词误当 capo。
      expect(parsePdfMeta('coupon 5', knownTunings: knownTunings), isNull);
    });

    test('♩ 符号被认丢：单独一行 "= 76" 当速度', () {
      const page = 'Tuning （ 6 一 1 ）\n= 76\nD A D F# B D Capo 3';
      final m = parsePdfMeta(page, knownTunings: knownTunings);
      expect(m?.bpm, 76);
      expect(m?.capo, 3);
    });

    test('"= N" 整行但 N 不是合理速度：不认', () {
      expect(parsePdfMeta('= 2', knownTunings: knownTunings)?.bpm, isNull);
      expect(parsePdfMeta('= 999', knownTunings: knownTunings)?.bpm, isNull);
    });

    test('谱面行内的等号不误当速度（行首不是 =）', () {
      expect(parsePdfMeta('16=4 3 2 1', knownTunings: knownTunings)?.bpm, isNull);
      expect(parsePdfMeta('x2=88', knownTunings: knownTunings)?.bpm, isNull);
    });

    test('OCR 残缺的六音串（只认到 5 个音）+ 拆散的 Capo：一项都不填', () {
      const page = 'Tuning = （ G D G A D ()a po = 2 ）';
      final m = parsePdfMeta(page, knownTunings: knownTunings);
      expect(m, isNull, reason: '认不全就不填，交用户手动补充');
    });

    test('"Standard tuning"（预设名在语境词前）', () {
      final m = parsePdfMeta('Standard tuning', knownTunings: knownTunings);
      expect(m?.tuning, 'E2,A2,D3,G3,B3,E4');
    });
  });

  group('防误填与健壮性（2026-12-15 走查 D4/D5/Q1/Q4/Q5）', () {
    test('正文词不当调弦：Standard notation / Open D chord', () {
      expect(
          parsePdfMeta('Standard notation for fingerstyle',
                  knownTunings: knownTunings)
              ?.tuning,
          isNull);
      expect(
          parsePdfMeta('Play this in Open D chord shape', knownTunings: knownTunings)
              ?.tuning,
          isNull);
      // 单独一行的预设名照常认（标题区标注）。
      expect(parsePdfMeta('Standard', knownTunings: knownTunings)?.tuning,
          'E2,A2,D3,G3,B3,E4');
      // 行内带短前缀照常认（"Guitar: Drop D"）。
      expect(
          parsePdfMeta('Guitar: Drop D', knownTunings: knownTunings)?.tuning,
          'D2,A2,D3,G3,B3,E4');
    });

    test('含八度的六音串不被折叠成同音高类的其他预设（D4）', () {
      // Nashville (High Strung) 与 Standard 音高类相同，高一个八度。
      final m = parsePdfMeta('Tuning (E3 A3 D4 G4 B4 E5)',
          knownTunings: knownTunings);
      expect(m?.tuning, 'E3,A3,D4,G4,B4,E5');
      final std = parsePdfMeta('Tuning (E2 A2 D3 G3 B3 E4)',
          knownTunings: knownTunings);
      expect(std?.tuning, 'E2,A2,D3,G3,B3,E4');
    });

    test('超长数字串不抛错（D5）', () {
      expect(parsePdfMeta('Capo ${'9' * 30}', knownTunings: knownTunings),
          isNull);
      expect(parsePdfMeta('BPM ${'9' * 30}', knownTunings: knownTunings),
          isNull);
    });

    test('速度范围写法不认，后面的真实速度仍认（Q4）', () {
      final m = parsePdfMeta('BPM 90-120\n♩=76', knownTunings: knownTunings);
      expect(m?.bpm, 76);
    });

    test('Capo 的括号 / 破折号分隔（Q5）', () {
      expect(parsePdfMeta('Capo (3)', knownTunings: knownTunings)?.capo, 3);
      expect(parsePdfMeta('Capo – 3', knownTunings: knownTunings)?.capo, 3);
    });

    test('预设名单字符 OCR 误差容错：S±andard（Ape in Snow 实测）', () {
      final m = parsePdfMeta('Tuning ： S±andard', knownTunings: knownTunings);
      expect(m?.tuning, 'E2,A2,D3,G3,B3,E4');
    });

    test('速度词旁的独立数字当速度：Freely 」 / 75（Ape in Snow 实测）', () {
      final m = parsePdfMeta('Freely 」\n75\n13\n17', knownTunings: knownTunings);
      expect(m?.bpm, 75);
      // 小节号（<30）不当速度。
      expect(parsePdfMeta('Freely\n13\n17', knownTunings: knownTunings)?.bpm,
          isNull);
      // 没有速度词：独立数字不当速度。
      expect(parsePdfMeta('75\n13', knownTunings: knownTunings)?.bpm, isNull);
    });

    test('五音补全：OCR 丢了调弦串首音，按唯一预设补全（Like A Star 实测）', () {
      // 页面写 Tuning：（CGDGAD）Capo=2，OCR 把 C 认丢只剩 G D G A D。
      final m = parsePdfMeta('Tuning ： （ G D G A D (Capo=2)',
          knownTunings: {...knownTunings, 'LSA': 'C2,G2,D3,G3,A3,D4'});
      expect(m?.tuning, 'C2,G2,D3,G3,A3,D4');
      expect(m?.capo, 2);

      // 预设库里没有这个调弦：5 个音不猜，留空。
      expect(parsePdfMeta('Tuning ： （ G D G A D', knownTunings: knownTunings),
          isNull);
    });
  });
}
