import 'dart:async' show unawaited;
import 'dart:io' show Directory, File, FileMode, Platform;
import 'dart:isolate' show Isolate;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import '../core/hard_exit.dart';
import '../core/watchdog.dart';
import '../audio/guitar_audition.dart';
import '../audio/mic_pitch_stream.dart';
import '../data/database.dart';
import '../state/practice_timer.dart';
import '../state/tuning_jump.dart';
import '../state/tuning_state.dart';
import 'gbar_background.dart';
import 'profile/profile_page.dart';
import 'theme.dart';
import 'tip_bar.dart';
import 'top_bar_scroll.dart';
import 'toolbox/toolbox_page.dart';
import 'tuner/tuner_page.dart';

class RootPage extends StatefulWidget {
  const RootPage({super.key});

  @override
  State<RootPage> createState() => _RootPageState();
}

class _RootPageState extends State<RootPage>
    with WindowListener, WidgetsBindingObserver {
  int _tab = 0;
  // 侧栏收起状态持久化到 settings 表（key: sidebarCollapsed，'1'/'0'）。
  bool _collapsed = false;
  static const _titles = ['调音器', '工具箱', '个人中心'];
  // 导航字形对：未选轮廓 / 选中填充。
  static const _icons = [
    Icons.music_note_outlined,
    Icons.home_repair_service_outlined,
    Icons.person_outline,
  ];
  static const _activeIcons = [
    Icons.music_note,
    Icons.home_repair_service,
    Icons.person,
  ];
  // 切页淡入：动效只做反馈（app 屏规则 150-200ms）。
  static const Duration _fadeDuration = Duration(milliseconds: 150);

  late final TuningJump _jump;

  /// 三个页签各自的定位键：点顶栏回顶部时只遍历当前页签的滚动视图。
  final List<GlobalKey> _tabKeys = [GlobalKey(), GlobalKey(), GlobalKey()];

  /// 点顶栏（非按钮处）回到当前页签顶部（iOS 点状态栏回顶的同款能力）。
  void _scrollActiveTabToTop() => scrollSubtreeToTop(_tabKeys[_tab].currentContext);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 桌面窗口事件监听仅桌面端注册（iOS/iPadOS 没有 window_manager 窗口）。
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      windowManager.addListener(this);
    }
    _loadCollapsed();
    // 调弦直达：曲谱详情页发起会话（它会 pop 回主界面）→ 切到调音器页签。
    // 详情页 pop 与切页签之间隔一帧（pop 动画进行中页签先变会闪）。
    _jump = context.read<TuningJump>();
    _jump.addListener(_onJumpChanged);
  }

  /// 移动端切后台 / 锁屏 / 被系统回收：打卡落库（自动保存不丢时长）并
  /// 释放调音器麦克风（避免后台占用）。桌面端窗口最小化/失焦不会触发
  /// 这些状态，Windows 行为不变。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.paused &&
        state != AppLifecycleState.hidden &&
        state != AppLifecycleState.detached) {
      return;
    }
    unawaited(PracticeTimer.I.stop(note: PracticeTimer.autoSaveNote)
        .catchError((Object _) {}));
    unawaited(MicPitchStream.I.stop().catchError((Object _) {}));
    GuitarAudition.I.stopAll(); // 试听的余音与待播音一并停掉
    GuitarAudition.I.invalidatePrepare('background'); // 回来后重新确认播放会话
  }

  void _onJumpChanged() {
    if (!_jump.active || _tab == 0) return;
    // 等详情页的 pop 动画先走起来再切页签（否则 pop 进行中底下页签已变
    // 会闪）。用 endOfFrame 而非 addPostFrameCallback：后者只在"恰好有
    // 帧被调度"时才执行，前者保证会等到下一帧。
    unawaited(WidgetsBinding.instance.endOfFrame.then((_) {
      if (mounted) setState(() => _tab = 0);
    }));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _jump.removeListener(_onJumpChanged);
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  /// 窗口关闭拦截（main 里 setPreventClose(true)）：1s 内强制关闭
  /// （2026-11-01 走查定案）。
  ///
  /// 时序：hide() 瞬间视觉关闭 → 打卡落库（唯一数据关键步，800ms 守卫）
  /// → exit(0) 强杀进程。此前 destroy() 方案窗口虽销毁但进程退出被
  /// native 线程（soloud 音频/录音）优雅收尾拖 5-10s——exit(0) 不等
  /// VM/native 收尾；打卡已完成（drift WAL 崩溃安全），mic/引擎资源
  /// 由 OS 回收，无数据风险。
  /// 关闭诊断日志（2026-11-04 用户实测：播放时/播放后关闭偶发卡死需
  /// 手动杀进程）。追加到 exe 旁 data\close-log.txt；写失败静默（日志
  /// 永不影响关闭本身）。
  void _closeLog(String msg) {
    try {
      final dir = Directory(p.join(
          File(Platform.resolvedExecutable).parent.path, 'data'));
      File(p.join(dir.path, 'close-log.txt')).writeAsStringSync(
          '${DateTime.now().toIso8601String()} $msg\n',
          mode: FileMode.append);
    } catch (_) {}
  }

  @override
  void onWindowClose() async {
    _closeLog('close: begin');
    Watchdog.armExit(); // 武装关闭守护：2s 内进程必须消失，否则补刀强杀
    unawaited(windowManager.hide()); // 即时视觉关闭（ms 级）
    _closeLog('close: hidden');
    // 独立 isolate 保险丝（2026-11-04 实锤升级）：主 isolate 的 event
    // loop 若被播放引擎的同步调用卡死，挂在其上的 Timer 一样不触发——
    // spawn 的 isolate 独立计时，无论主线程死活 1.5s 后 exit(0) 杀整个
    // 进程（dart:io exit 是进程级终止）。正常路径 stop 完成先行 exit，
    // 本 isolate 随进程消亡。
    unawaited(Isolate.spawn((_) async {
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      hardExit(); // exit(0) 会挂在 native 终止序列（见 hard_exit.dart），必须强杀
    }, null));
    try {
      await PracticeTimer.I.stop(note: PracticeTimer.autoSaveNote)
          .timeout(const Duration(milliseconds: 800));
      _closeLog('close: practice-timer saved');
    } catch (_) {
      _closeLog('close: practice-timer failed/timeout');
    }
    _closeLog('close: hard-exiting');
    hardExit();
  }

  Future<void> _loadCollapsed() async {
    final db = context.read<AppDatabase>();
    final row = await (db.select(db.settings)
            ..where((t) => t.key.equals('sidebarCollapsed')))
        .getSingleOrNull();
    if (mounted && row != null) setState(() => _collapsed = row.value == '1');
  }

  Future<void> _toggleCollapsed() async {
    setState(() => _collapsed = !_collapsed);
    final db = context.read<AppDatabase>();
    await db.into(db.settings).insertOnConflictUpdate(SettingsCompanion.insert(
        key: 'sidebarCollapsed', value: _collapsed ? '1' : '0'));
  }

  /// 页签切换的唯一入口（侧栏与底栏共用，2026-12-01 收口）。
  ///
  /// 离开调音器页签时结束「调弦直达」会话并清掉未保存的暂存——"只有
  /// 真正点保存才算保存"。曲谱直达（跳到调音器）不经过这里：那是从
  /// 别的页签**进入**调音器，不触发清理。
  void _selectTab(int i) {
    // 页签常驻保活（不会 dispose），离页停声只能显式调：切页签即停掉
    // 全部试听的余音与待播音。
    if (i != _tab) GuitarAudition.I.stopAll();
    if (_tab == 0 && i != 0 && _jump.active) {
      unawaited(_leaveJumpTuner());
    }
    setState(() => _tab = i);
  }

  /// 离开调音器页签的清理进行中：防快速连切导致两次清理并发。
  bool _leavingJump = false;

  /// 离开调音器页签：先清未保存的暂存，成功后再结束会话。清理失败时会话
  /// 保留（回到调音器页仍有保存/返回入口可重试），不会出现"会话已结束、
  /// 暂存却还留在库里"的不一致。
  Future<void> _leaveJumpTuner() async {
    if (_leavingJump) return;
    _leavingJump = true;
    try {
      final tuning = context.read<TuningState>();
      try {
        await tuning.clearStaging();
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(tipBar(
              const Text('未保存的调弦清理失败，请回到调音器重试'),
              behavior: SnackBarBehavior.floating));
        }
        return;
      }
      _jump.end();
    } finally {
      _leavingJump = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final wide = c.maxWidth >= 900;
      // 三页常驻保活（等价 IndexedStack）：非当前页 IgnorePointer + 透明，
      // 切页时新页 150ms 淡入；宽窄两种模式共用这一份 body。
      final body = Stack(children: [
        for (var i = 0; i < _titles.length; i++)
          Positioned.fill(
            key: _tabKeys[i],
            child: IgnorePointer(
              ignoring: i != _tab,
              child: AnimatedOpacity(
                opacity: i == _tab ? 1.0 : 0.0,
                duration: _fadeDuration,
                child: i == 0
                    ? TunerPage(active: _tab == 0)
                    : i == 2
                        ? const ProfilePage()
                        : const ToolboxPage(),
              ),
            ),
          ),
      ]);
      if (wide) {
        // 宽屏：侧栏放在页面框架外面，底部的提示条只出现在右侧内容区，
        // 不会横过来盖住侧栏底部的练习计时卡。光晕背景在最外层，侧栏和
        // 内容区共用同一张背景。
        return GbarBackground(
          child: Row(children: [
            // 侧栏不在 Scaffold 里，自己包一层 Material：主题的默认文字样式
            // 由 Material 提供，少了它侧栏里的文字会退回系统默认字体。
            Material(
              type: MaterialType.transparency,
              child: _SideNav(
                titles: _titles,
                icons: _icons,
                activeIcons: _activeIcons,
                activeIndex: _tab,
                collapsed: _collapsed,
                onSelect: _selectTab,
                onToggleCollapse: _toggleCollapsed,
              ),
            ),
            Expanded(
              // 三个页签常驻保活，宽窄两种模式共用这一份 body。
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: body,
              ),
            ),
          ]),
        );
      }
      return GbarBackground(
        // 光晕包在 Scaffold 外层：窄屏的顶栏、底栏与内容区贯通，不再被
        // 截断成实色带。
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: TappableAppBar(
            onTap: _scrollActiveTabToTop,
            child: AppBar(
              title: Text(_titles[_tab]),
              // 顶栏的练习计时按钮：窄屏（有顶栏）下任何页签都能一键开始 /
              // 停止；宽屏没有顶栏，计时在侧栏底部的计时卡上。
              actions: const [_AppBarTimerButton()],
            ),
          ),
          body: body,
          bottomNavigationBar: Container(
            // 与宽屏侧栏同款分隔语言：顶部 1px 发丝线。
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: context.palette.border)),
            ),
            child: NavigationBar(
              selectedIndex: _tab,
              onDestinationSelected: _selectTab,
              destinations: [
                for (var i = 0; i < _titles.length; i++)
                  NavigationDestination(
                    icon: Icon(_icons[i]),
                    // 选中态与侧栏同款的琥珀药丸描边（主题的指示器只画
                    // 底色，画不了边框）；轮廓字形换成填充字形。
                    selectedIcon: _PillBorder(child: Icon(_activeIcons[i])),
                    label: _titles[i],
                  ),
              ],
            ),
          ),
        ),
      );
    });
  }
}

