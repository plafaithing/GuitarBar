# 木吉他打板 / 拍弦采样来源说明

本目录的三个音效采样均取自 freesound.org，且来源页面均明示许可为
**CC0 1.0（Creative Commons Zero，公有领域贡献）**。以下逐个记录。

处理日期：2026-12-14。处理工具：FFmpeg。

---

## perc_am_kick.ogg

- **这个声音是什么**：手掌按住琴弦后用手掌根部敲击吉他面板，得到类似
  底鼓（bass drum）的低沉闷响。作者页面描述原文：
  "I muted the strings of the guitar and hit the body to get a mute
  bass drum type of sound."
- **来源网站**：freesound.org
- **来源页面**：https://freesound.org/people/afleetingspeck/sounds/246286/
- **原始文件名**：`246286__afleetingspeck__mute-guitar-bass-kick-hit-percussion.wav`
- **作者**：afleetingspeck
- **页面上的许可声明**：许可名 "**Creative Commons 0**"，许可链接
  http://creativecommons.org/publicdomain/zero/1.0/ ，页面并注明：
  "You can copy, modify, distribute and perform the sound, even for
  commercial purposes, all without the need of asking permission to
  the author."
- **下载日期**：2026-12-14
- **做过的处理**：原录音 0.606s 即一次敲击的完整衰减；取 0–0.60s 裁剪
  （尾部 55ms 淡出、头部 4ms 淡入防爆音）；峰值归一到约 -1 dBFS；重采样
  44100 Hz 单声道；FFmpeg libvorbis `-q:a 3` 编码 OGG Vorbis。
  成品 0.60s / 7.8 KB。

## perc_pm_tap.ogg

- **这个声音是什么**：吉他面板打击乐中的"军鼓"式一击——拍在琴弦上的
  清脆拍击声。作者对该声音的页面描述原文为 "Percussion on guitar
  body"，原文件名为 SnareNaturalGtrLoud1_2（自然吉他"军鼓"）。
- **来源网站**：freesound.org
- **来源页面**：https://freesound.org/people/ukkva/sounds/113621/
- **原始文件名**：`113621__ukkva__snarenaturalgtrloud1_2.wav`
- **作者**：ukkva
- **页面上的许可声明**：许可名 "**Creative Commons 0**"，许可链接
  http://creativecommons.org/publicdomain/zero/1.0/ ，页面并注明：
  "You can copy, modify, distribute and perform the sound, even for
  commercial purposes, all without the need of asking permission to
  the author."
- **下载日期**：2026-12-14
- **做过的处理**：原录音 0.203s，取 0–0.20s 裁剪（完整自然衰减；尾部
  50ms 淡出、头部 4ms 淡入防爆音）；峰值归一到约 -1 dBFS；重采样
  44100 Hz 单声道；FFmpeg libvorbis `-q:a 2` 编码 OGG Vorbis。
  成品 0.20s / 4.9 KB。

## perc_dead_slap.ogg

- **这个声音是什么**：拇指拍弦的短促闷音"嚓"声（dead note / muted
  slap）。取自作者用自家旧尼龙弦吉他录制的拇指拍弦整包录音（14.9s 内
  连续十余次拍击），页面描述原文："I have been looking for this on the
  internet but can't find one that I was looking for and one that is
  free, so I recorded my own using my father's old nylon guitar." 本
  文件从该包中截取单独一击。
- **来源网站**：freesound.org
- **来源页面**：https://freesound.org/people/Sayaka04/sounds/813044/
- **原始文件名**：`813044__sayaka04__guitar-thumb-slap-pack-snare.wav`
- **作者**：Sayaka04
- **页面上的许可声明**：许可名 "**Creative Commons 0**"，许可链接
  http://creativecommons.org/publicdomain/zero/1.0/ ，页面并注明：
  "You can copy, modify, distribute and perform the sound, even for
  commercial purposes, all without the need of asking permission to
  the author."
- **下载日期**：2026-12-14
- **做过的处理**：从包内录音截取单独一次拍击（原包 5.370–5.620s 段，
  约 0.25s，含衰减尾巴）；尾部 60ms 淡出、头部 4ms 淡入防爆音；峰值
  归一到约 -1 dBFS；重采样 44100 Hz 单声道；FFmpeg libvorbis
  `-q:a 2` 编码 OGG Vorbis。成品 0.25s / 5.3 KB。

---

## 总说明

以上三个采样在 freesound.org 的来源页面上均标注为 **CC0 1.0**
（Creative Commons Zero，公有领域贡献，许可文本见
https://creativecommons.org/publicdomain/zero/1.0/ ）。CC0 意味着作者
已将作品贡献到公有领域，任何人可复制、修改、分发、演绎及商用，无需征得
作者同意。因此这些采样可以随本项目的 MIT 许可一并分发，无需附加额外
条款（此处保留出处信息仅为溯源与致谢，非许可要求）。

备注：三个来源的原始文件需登录 freesound 账号才能下载，实际下载的
是 freesound 对同一声音生成的公开试听版本（HQ 预览，MP3 格式，内容与
原文件相同），随后按上文说明加工。已核对三个页面均无"禁止再分发"等
附加条件，许可仅为 CC0 1.0。
