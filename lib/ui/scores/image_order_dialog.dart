import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../theme.dart';

/// 图片/页面排序对话框：ReorderableListView 拖拽调整顺序，缩略图可点开
/// 大图预览（左右切换）；返回确认后的顺序，取消返回 null。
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

  Future<void> _preview(int index) => showDialog<void>(
        context: context,
        builder: (_) => _ImagePreviewDialog(files: _files, initialIndex: index),
      );

  void _move(int from, int to) {
    setState(() {
      final f = _files.removeAt(from);
      _files.insert(to, f);
    });
  }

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
                    onTap: () => _preview(i),
                    onLongPress: () => _preview(i),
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
              // 触屏上长按拖拽容易被缩略图的预览手势抢走，给显式的调序按钮。
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                    key: ValueKey('image-order-up-$i'),
                    tooltip: '上移',
                    icon: Icon(Icons.keyboard_arrow_up, color: pal.ink),
                    onPressed: i > 0 ? () => _move(i, i - 1) : null),
                IconButton(
                    key: ValueKey('image-order-down-$i'),
                    tooltip: '下移',
                    icon: Icon(Icons.keyboard_arrow_down, color: pal.ink),
                    onPressed:
                        i < _files.length - 1 ? () => _move(i, i + 1) : null),
                // 桌面端默认拖拽柄叠在条目右端（宽 24、距边 8），让出位置
                // 免得盖住「下移」的命中区。
                const SizedBox(width: 16),
              ]),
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

/// 排序对话框内的大图预览：左右切换上一张 / 下一张，右上角关闭。
class _ImagePreviewDialog extends StatefulWidget {
  const _ImagePreviewDialog({required this.files, required this.initialIndex});
  final List<File> files;
  final int initialIndex;

  @override
  State<_ImagePreviewDialog> createState() => _ImagePreviewDialogState();
}

class _ImagePreviewDialogState extends State<_ImagePreviewDialog> {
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
