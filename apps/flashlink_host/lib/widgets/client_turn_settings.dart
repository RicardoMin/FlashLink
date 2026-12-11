import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';

import '../controller.dart';
import '../protocol.dart';

Future<void> showPersonalTurnDialog(
  BuildContext context,
  HostUiController controller,
  ClientTurnInfo info,
) async {
  final addressController = TextEditingController(text: info.address);
  final userController = TextEditingController(text: info.username);
  final passController = TextEditingController();
  var enabled = info.configured ? info.enabled : true;
  var relayOnly = info.relayOnly;
  String? error;

  final saved = await showDialog<bool>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (_, update) => AlertDialog(
        title: const Text('自建 TURN 中继（Windows 控制端）'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '官方服务器仅提供信令与 STUN，不提供中转。若跨网环境存在对称型 NAT 或防火墙拦截，可填写自己的 TURN/UDP 服务器作为兜底，凭据仅保存在本机。',
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: addressController,
                  autofocus: !info.configured,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'TURN/UDP 服务器地址',
                    hintText: '例如 turn.example.org:3478',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: userController,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: '用户名',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: passController,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: info.configured ? '密码（留空沿用已保存密码）' : '密码',
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('启用个人中继'),
                  subtitle: const Text('直连可用时优先直连，失败时自动经个人中继转发'),
                  value: enabled,
                  onChanged: (value) => update(() {
                    enabled = value;
                    if (!enabled) relayOnly = false;
                  }),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('始终使用此中继'),
                  subtitle: const Text('跳过局域网与直连探测，强制全部流量走自建中继'),
                  value: relayOnly,
                  onChanged: enabled
                      ? (value) => update(() => relayOnly = value)
                      : null,
                ),
                if (error != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    error!,
                    style: TextStyle(
                      color: FlPalette.of(dialog).danger,
                      fontSize: 12.5,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final address = addressController.text.trim();
              final user = userController.text.trim();
              final pass = passController.text;
              if (address.isEmpty || user.isEmpty) {
                update(() => error = '请填写 TURN 服务器地址与用户名。');
                return;
              }
              if (!info.configured && pass.isEmpty) {
                update(() => error = '首次配置请填写 TURN 密码。');
                return;
              }
              Navigator.pop(dialog, true);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    ),
  );

  final address = addressController.text.trim();
  final user = userController.text.trim();
  final pass = passController.text;
  addressController.dispose();
  userController.dispose();
  passController.dispose();

  if (saved == true) {
    await controller.clientSavePersonalTurn(
      address: address,
      username: user,
      password: pass.isEmpty ? null : pass,
      enabled: enabled,
      relayOnly: relayOnly,
    );
  }
}

class ClientTurnSettingsCard extends StatelessWidget {
  const ClientTurnSettingsCard({
    super.key,
    required this.info,
    required this.controller,
  });

  final ClientTurnInfo info;
  final HostUiController controller;

  @override
  Widget build(BuildContext context) {
    final subtitle = !info.configured
        ? '未配置 · 仅使用 P2P 直连'
        : !info.enabled
            ? '已保存但未启用 · ${info.address}'
            : info.relayOnly
                ? '始终使用个人中继 · ${info.address}'
                : '已启用兜底中继 · ${info.address}';

    return FlCard(
      padding: EdgeInsets.zero,
      child: ExpansionTile(
        key: const PageStorageKey<String>('client-turn-settings'),
        leading: FlIconBadge(Icons.swap_horiz_rounded, pink: info.enabled),
        title: const Text('控制端自建 TURN 中继'),
        subtitle: Text(subtitle),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        childrenPadding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
        children: [
          const Text(
            '用于本机作为控制端跨网配对和连接其他 Windows 电脑。凭据仅保存在本机，官方服务只提供信令不经手任何中继流量。',
          ),
          const SizedBox(height: 6),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            children: [
              TextButton(
                onPressed: () =>
                    unawaited(showPersonalTurnDialog(context, controller, info)),
                child: Text(info.configured ? '编辑中继配置' : '配置自建 TURN'),
              ),
              if (info.configured)
                TextButton(
                  onPressed: () => unawaited(
                    controller.clientSavePersonalTurn(
                      address: info.address,
                      username: info.username,
                      enabled: !info.enabled,
                      relayOnly: !info.enabled ? info.relayOnly : false,
                    ),
                  ),
                  child: Text(info.enabled ? '停用中继' : '启用中继'),
                ),
              if (info.configured)
                TextButton(
                  onPressed: () =>
                      unawaited(controller.clientClearPersonalTurn()),
                  child: const Text('移除中继'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class ClientStreamSettingsCard extends StatelessWidget {
  const ClientStreamSettingsCard({
    super.key,
    required this.settings,
    required this.controller,
  });

  final ClientStreamSettings settings;
  final HostUiController controller;

  static const _resolutions = <(int, int, String)>[
    (1280, 720, '1280×720 (720p)'),
    (1600, 900, '1600×900 (900p)'),
    (1920, 1080, '1920×1080 (1080p)'),
    (2560, 1440, '2560×1440 (2K)'),
    (3840, 2160, '3840×2160 (4K)'),
  ];

  static const _fpsOptions = <int>[30, 60, 90, 120, 144];
  static const _directBitrates = <int>[6000, 10000, 15000, 20000, 30000, 50000];
  static const _relayBitrates = <int>[2000, 4000, 6000, 8000, 12000, 20000];

  void _save(ClientStreamSettings next) {
    unawaited(controller.clientSaveStreamSettings(next));
  }

  @override
  Widget build(BuildContext context) {
    final directMbps = (settings.bitrateKbps / 1000).round();
    final relayMbps = (settings.relayBitrateKbps / 1000).round();
    final subtitle =
        '${settings.width}×${settings.height} · ${settings.fps} FPS · 直连 ${directMbps}M / 中继 ${relayMbps}M';

    return FlCard(
      padding: EdgeInsets.zero,
      child: ExpansionTile(
        key: const PageStorageKey<String>('client-stream-settings'),
        leading: const FlIconBadge(Icons.desktop_windows_rounded),
        title: const Text('控制端串流画质与键鼠'),
        subtitle: Text(subtitle),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        childrenPadding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              SizedBox(
                width: 210,
                child: InputDecorator(
                  decoration: const InputDecoration(
                    labelText: '目标分辨率',
                    border: OutlineInputBorder(),
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      isExpanded: true,
                      isDense: true,
                      value: '${settings.width}x${settings.height}',
                      items: [
                        for (final (w, h, label) in _resolutions)
                          DropdownMenuItem(value: '${w}x$h', child: Text(label)),
                        if (!_resolutions.any((r) =>
                            r.$1 == settings.width && r.$2 == settings.height))
                          DropdownMenuItem(
                            value: '${settings.width}x${settings.height}',
                            child: Text('${settings.width}×${settings.height}'),
                          ),
                      ],
                      onChanged: (value) {
                        if (value == null) return;
                        final parts = value.split('x');
                        if (parts.length != 2) return;
                        final w = int.tryParse(parts[0]);
                        final h = int.tryParse(parts[1]);
                        if (w == null || h == null) return;
                        _save(ClientStreamSettings(
                          width: w,
                          height: h,
                          fps: settings.fps,
                          bitrateKbps: settings.bitrateKbps,
                          relayBitrateKbps: settings.relayBitrateKbps,
                          captureSystemKeys: settings.captureSystemKeys,
                        ));
                      },
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 130,
                child: InputDecorator(
                  decoration: const InputDecoration(
                    labelText: '帧率',
                    border: OutlineInputBorder(),
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      isExpanded: true,
                      isDense: true,
                      value: _fpsOptions.contains(settings.fps)
                          ? settings.fps
                          : 60,
                      items: [
                        for (final fps in _fpsOptions)
                          DropdownMenuItem(value: fps, child: Text('$fps FPS')),
                      ],
                      onChanged: (fps) {
                        if (fps == null) return;
                        _save(ClientStreamSettings(
                          width: settings.width,
                          height: settings.height,
                          fps: fps,
                          bitrateKbps: settings.bitrateKbps,
                          relayBitrateKbps: settings.relayBitrateKbps,
                          captureSystemKeys: settings.captureSystemKeys,
                        ));
                      },
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 150,
                child: InputDecorator(
                  decoration: const InputDecoration(
                    labelText: '直连码率',
                    border: OutlineInputBorder(),
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      isExpanded: true,
                      isDense: true,
                      value: settings.bitrateKbps,
                      items: [
                        for (final kbps in _directBitrates)
                          DropdownMenuItem(
                            value: kbps,
                            child: Text('${kbps ~/ 1000} Mbps'),
                          ),
                        if (!_directBitrates.contains(settings.bitrateKbps))
                          DropdownMenuItem(
                            value: settings.bitrateKbps,
                            child: Text('${settings.bitrateKbps} Kbps'),
                          ),
                      ],
                      onChanged: (kbps) {
                        if (kbps == null) return;
                        _save(ClientStreamSettings(
                          width: settings.width,
                          height: settings.height,
                          fps: settings.fps,
                          bitrateKbps: kbps,
                          relayBitrateKbps: settings.relayBitrateKbps,
                          captureSystemKeys: settings.captureSystemKeys,
                        ));
                      },
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 150,
                child: InputDecorator(
                  decoration: const InputDecoration(
                    labelText: '中继码率上限',
                    border: OutlineInputBorder(),
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      isExpanded: true,
                      isDense: true,
                      value: settings.relayBitrateKbps,
                      items: [
                        for (final kbps in _relayBitrates)
                          DropdownMenuItem(
                            value: kbps,
                            child: Text('${kbps ~/ 1000} Mbps'),
                          ),
                        if (!_relayBitrates.contains(settings.relayBitrateKbps))
                          DropdownMenuItem(
                            value: settings.relayBitrateKbps,
                            child: Text('${settings.relayBitrateKbps} Kbps'),
                          ),
                      ],
                      onChanged: (kbps) {
                        if (kbps == null) return;
                        _save(ClientStreamSettings(
                          width: settings.width,
                          height: settings.height,
                          fps: settings.fps,
                          bitrateKbps: settings.bitrateKbps,
                          relayBitrateKbps: kbps,
                          captureSystemKeys: settings.captureSystemKeys,
                        ));
                      },
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('窗口聚焦时透传系统快捷键'),
            subtitle: const Text(
              '将 Win 键、Alt+Tab、Alt+F4、PrintScreen 原汁原味发往被控电脑（串流中可按 Ctrl+Alt+Shift+K 临时切换）',
            ),
            value: settings.captureSystemKeys,
            onChanged: (value) => _save(ClientStreamSettings(
              width: settings.width,
              height: settings.height,
              fps: settings.fps,
              bitrateKbps: settings.bitrateKbps,
              relayBitrateKbps: settings.relayBitrateKbps,
              captureSystemKeys: value,
            )),
          ),
        ],
      ),
    );
  }
}
