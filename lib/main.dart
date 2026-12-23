import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import 'core/watchdog.dart';
import 'data/database.dart';
import 'state/practice_timer.dart';
import 'state/shortcut_settings.dart';
import 'state/theme_settings.dart';
import 'state/tuning_jump.dart';
import 'state/tuning_state.dart';
import 'ui/root.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 桌面专属：心跳守护（关闭卡死兜底）+ window_manager 窗口初始化。
  // iOS/iPadOS 上不调用（kernel32 终止进程仅 Windows 可用；移动端无
  // 桌面窗口概念，生命周期由 root.dart 的 AppLifecycle 监听接管）。
  final isDesktop =
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  if (isDesktop) {
    // 心跳守护（2026-11-04 关闭卡死兜底）：主线程 event loop 一旦被播放
    // 引擎等同步调用卡死，守护 isolate 6.5s 后自动 exit(0)——窗口关闭
    // 回调排不上队也有最后一道防线。必须在最早期启动。
    Watchdog.start();
  }
  // pdfrx 引擎初始化（导入流程在无 pdfrx 组件参与时直接调引擎 API，
  // 需先初始化）。**后台进行、不 await**（2026-11-30 用户实测启动
  // 12-17s 窗口才出现）：它排在 windowManager.show() 之前，引擎 init
  //（含 pdfium 库加载/字模映射）的耗时被用户完整等待。内部
  // _initSync.synchronized + 双重检查幂等、每个 openFile 入口都会先
  // await pdfrxFlutterInitialize 补齐——并发安全，挪后台零行为差异。
  unawaited(pdfrxFlutterInitialize());
  if (isDesktop) {
    await windowManager.ensureInitialized();
    // 窗口比例（2026-11-23 用户定案改**横向**）：Windows 横屏设计比例
    // ——1150×780（竖屏比例弃用）；最小 900×620；打开居中。
    const options = WindowOptions(
      size: Size(920, 820), // 920 > 侧栏断点 900：避开 5px 边界（2026-11-23 用户定）
      minimumSize: Size(900, 620),
      center: true,
      title: 'GuitarBar',
    );
    await windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.show();
      await windowManager.focus();
    });
    // 拦截 X 关闭：由 root.dart 的 onWindowClose 优雅停机后再 destroy。
    await windowManager.setPreventClose(true);
  }
  final db = AppDatabase(openConnection());
  PracticeTimer.init(db);
  runApp(MultiProvider(providers: [
    Provider<AppDatabase>.value(value: db),
    ChangeNotifierProvider(create: (_) => TuningState(db)..load()),
    // 调弦直达会话（曲谱 ↔ 调音器跨页状态）。
    ChangeNotifierProvider(create: (_) => TuningJump()),
    ChangeNotifierProvider(create: (_) => ThemeSettingsState(db)..load()),
    ChangeNotifierProvider(create: (_) => ShortcutSettings(db)..load()),
    ChangeNotifierProvider<PracticeTimer>.value(value: PracticeTimer.I),
  ], child: const GuitarBarApp()));
}

/// 界面缩放的应用框架（MaterialApp.builder）：按 [scale] 把内容逻辑尺寸
/// 缩为 屏幕 ÷ scale，布局后整体放大回屏幕大小；100% 时原样返回。
///
/// 根视图给的是紧约束，SizedBox 直接被撑回真实尺寸再放大就会越界、把
/// 底栏裁出屏幕——必须先用 Align 放松约束。安全区 / 键盘也按 ÷scale 折算，
/// 乘回屏幕后与真实像素等大。
Widget applyUiScale(BuildContext context, Widget? child, double scale) {
  if (scale == 1.0 || child == null) {
    return child ?? const SizedBox.shrink();
  }
  final mq = MediaQuery.of(context);
  return LayoutBuilder(builder: (_, box) {
    final w = box.maxWidth / scale;
    final h = box.maxHeight / scale;
    final data = mq.copyWith(
      size: Size(w, h),
      padding: mq.padding / scale,
      viewPadding: mq.viewPadding / scale,
      viewInsets: mq.viewInsets / scale,
    );
    return ClipRect(
      child: Align(
        alignment: Alignment.topLeft,
        child: Transform.scale(
          scale: scale,
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: w,
            height: h,
            child: MediaQuery(data: data, child: child),
          ),
        ),
      ),
    );
  });
}

class GuitarBarApp extends StatelessWidget {
  const GuitarBarApp({super.key});

  @override
  Widget build(BuildContext context) => Consumer<ThemeSettingsState>(
        builder: (_, theme, _) => MaterialApp(
              title: 'GuitarBar',
              theme: GuitarBarTheme.light(),
              darkTheme: GuitarBarTheme.dark(),
              // 主题模式由 ThemeSettingsState 持久化驱动（个人中心三选）。
              themeMode: theme.mode,
              debugShowCheckedModeBanner: false,
              // 界面缩放：整体 Transform 放大 + 反向 SizedBox（逻辑宽高 =
              // 实际 ÷ 缩放），内容区等效变窄、字与控件一起变大，命中测试
              // 由 Transform 逆变换自动对齐。
              builder: (context, child) =>
                  applyUiScale(context, child, theme.uiScale),
              home: const RootPage(),
            ),
      );
}
