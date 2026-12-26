import 'package:flutter/material.dart';

import 'design.dart';
import 'remote.dart';

/// Only authenticated device metadata determines the platform icon.
class RemoteDeviceIcon extends StatelessWidget {
  const RemoteDeviceIcon(this.info,
      {super.key, required this.color, this.size = 17});
  final RemoteDeviceInfo info;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: info.description,
        child: Icon(
            switch (info.platform) {
              DevicePlatform.macos => Icons.desktop_mac_rounded,
              DevicePlatform.windows => Icons.desktop_windows_rounded,
              DevicePlatform.linux => Icons.computer_rounded,
              DevicePlatform.android ||
              DevicePlatform.ios =>
                Icons.smartphone_rounded,
              DevicePlatform.ipados => Icons.tablet_mac_rounded,
              _ => Icons.monitor_rounded,
            },
            size: size,
            color: color),
      );
}

/// The surrounding card controls layout and input, including desktop menus.
class RemoteDeviceTitle extends StatelessWidget {
  const RemoteDeviceTitle(
    this.name,
    this.info, {
    super.key,
    required this.color,
    this.style,
  });
  final String name;
  final RemoteDeviceInfo info;
  final Color color;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          RemoteDeviceIcon(info, color: color),
          const SizedBox(width: 6),
          Flexible(
              child: Text(name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style ?? Theme.of(context).textTheme.titleMedium)),
        ],
      );
}

/// A LAN filter can hide a pairing without taking away its WAN action.
class NoLanPairings extends StatelessWidget {
  const NoLanPairings({super.key, required this.onShowAll});
  final VoidCallback onShowAll;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return FlCard(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('局域网内暂未发现已配对电脑',
            style: TextStyle(
                color: palette.ink, fontSize: 15, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        Text('已配对的电脑仍可尝试远程连接。',
            style: TextStyle(color: palette.muted, fontSize: 13)),
        const SizedBox(height: 6),
        TextButton(onPressed: onShowAll, child: const Text('查看全部设备')),
      ]),
    );
  }
}

String? remoteStatusLabel(
        {required bool online, required bool paired, bool streaming = false}) =>
    streaming
        ? '正在控制'
        : online
            ? '局域网在线'
            : paired
                ? '已配对'
                : null;

/// Render only the confirmed path. Never infer it from saved TURN settings.
class RemoteSessionDetails extends StatelessWidget {
  const RemoteSessionDetails(this.session, {super.key, this.showLink = true});
  final bool showLink;
  final RemoteSession session;

  @override
  Widget build(BuildContext context) {
    final path = switch (session.actualPath) {
      'ice_direct' => 'ICE 直连',
      'personal_turn' => '个人中继',
      'lan' => '局域网',
      'public' => '公网直连',
      'direct_udp' => 'UDP 直连',
      'ipv4' => 'IPv4',
      'ipv6' => 'IPv6',
      _ => null,
    };
    final carrier = switch (session.transport) {
      'quic-v2' => 'QUIC v2',
      'bridge-v1' => '兼容桥',
      'native' => '原生直连',
      _ => null,
    };
    final parts = [
      if (session.device.platform != DevicePlatform.unknown)
        session.device.platform.label,
      if (showLink && path != null) path,
      if (showLink && carrier != null) carrier,
      if (session.device.privacyHint case final value?) value,
    ];
    if (parts.isEmpty || session.phase != ClientSessionPhase.streaming) {
      return const SizedBox.shrink();
    }
    return Text(parts.join(' · '),
        style: Theme.of(context).textTheme.bodySmall);
  }
}
