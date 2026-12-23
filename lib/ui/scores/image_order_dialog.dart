import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../theme.dart';

/// 图片排序对话框：按住行右侧的拖拽柄上下拖调整顺序（与 Windows 同一
/// 方案），点缩略图弹大图预览（左右切换）；返回确认后的顺序，取消返回 null。
class ImageOrderDialog extends StatefulWidget {
  const ImageOrderDialog({
    super.key,
    required this.files,
    this.title = '调整图片顺序',
    this.confirmLabel,
  });
  final List<File> files;
  final String title;
  final String? confirmLabel;

  @override
  State<ImageOrderDialog> createState() => _ImageOrderDialogState();
}

class _ImageOrderDialogState extends State<ImageOrderDialog> {
  late final List<File> _files = List.of(widget.files);

  /// 拖拽中的指针位置（全局；横向取按下时的值——竖向列表的替身本来就不
  /// 跟横向移动）；松手置空，[_lastPos] 留给落位动画用。
  final ValueNotifier<Offset?> _pointer = ValueNotifier<Offset?>(null);
  Offset _lastPos = Offset.zero;
  double _downX = 0;
  double _dragScale = 1.0;
  Offset _overlayOrigin = Offset.zero;

  @override
  void dispose() {
    _pointer.dispose();
    super.dispose();
  }

  void _onHandleDown(PointerDownEvent e) {
    final box = context.findRenderObject() as RenderBox?;
    _dragScale = box?.getTransformTo(null).getMaxScaleOnAxis() ?? 1.0;
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    _overlayOrigin = overlayBox?.localToGlobal(Offset.zero) ?? Offset.zero;
    _downX = e.position.dx;
    _lastPos = e.position;
    _pointer.value = e.position;
  }

  /// 拖拽替身的位置补偿。框架用"指针全局坐标 − 列表项本地坐标
  /// （globalToLocal 的结果）"定位替身，界面缩放（Transform.scale）下两者
  /// 单位不同，替身整体偏出 (1 − 1/缩放) × 指针位置（2026-12-23 真机截图：
  /// 整行右移约 120pt）。这里按同一公式反向平移回去；100% 时不动。
  /// 整块抬升的 Material 一起平移（只移内容会留下错位的底色 / 阴影）。
  /// 松手后框架把替身动画到落点，补偿量随同一曲线淡出，结束时正好归零。
  /// 自定义 proxyDecorator 会顶掉框架默认的 Material 抬升，这里自己补上
  /// （替身里的 ListTile 没有 Material 祖先会报错）。
  Widget _proxy(Widget child, int index, Animation<double> animation) {
    final lifted = AnimatedBuilder(
      animation: animation,
      builder: (_, c) => Material(
        elevation: 6 * Curves.easeInOut.transform(animation.value),
        child: c,
      ),
      child: child,
    );
    if (_dragScale == 1.0) return lifted;
    return ValueListenableBuilder<Offset?>(
      valueListenable: _pointer,
      builder: (_, pos, _) => AnimatedBuilder(
        animation: animation,
        builder: (_, c) {
          final p = pos ?? _lastPos;
          final k = (1 - 1 / _dragScale) *
              (pos != null ? 1.0 : Curves.easeOut.transform(animation.value));
          return Transform.translate(
            offset: Offset(-k * (_downX - _overlayOrigin.dx),
                -k * (p.dy - _overlayOrigin.dy)),
            child: c,
          );
        },
        child: lifted,
      ),
    );
  }

  Future<void> _preview(int index) => showDialog<void>(
        context: context,
        builder: (_) => ImagePreviewDialog(files: _files, initialIndex: index),
      );

