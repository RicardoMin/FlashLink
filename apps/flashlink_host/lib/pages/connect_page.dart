import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controller.dart';
import '../protocol.dart';
import '../widgets/client_turn_settings.dart';
import '../widgets/common.dart';

/// Windows client view: LAN discovery, manual IP, WAN pairing code, and paired PCs.
class ConnectPage extends StatefulWidget {
  const ConnectPage({
    super.key,
    required this.controller,
    required this.layout,
  });

  final HostUiController controller;
  final FlLayout layout;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  final TextEditingController _pairCodeController = TextEditingController();
  static const double _maxWidth = 1180;

  @override
  void dispose() {
    _pairCodeController.dispose();
    super.dispose();
  }

  Future<void> _showManualDialog() async {
    final ipController = TextEditingController();
    final portController = TextEditingController();
    final portField = GlobalKey<FormFieldState<String>>();
    final result = await showDialog<(String, int?)>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('手动连接局域网电脑'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: ipController,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: '局域网 IPv4 地址',
                  hintText: '例如 192.168.1.100',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: portField,
                controller: portController,
                validator: (text) {
                  final value = text?.trim() ?? '';
                  if (value.isEmpty) return null;
                  final port = int.tryParse(value);
                  return port == null || port < 1032 || port > 65514
                      ? '请输入 1032 至 65514 之间的端口'
                      : null;
                },
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '基准端口（留空使用主机发现端口）',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final ip = ipController.text.trim();
              if (ip.isEmpty || !portField.currentState!.validate()) return;
              final port = int.tryParse(portController.text.trim());
              Navigator.pop(dialogContext, (ip, port));
            },
            child: const Text('连接'),
          ),
        ],
      ),
    );
    ipController.dispose();
    portController.dispose();
    if (result != null) {
      unawaited(widget.controller.clientConnectManual(result.$1, port: result.$2));
    }
  }

  void _submitWanPairCode() {
    final code = _pairCodeController.text.trim();
    if (code.isEmpty) return;
    unawaited(widget.controller.clientPairWanCode(code));
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = widget.controller.snapshot;
    final client = snapshot?.client;
    final pad = widget.layout.pagePadding;

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(pad.left, 4, pad.right, pad.bottom),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxWidth),
          child: client == null
              ? const FlEmptyState(
                  icon: Icons.cast_connected_rounded,
                  title: '正在准备 Windows 控制端',
                  message: '正在加载已配对电脑与本机控制端身份，请稍候。',
                  busy: true,
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (client.session.phase != ClientSessionPhase.idle) ...[
                      FlEntrance(
                        index: 0,
                        child: _SessionStatusCard(
                          controller: widget.controller,
                          session: client.session,
                        ),
                      ),
                      const SizedBox(height: FlSpace.lg),
                    ],
                    FlEntrance(
                      index: 1,
                      child: _WanPairInputCard(
                        controller: _pairCodeController,
                        hostController: widget.controller,
                        turn: client.turn,
                        busy: client.session.phase == ClientSessionPhase.connecting ||
                            client.session.phase == ClientSessionPhase.pairing,
                        onSubmit: _submitWanPairCode,
                      ),
                    ),
                    const SizedBox(height: FlSpace.lg),
                    FlEntrance(
                      index: 2,
                      child: _PairedHostsCard(
                        controller: widget.controller,
                        paired: client.paired,
                        busy: client.session.phase == ClientSessionPhase.connecting ||
                            client.session.phase == ClientSessionPhase.pairing ||
                            client.session.phase == ClientSessionPhase.streaming,
                      ),
                    ),
                    const SizedBox(height: FlSpace.lg),
                    FlEntrance(
                      index: 3,
                      child: _LanDiscoveryCard(
                        controller: widget.controller,
                        client: client,
                        onManualConnect: _showManualDialog,
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

class _SessionStatusCard extends StatelessWidget {
  const _SessionStatusCard({
    required this.controller,
    required this.session,
  });

  final HostUiController controller;
  final ClientSessionInfo session;

  String _failureBadge(FailureCategory category) => switch (category) {
        FailureCategory.hostOffline => '主机离线或不可达',
        FailureCategory.authRevoked => '设备授权已失效',
        FailureCategory.directConnectFailed => '无法建立点对点直连',
        FailureCategory.signalingUnavailable => '信令服务不可用',
        FailureCategory.pairingFailed => '配对未完成',
        FailureCategory.playerFailed => '播放器启动失败',
        FailureCategory.none => '连接异常',
      };

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final isError = session.phase == ClientSessionPhase.failed;
    final isStreaming = session.phase == ClientSessionPhase.streaming;
    final isPairing = session.phase == ClientSessionPhase.pairing;
    final accent = isError
        ? palette.danger
        : isStreaming
            ? palette.online
            : palette.pink;

    return FlCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: accent.withValues(alpha: .12),
                  border: Border.all(color: accent.withValues(alpha: .35)),
                ),
                child: isStreaming
                    ? Icon(Icons.desktop_windows_rounded, color: accent, size: 22)
                    : isError
                        ? Icon(Icons.error_outline_rounded, color: accent, size: 22)
                        : Padding(
                            padding: const EdgeInsets.all(9),
                            child: CircularProgressIndicator(
                              strokeWidth: 2.5,
                              color: accent,
                            ),
                          ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          isPairing
                              ? '请在被控电脑核对确认码'
                              : isStreaming
                                  ? '正在控制 ${session.hostName ?? "远程电脑"}'
                                  : isError
                                      ? _failureBadge(session.failureCategory)
                                      : '正在连接 ${session.hostName ?? "远程电脑"}',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        if (session.route != null) ...[
                          const SizedBox(width: 10),
                          FlChip(
                            label: session.route!,
                            icon: session.route!.contains('局域网')
                                ? Icons.lan_rounded
                                : Icons.public_rounded,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      isError
                          ? (session.errorMessage ?? session.stage)
                          : session.stage,
                      style: TextStyle(color: palette.muted, height: 1.5),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (isPairing && session.pairingCode != null) ...[
            const SizedBox(height: 16),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
              decoration: BoxDecoration(
                color: palette.paper,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: palette.pink.withValues(alpha: .35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '两端确认码',
                    style: TextStyle(fontSize: 12, color: palette.muted),
                  ),
                  const SizedBox(height: 6),
                  SelectableText(
                    session.pairingCode!,
                    style: TextStyle(
                      fontFamily: FlTheme.monoFontFamily,
                      fontFamilyFallback: FlTheme.monoFontFamilyFallback,
                      fontSize: 24,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.2,
                      color: palette.ink,
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (isError && session.diagnostic != null && session.diagnostic!.isNotEmpty) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: SelectableText(
                    '诊断信息：${session.diagnostic}',
                    style: TextStyle(
                      fontFamily: FlTheme.monoFontFamily,
                      fontFamilyFallback: FlTheme.monoFontFamilyFallback,
                      fontSize: 12,
                      color: palette.muted,
                    ),
                  ),
                ),
                HostCopyButton(
                  text: '${_failureBadge(session.failureCategory)}\n${session.errorMessage ?? ""}\n${session.diagnostic ?? ""}',
                  tooltip: '复制诊断信息',
                ),
              ],
            ),
          ],
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (isError && session.canRetry)
                FilledButton.icon(
                  onPressed: () =>
                      unawaited(controller.clientRetrySession()),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('重试连接'),
                ),
              OutlinedButton.icon(
                onPressed: () => unawaited(controller.clientCancelSession()),
                icon: Icon(
                  isStreaming
                      ? Icons.stop_rounded
                      : isError
                          ? Icons.close_rounded
                          : Icons.cancel_outlined,
                  size: 18,
                ),
                label: Text(
                  isStreaming
                      ? '断开串流'
                      : isError
                          ? '关闭提示'
                          : '取消连接',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _WanPairInputCard extends StatelessWidget {
  const _WanPairInputCard({
    required this.controller,
    required this.hostController,
    required this.turn,
    required this.busy,
    required this.onSubmit,
  });

  final TextEditingController controller;
  final HostUiController hostController;
  final ClientTurnInfo turn;
  final bool busy;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return FlCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const FlIconBadge(Icons.public_rounded, pink: true),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '跨网络首次配对',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '无需在同一局域网：在被控电脑「主控台」生成 8 位临时配对码后输入即可直接配对并串流。',
                      style: TextStyle(fontSize: 12.5, color: palette.muted),
                    ),
                  ],
                ),
              ),
              OutlinedButton.icon(
                onPressed: busy
                    ? null
                    : () => unawaited(
                          showPersonalTurnDialog(context, hostController, turn),
                        ),
                icon: Icon(
                  Icons.swap_horiz_rounded,
                  size: 18,
                  color: turn.enabled ? palette.pink : null,
                ),
                label: Text(turn.enabled ? '个人中继已启用' : '配置个人中继'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  enabled: !busy,
                  textCapitalization: TextCapitalization.characters,
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9A-Za-z\- ]')),
                    LengthLimitingTextInputFormatter(11),
                  ],
                  onSubmitted: (_) => onSubmit(),
                  decoration: const InputDecoration(
                    labelText: '被控电脑配对码',
                    hintText: '例如 AB34-CD56',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                onPressed: busy ? null : onSubmit,
                icon: const Icon(Icons.link_rounded, size: 18),
                label: const Text('跨网配对并连接'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PairedHostsCard extends StatelessWidget {
  const _PairedHostsCard({
    required this.controller,
    required this.paired,
    required this.busy,
  });

  final HostUiController controller;
  final List<PairedHostInfo> paired;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return FlCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const FlIconBadge(Icons.computer_rounded),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '已配对电脑',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '优先尝试局域网直连，不同网络时自动通过信令服务建立跨网点对点直连。',
                      style: TextStyle(fontSize: 12.5, color: palette.muted),
                    ),
                  ],
                ),
              ),
              FlChip(
                label: '${paired.length} 台',
                icon: Icons.verified_user_outlined,
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (paired.isEmpty)
            Text(
              '还没有已配对的远程电脑。你可以在下方发现局域网电脑，或在上方输入跨网配对码直接完成首次配对。',
              style: TextStyle(color: palette.muted, height: 1.5),
            )
          else
            Column(
              children: [
                for (var i = 0; i < paired.length; i++) ...[
                  if (i > 0) const Divider(height: 20),
                  _PairedHostRow(
                    host: paired[i],
                    busy: busy,
                    onConnect: () =>
                        unawaited(controller.clientConnectPaired(paired[i].id)),
                    onRemove: () =>
                        unawaited(controller.clientRemovePaired(paired[i].id)),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }
}

class _PairedHostRow extends StatelessWidget {
  const _PairedHostRow({
    required this.host,
    required this.busy,
    required this.onConnect,
    required this.onRemove,
  });

  final PairedHostInfo host;
  final bool busy;
  final VoidCallback onConnect;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    host.name,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(width: 8),
                  if (host.onlineLan)
                    const FlChip(
                      label: '局域网在线',
                      icon: Icons.lan_rounded,
                    )
                  else if (host.lastRoute != null)
                    FlChip(
                      label: '上次：${host.lastRoute}',
                      icon: Icons.history_rounded,
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                host.address.isEmpty
                    ? '已配对 · 支持跨网连接'
                    : '${host.address}:${host.port}',
                style: TextStyle(fontSize: 12.5, color: palette.muted),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        FilledButton.icon(
          onPressed: busy ? null : onConnect,
          icon: const Icon(Icons.play_arrow_rounded, size: 18),
          label: const Text('连接'),
        ),
        const SizedBox(width: 8),
        Tooltip(
          message: '从本机列表移除此电脑',
          child: IconButton(
            onPressed: busy ? null : onRemove,
            icon: const Icon(Icons.delete_outline_rounded, size: 20),
          ),
        ),
      ],
    );
  }
}

class _LanDiscoveryCard extends StatelessWidget {
  const _LanDiscoveryCard({
    required this.controller,
    required this.client,
    required this.onManualConnect,
  });

  final HostUiController controller;
  final ClientSnapshot client;
  final VoidCallback onManualConnect;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final busy = client.session.phase == ClientSessionPhase.connecting ||
        client.session.phase == ClientSessionPhase.pairing ||
        client.session.phase == ClientSessionPhase.streaming;

    return FlCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const FlIconBadge(Icons.radar_rounded),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '附近局域网电脑',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '自动发现同一局域网内开启 FlashLink 的 Windows 主机，首次连接需在被控电脑确认。',
                      style: TextStyle(fontSize: 12.5, color: palette.muted),
                    ),
                  ],
                ),
              ),
              OutlinedButton.icon(
                onPressed: busy ? null : onManualConnect,
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('手动输入 IP'),
              ),
              const SizedBox(width: 8),
              FilledButton.tonalIcon(
                onPressed: client.scanning
                    ? null
                    : () => unawaited(controller.clientScanLan()),
                icon: client.scanning
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_rounded, size: 18),
                label: Text(client.scanning ? '扫描中…' : '扫描局域网'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (client.discovered.isEmpty)
            Text(
              client.scanning
                  ? '正在扫描局域网内的 FlashLink 主机…'
                  : '暂未发现局域网内的其他 FlashLink 主机。若对方在另一张网络，可使用上方「跨网络首次配对」。',
              style: TextStyle(color: palette.muted, height: 1.5),
            )
          else
            Column(
              children: [
                for (var i = 0; i < client.discovered.length; i++) ...[
                  if (i > 0) const Divider(height: 20),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                  client.discovered[i].name,
                                  style: Theme.of(context).textTheme.titleSmall,
                                ),
                                if (client.discovered[i].paired) ...[
                                  const SizedBox(width: 8),
                                  const FlChip(
                                    label: '已配对',
                                    icon: Icons.check_circle_outline_rounded,
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '${client.discovered[i].address}:${client.discovered[i].port}',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: palette.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton.icon(
                        onPressed: busy
                            ? null
                            : () => unawaited(
                                  controller.clientConnectLan(client.discovered[i]),
                                ),
                        icon: const Icon(Icons.cast_connected_rounded, size: 18),
                        label: Text(client.discovered[i].paired ? '直连' : '配对并连接'),
                      ),
                    ],
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }
}