/// 底栏选中项的药丸描边：与主题画的琥珀底（64×32、圆角 10）重合，补上
/// 1px 边线，和宽屏侧栏的选中药丸同款。
class _PillBorder extends StatelessWidget {
  const _PillBorder({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final dataHue = context.palette.dataHue;
    return Container(
      width: 64,
      height: 32,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: dataHue.withValues(alpha: 0.28)),
      ),
      child: Center(child: child),
    );
  }
}

/// 窄屏顶栏的练习计时按钮（宽屏侧栏底部有同款的计时卡）：没计时的时候
/// 是"开始练习"，计时中是"停止 + 已练时长"，任何页签都能一键启停。
class _AppBarTimerButton extends StatelessWidget {
  const _AppBarTimerButton();

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    // 窗口很窄时缩短文字，不把左边的页签标题挤出去。
    final compact = MediaQuery.sizeOf(context).width < 400;
    return Consumer<PracticeTimer>(builder: (_, t, _) {
      final mmss =
          '${t.elapsedSeconds ~/ 60}:${(t.elapsedSeconds % 60).toString().padLeft(2, '0')}';
      return Padding(
        padding: const EdgeInsets.only(right: 8),
        child: TextButton.icon(
          key: const Key('appbar-timer'),
          onPressed: () => unawaited(
              t.running ? stopPracticeWithTip(context, t) : t.start()),
          style: TextButton.styleFrom(
            minimumSize: const Size(0, 34),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            // 计时中：琥珀微光底，和选中态的导航药丸同一种语言。
            backgroundColor:
                t.running ? p.dataHue.withValues(alpha: 0.12) : null,
            side: t.running
                ? BorderSide(color: p.dataHue.withValues(alpha: 0.36))
                : BorderSide.none,
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10)),
          ),
          icon: Icon(t.running ? Icons.stop : Icons.play_arrow,
              size: 18, color: t.running ? p.dataHue : p.ink),
          label: Text(t.running ? mmss : (compact ? '练习' : '开始练习'),
              style: TextStyle(
                  fontSize: 14,
                  color: p.ink,
                  fontFeatures: const [FontFeature.tabularFigures()])),
        ),
      );
    });
  }
}