  @override
  Widget build(BuildContext context) {
    // 命名注意：path 包 import 为 p，palette 不得占用同名局部变量。
    final pal = context.palette;
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 460,
        height: 440,
        child: ReorderableListView.builder(
          itemCount: _files.length,
          // 不用默认拖拽柄（桌面是整行可拖、触屏是长按整行，两端不一致）：
          // 行右侧放一枚显式拖拽柄，按住它上下拖，所有设备同一套。
          buildDefaultDragHandles: false,
          proxyDecorator: _proxy,
          // Flutter 3.47：onReorderItem 的 newIndex 已自动调整（无需
          // 手动 newIndex--，旧 onReorder 已弃用）。
          onReorderItem: (oldIndex, newIndex) {
            setState(() {
              final f = _files.removeAt(oldIndex);
              _files.insert(newIndex, f);
            });
          },
          itemBuilder: (ctx, i) {
            final f = _files[i];
            return ListTile(
              key: ValueKey(f.path),
              leading: SizedBox(
                width: 96, // 序号徽章 24 + 间距 6 + 缩略图 64
                child: Row(children: [
                  Container(
                      width: 24,
                      height: 24,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                          color: pal.panel,
                          shape: BoxShape.circle,
                          border: Border.all(color: pal.border)),
                      child: Text('${i + 1}',
                          style: TextStyle(
                              fontSize: 11,
                              color: pal.ink,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ]))),
                  const SizedBox(width: 6),
                  GestureDetector(
                    key: ValueKey('image-order-thumb-$i'),
                    // 点按预览大图。
                    onTap: () => _preview(i),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: Image.file(f,
                          width: 64,
                          height: 64,
                          fit: BoxFit.cover,
                          cacheWidth: 128,
                          errorBuilder: (_, _, _) => Icon(
                              Icons.broken_image_outlined,
                              size: 28,
                              color: pal.muted)),
                    ),
                  ),
                ]),
              ),
              title: Text(p.basename(f.path),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: pal.ink)),
              trailing: Listener(
                onPointerDown: _onHandleDown,
                onPointerMove: (e) {
                  _lastPos = e.position;
                  _pointer.value = Offset(_downX, e.position.dy);
                },
                onPointerUp: (_) => _pointer.value = null,
                onPointerCancel: (_) => _pointer.value = null,
                child: ReorderableDragStartListener(
                  key: ValueKey('image-order-handle-$i'),
                  index: i,
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: Icon(Icons.drag_indicator, color: pal.muted),
                  ),
                ),
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, null),
            child: const Text('取消')),
        FilledButton(
            onPressed: () => Navigator.pop(context, _files),
            child: Text(widget.confirmLabel ?? '以此顺序导入（${_files.length} 张）')),
      ],
    );
  }
}

/// 大图预览：左右切换上一张 / 下一张，右上角关闭（排序对话框与图片命名
/// 对话框共用）。
class ImagePreviewDialog extends StatefulWidget {
  const ImagePreviewDialog({super.key, required this.files, required this.initialIndex});
  final List<File> files;
  final int initialIndex;

  @override
  State<ImagePreviewDialog> createState() => _ImagePreviewDialogState();
}

class _ImagePreviewDialogState extends State<ImagePreviewDialog> {
  late int _index = widget.initialIndex;

  @override
  Widget build(BuildContext context) {
    final pal = context.palette;
    final files = widget.files;
    final f = files[_index];
    return Dialog(
      backgroundColor: pal.panel,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 900, maxHeight: 720),
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 6, 0),
            child: Row(children: [
              Expanded(
                child: Text(
                    '${_index + 1} / ${files.length}  ${p.basename(f.path)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: pal.ink)),
              ),
              IconButton(
                key: const Key('image-preview-close'),
                tooltip: '关闭',
                icon: Icon(Icons.close, color: pal.ink),
                onPressed: () => Navigator.pop(context),
              ),
            ]),
          ),
          Expanded(
            child: Row(children: [
              IconButton(
                key: const Key('image-preview-prev'),
                tooltip: '上一张',
                icon: Icon(Icons.chevron_left, color: pal.ink),
                onPressed:
                    _index > 0 ? () => setState(() => _index--) : null,
              ),
              Expanded(
                child: Image.file(f,
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => Icon(
                        Icons.broken_image_outlined, size: 72, color: pal.muted)),
              ),
              IconButton(
                key: const Key('image-preview-next'),
                tooltip: '下一张',
                icon: Icon(Icons.chevron_right, color: pal.ink),
                onPressed: _index < files.length - 1
                    ? () => setState(() => _index++)
                    : null,
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}
