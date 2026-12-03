import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';

import '../controller.dart';
import '../widgets/common.dart';

enum _LogTab { logs, licenses }

/// Logs and open-source notices, fetched from the host on demand.
class LogsPage extends StatefulWidget {
  const LogsPage({
    super.key,
    required this.controller,
    required this.layout,
  });

  final HostUiController controller;
  final FlLayout layout;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  var _tab = _LogTab.logs;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureLoaded());
  }

  @override
  void didUpdateWidget(covariant LogsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _ensureLoaded();
    }
  }

  void _ensureLoaded() {
    if (!mounted) return;
    final controller = widget.controller;
    if (controller.link != HostLinkState.online) return;
    if (_tab == _LogTab.logs && controller.logs == null) {
      unawaited(controller.requestLogs());
    }
    if (_tab == _LogTab.licenses && controller.licenses == null) {
      unawaited(controller.requestLicenses());
    }
  }

  void _refresh() {
    final controller = widget.controller;
    if (_tab == _LogTab.logs) {
      unawaited(controller.requestLogs());
    } else {
      unawaited(controller.requestLicenses());
    }
  }

  void _select(_LogTab tab) {
    if (tab == _tab) return;
    setState(() => _tab = tab);
    _ensureLoaded();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final palette = FlPalette.of(context);
    final showingLogs = _tab == _LogTab.logs;
    final text = showingLogs ? controller.logs : controller.licenses;
    return Padding(
      padding: widget.layout.pagePadding,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FlEntrance(
                index: 0,
                child: HostPageHeader(
                  title: '日志与开源许可',
                  subtitle: '诊断问题时请先复制运行日志；开源声明位于第二个标签页。',
                  trailing: [
                    Tooltip(
                      message: showingLogs ? '刷新运行日志' : '刷新开源许可',
                      child: IconButton(
                        key: const ValueKey<String>('refresh-logs'),
                        onPressed: _refresh,
                        icon: const Icon(Icons.refresh_rounded),
                      ),
                    ),
                    if (text != null)
                      HostCopyButton(
                        text: text,
                        tooltip: showingLogs ? '复制全部日志' : '复制开源许可',
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  SegmentedButton<_LogTab>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment<_LogTab>(
                        value: _LogTab.logs,
                        icon: Icon(Icons.article_outlined),
                        label: Text('运行日志'),
                      ),
                      ButtonSegment<_LogTab>(
                        value: _LogTab.licenses,
                        icon: Icon(Icons.gavel_rounded),
                        label: Text('开源许可'),
                      ),
                    ],
                    selected: <_LogTab>{_tab},
                    onSelectionChanged: (selection) => _select(selection.first),
                  ),
                  const Spacer(),
                  if (showingLogs && controller.logsTruncated)
                    const FlChip(
                      label: '仅显示最近 256 KiB',
                      icon: Icons.content_cut_rounded,
                      pink: true,
                    ),
                ],
              ),
              const SizedBox(height: 14),
              Expanded(
                child: FlEntrance(
                  index: 1,
                  child: text == null
                      ? FlEmptyState(
                          icon: showingLogs
                              ? Icons.article_outlined
                              : Icons.gavel_rounded,
                          title: showingLogs ? '正在读取运行日志…' : '正在读取开源许可…',
                          message: '内容由主机从安装目录读取。',
                          busy: true,
                        )
                      : _TextPanel(
                          text: text,
                          emptyMessage:
                              showingLogs ? '暂无日志内容。' : '暂无开源许可信息。',
                          color: palette.ink,
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TextPanel extends StatelessWidget {
  const _TextPanel({
    required this.text,
    required this.emptyMessage,
    required this.color,
  });

  final String text;
  final String emptyMessage;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return FlCard(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: text.isEmpty
            ? Center(
                child: Text(
                  emptyMessage,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: palette.muted),
                ),
              )
            : Scrollbar(
                child: SingleChildScrollView(
                  primary: false,
                  child: SelectableText(
                    text,
                    style: TextStyle(
                      fontFamily: 'Consolas',
                      fontSize: 12,
                      height: 1.55,
                      color: color,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