/// 宽屏左侧导航（Open 平面）：展开 205px / 收起 56px 图标栏，右缘 1px 发丝线；
/// 导航块在剩余空间垂直居中，底部是练习计时卡。
class _SideNav extends StatelessWidget {
  const _SideNav({
    required this.titles,
    required this.icons,
    required this.activeIcons,
    required this.activeIndex,
    required this.collapsed,
    required this.onSelect,
    required this.onToggleCollapse,
  });

  final List<String> titles;
  final List<IconData> icons;
  final List<IconData> activeIcons;
  final int activeIndex;
  final bool collapsed;
  final ValueChanged<int> onSelect;
  final VoidCallback onToggleCollapse;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: collapsed ? 56 : 205,
      decoration: BoxDecoration(
        border: Border(right: BorderSide(color: context.palette.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          collapsed ? _collapsedHeader(context) : _expandedHeader(context),
          Expanded(
            child: Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                for (var i = 0; i < titles.length; i++)
                  _NavItem(
                    title: titles[i],
                    icon: icons[i],
                    activeIcon: activeIcons[i],
                    selected: i == activeIndex,
                    collapsed: collapsed,
                    onTap: () => onSelect(i),
                  ),
              ]),
            ),
          ),
          // 底部练习计时卡：任意页面都能一键开始 / 停止练习计时。
          Padding(
            padding: EdgeInsets.fromLTRB(collapsed ? 8 : 12, 0, collapsed ? 8 : 12, 16),
            child: _TimerCard(collapsed: collapsed),
          ),
        ],
      ),
    );
  }

  Widget _expandedHeader(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 20, top: 24, right: 8, bottom: 12),
      child: Row(children: [
        const _PickMark(),
        const SizedBox(width: 8),
        // 标题占满图标钮之外的空间：窗口很窄或字体偏宽时省略，不溢出。
        Expanded(
          child: Text(
            'GuitarBar',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: context.palette.ink),
          ),
        ),
        IconButton(
          tooltip: '收起侧栏',
          onPressed: onToggleCollapse,
          icon: const Icon(Icons.keyboard_double_arrow_left),
          color: context.palette.muted,
        ),
      ]),
    );
  }

  Widget _collapsedHeader(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 12),
      child: Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const _PickMark(),
          IconButton(
            tooltip: '展开侧栏',
            onPressed: onToggleCollapse,
            icon: const Icon(Icons.keyboard_double_arrow_right),
            color: context.palette.muted,
          ),
        ]),
      ),
    );
  }
}

