import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';

import '../controller.dart';
import '../protocol.dart';
import '../widgets/common.dart';

/// Lists paired devices and lets the user revoke a grant.
class DevicesPage extends StatelessWidget {
  const DevicesPage({
    super.key,
    required this.controller,
    required this.layout,
  });

  final HostUiController controller;
  final FlLayout layout;

  static const double _maxWidth = 1180;

  Future<void> _revoke(BuildContext context, DeviceInfo device) async {
    final palette = FlPalette.of(context);
    final name = device.name.isEmpty ? '该设备' : device.name;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: Icon(Icons.link_off_rounded, color: palette.danger),
        title: const Text('撤销设备授权？'),
        content: Text('$name 将立即断开，下次连接需要重新配对。\n\n设备 ID：${device.id}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey<String>('revoke-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: palette.danger,
              foregroundColor: palette.surface,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('撤销授权'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      unawaited(controller.revokeDevice(device.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final devices = controller.devices;
    final pad = layout.pagePadding;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(pad.left, 4, pad.right, pad.bottom),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!controller.devicesLoaded && !controller.canListDevices)
                const FlEmptyState(
                  icon: Icons.devices_other_rounded,
                  title: '等待主机就绪',
                  message: '主机就绪并处理完当前连接请求后，将自动读取已授权设备。',
                )
              else if (!controller.devicesLoaded && devices.isEmpty)
                const FlEntrance(
                  index: 0,
                  child: FlEmptyState(
                    icon: Icons.devices_other_rounded,
                    title: '正在读取已授权设备…',
                    message: '正在从主机获取配对列表。',
                    busy: true,
                  ),
                )
              else if (devices.isEmpty)
                FlEntrance(
                  index: 0,
                  child: FlEmptyState(
                    icon: Icons.phonelink_lock_rounded,
                    title: '暂无已授权设备',
                    message: '其他设备与本机完成首次配对后，会显示在这里。',
                    action: FilledButton.icon(
                      onPressed: () => unawaited(controller.listDevices()),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('刷新列表'),
                    ),
                  ),
                )
              else ...[
                Text('这些设备已获准连接本机。撤销授权会断开连接，下次连接需要重新配对。',
                    style: TextStyle(
                        fontSize: 13, height: 1.5, color: palette.muted)),
                const SizedBox(height: 24),
                Text('已授权 · ${devices.length} 台设备',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 12),
                FlEntrance(
                    child: FlCard(
                        child: Column(children: [
                  for (var index = 0; index < devices.length; index++) ...[
                    if (index != 0) Divider(color: palette.outline, height: 1),
                    _DeviceRow(
                      device: devices[index],
                      onRevoke: controller.canListDevices
                          ? () => _revoke(context, devices[index])
                          : null,
                    ),
                  ],
                ]))),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.device, required this.onRevoke});

  final DeviceInfo device;
  final VoidCallback? onRevoke;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final name = device.name.isEmpty ? '未命名设备' : device.name;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      child: Row(children: [
        const HostIcon(Icons.devices_rounded),
        const SizedBox(width: 13),
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Tooltip(
              message: name,
              child: Text(name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium)),
          const SizedBox(height: 4),
          DefaultTextStyle.merge(
            style: TextStyle(color: palette.muted, fontSize: 12.5),
            child:
                Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text(device.enabled ? '已启用' : '已停用'),
              const Text(' · '),
              SelectableText('设备 ID：${device.id}'),
            ]),
          ),
        ])),
        const SizedBox(width: 12),
        Tooltip(
          message: '撤销对 $name 的授权',
          child: OutlinedButton(
            key: ValueKey<String>('revoke-${device.id}'),
            onPressed: onRevoke,
            child: const Text('撤销授权'),
          ),
        ),
      ]),
    );
  }
}