/// 侧栏底部的练习计时卡：展开态是一行按钮（没计时 = 开始练习，计时中 =
/// 停止 + 已练时长）；收起态只剩图标按钮，时长放在悬停提示里。
class _TimerCard extends StatelessWidget {
  const _TimerCard({required this.collapsed});

  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    return Consumer<PracticeTimer>(builder: (_, t, _) {
      final mmss = '${t.elapsedSeconds ~/ 60}:${(t.elapsedSeconds % 60).toString().padLeft(2, '0')}';
      final label = t.running ? '停止 $mmss' : '开始练习';
      // 停止时不足 30 秒的提示与顶栏按钮、个人中心共用同一个函数：只在
      // 这里提示一次。
      void onPressed() => unawaited(
          t.running ? stopPracticeWithTip(context, t) : t.start());
      if (collapsed) {
        return IconButton(
          tooltip: label,
          onPressed: onPressed,
          icon: Icon(t.running ? Icons.stop_circle_outlined : Icons.play_circle_outline),
        );
      }
      return SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          key: const Key('side-nav-timer'),
          onPressed: onPressed,
          icon: Icon(t.running ? Icons.stop : Icons.play_arrow, size: 18),
          label: Text(label,
              style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
        ),
      );
    });
  }
}

/// 导航行：36px 高、38px 节距；选中项琥珀微光药丸（圆角 10，与底栏选中
/// 指示器同款），未选中项无底色坐在地色上。展开态图标 20 + 标签 18/400，
/// 收起态 36×36 药丸仅 20px 图标（Tooltip 供悬停提示、Semantics 保留名称）；
/// 选中另加填充字形与标签提亮，图标色恒为 muted（形状变化不加色彩信号）。
class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.title,
    required this.icon,
    required this.activeIcon,
    required this.selected,
    required this.collapsed,
    required this.onTap,
  });

  final String title;
  final IconData icon;
  final IconData activeIcon;
  final bool selected;
  final bool collapsed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final labelColor = selected ? p.ink : p.muted;
    final glyph = selected ? activeIcon : icon;
    Widget child = Container(
      // v2 选中态：dataHue 微光药丸（透明底 + 光晕装饰语言），替代原灰药丸。
      decoration: BoxDecoration(
        color: selected ? p.dataHue.withValues(alpha: 0.12) : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        border: selected
            ? Border.all(color: p.dataHue.withValues(alpha: 0.28))
            : null,
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: Semantics(
          label: collapsed ? title : null,
          selected: selected,
          button: true,
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: onTap,
            child: SizedBox(
              height: 36,
              child: collapsed
                  ? Center(child: Icon(glyph, size: 20, color: labelColor))
                  : Row(children: [
                      const SizedBox(width: 8),
                      Icon(glyph, size: 20, color: labelColor),
                      const SizedBox(width: 10),
                      Text(
                        title,
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.w400, color: labelColor),
                      ),
                    ]),
            ),
          ),
        ),
      ),
    );
    if (collapsed) {
      child = Tooltip(message: title, child: child);
    }
    return Padding(
      // 收起态内缩 10 → 36×36 药丸；展开态内缩 12。
      padding: EdgeInsets.symmetric(horizontal: collapsed ? 10.0 : 12.0, vertical: 1),
      child: child,
    );
  }
}

/// 品牌标记：拨片剪影（宽顶、底尖，微收腰）。
class _PickMark extends StatelessWidget {
  const _PickMark();

  @override
  Widget build(BuildContext context) => CustomPaint(
      size: const Size(20, 20),
      painter: _PickPainter(ink: context.palette.ink));
}

class _PickPainter extends CustomPainter {
  const _PickPainter({required this.ink});

  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final path = Path()
      ..moveTo(w * 0.50, h * 0.96) // 底部尖端
      ..cubicTo(w * 0.18, h * 0.66, 0, h * 0.46, 0, h * 0.28) // 左侧收腰
      ..cubicTo(0, h * 0.08, w * 0.20, 0, w * 0.50, 0) // 左上圆角
      ..cubicTo(w * 0.80, 0, w, h * 0.08, w, h * 0.28) // 右上圆角
      ..cubicTo(w, h * 0.46, w * 0.82, h * 0.66, w * 0.50, h * 0.96) // 右侧收腰
      ..close();
    canvas.drawPath(path, Paint()..color = ink);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
