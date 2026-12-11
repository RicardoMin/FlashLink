import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flashlink/device_cover.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controller.dart';
import '../protocol.dart';
import '../widgets/client_turn_settings.dart';
import '../widgets/common.dart';

enum _HostFilter { all, onlineLan }

enum _ConnectMethod { wanCode, manualIp }

/// Windows client view: device cover grid, quick-add modal, active session banner,
/// and deduplicated nearby LAN discovery.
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
  static const double _maxWidth = 1180;
  var _filter = _HostFilter.all;

  Future<void> _showConnectNewDialog({
    _ConnectMethod initial = _ConnectMethod.wanCode,
  }) async {
    final result = await showDialog<(_ConnectMethod, String, int?)>(
      context: context,
      builder: (_) => _ConnectNewDialog(initial: initial),
    );
    if (result == null) return;
    if (result.$1 == _ConnectMethod.wanCode) {
      unawaited(widget.controller.clientPairWanCode(result.$2));
    } else {
      unawaited(
        widget.controller.clientConnectManual(result.$2, port: result.$3),
      );
    }
  }

  Future<void> _showRenameDialog(PairedHostInfo host) async {
    final renamed = await showDialog<String>(
      context: context,
      builder: (_) => _RenameHostDialog(initialName: host.name),
    );
    if (renamed != null && renamed != host.name) {
      unawaited(widget.controller.clientRenamePaired(host.id, renamed));
    }
  }

  Future<void> _confirmRemove(PairedHostInfo host) async {
    final palette = FlPalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: Icon(Icons.delete_outline_rounded, color: palette.danger),
        title: const Text('移除已配对电脑？'),
        content: Text(
          '移除「${host.name}」后，本机将不再保留它的快捷连接记录；下次连接需重新配对或扫码确认。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: palette.danger,
              foregroundColor: palette.surface,
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      unawaited(widget.controller.clientRemovePaired(host.id));
    }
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
                  icon: Icons.desktop_windows_rounded,
                  title: '正在准备 Windows 控制端',
                  message: '正在加载已配对电脑与本机控制端身份，请稍候。',
                  busy: true,
                )
              : _buildBody(context, client),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, ClientSnapshot client) {
    final busy = client.session.phase == ClientSessionPhase.connecting ||
        client.session.phase == ClientSessionPhase.pairing ||
        client.session.phase == ClientSessionPhase.streaming;
    final pairedIds = client.paired.map((h) => h.id).toSet();
    final unpairedLan = client.discovered
        .where((h) => !h.paired && !pairedIds.contains(h.id))
        .toList(growable: false);
    final visiblePaired = _filter == _HostFilter.onlineLan
        ? client.paired.where((h) => h.onlineLan).toList(growable: false)
        : client.paired;
    final onlineLanCount = client.paired.where((h) => h.onlineLan).length;

    return Column(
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
          child: _ActionToolbar(
            filter: _filter,
            totalCount: client.paired.length,
            onlineCount: onlineLanCount,
            turn: client.turn,
            scanning: client.scanning,
            busy: busy,
            onFilterChanged: (next) => setState(() => _filter = next),
            onOpenTurn: () => unawaited(
              showPersonalTurnDialog(context, widget.controller, client.turn),
            ),
            onScanLan: () => unawaited(widget.controller.clientScanLan()),
            onConnectNew: () => unawaited(_showConnectNewDialog()),
          ),
        ),
        const SizedBox(height: FlSpace.lg),
        FlEntrance(
          index: 2,
          child: _PairedHostsSection(
            allCount: client.paired.length,
            hosts: visiblePaired,
            filter: _filter,
            busy: busy,
            activeHostId: client.session.phase == ClientSessionPhase.streaming
                ? client.session.hostId
                : null,
            onConnect: (host) =>
                unawaited(widget.controller.clientConnectPaired(host.id)),
            onFocusActive: () =>
                unawaited(widget.controller.clientFocusPlayer()),
            onRename: (host) => unawaited(_showRenameDialog(host)),
            onRemove: (host) => unawaited(_confirmRemove(host)),
            onResetFilter: () => setState(() => _filter = _HostFilter.all),
            onConnectNew: () => unawaited(_showConnectNewDialog()),
            onScanLan: () => unawaited(widget.controller.clientScanLan()),
          ),
        ),
        const SizedBox(height: FlSpace.xl),
        FlEntrance(
          index: 3,
          child: _NearbyLanSection(
            hosts: unpairedLan,
            scanning: client.scanning,
            busy: busy,
            onConnectLan: (host) =>
                unawaited(widget.controller.clientConnectLan(host)),
            onScanLan: () => unawaited(widget.controller.clientScanLan()),
            onOpenManualIp: () => unawaited(
              _showConnectNewDialog(initial: _ConnectMethod.manualIp),
            ),
            onOpenWanPair: () => unawaited(
              _showConnectNewDialog(initial: _ConnectMethod.wanCode),
            ),
          ),
        ),
      ],
    );
  }
}

class _ActionToolbar extends StatelessWidget {
  const _ActionToolbar({
    required this.filter,
    required this.totalCount,
    required this.onlineCount,
    required this.turn,
    required this.scanning,
    required this.busy,
    required this.onFilterChanged,
    required this.onOpenTurn,
    required this.onScanLan,
    required this.onConnectNew,
  });

  final _HostFilter filter;
  final int totalCount;
  final int onlineCount;
  final ClientTurnInfo turn;
  final bool scanning;
  final bool busy;
  final ValueChanged<_HostFilter> onFilterChanged;
  final VoidCallback onOpenTurn;
  final VoidCallback onScanLan;
  final VoidCallback onConnectNew;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      crossAxisAlignment: WrapCrossAlignment.center,
      alignment: WrapAlignment.spaceBetween,
      children: [
        SegmentedButton<_HostFilter>(
          showSelectedIcon: false,
          segments: [
            ButtonSegment<_HostFilter>(
              value: _HostFilter.all,
              label: Text('全部电脑 ($totalCount)'),
            ),
            ButtonSegment<_HostFilter>(
              value: _HostFilter.onlineLan,
              label: Text('局域网在线 ($onlineCount)'),
            ),
          ],
          selected: <_HostFilter>{filter},
          onSelectionChanged: (sel) => onFilterChanged(sel.first),
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: busy ? null : onOpenTurn,
              icon: Icon(
                Icons.swap_horiz_rounded,
                size: 18,
                color: turn.enabled ? palette.pink : null,
              ),
              label: Text(turn.enabled ? '个人中继已启用' : '个人中继'),
            ),
            FilledButton.tonalIcon(
              onPressed: scanning ? null : onScanLan,
              icon: scanning
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.radar_rounded, size: 18),
              label: Text(scanning ? '扫描中…' : '扫描局域网'),
            ),
            FilledButton.icon(
              key: const ValueKey<String>('connect-new-pc'),
              onPressed: busy ? null : onConnectNew,
              icon: const Icon(Icons.add_rounded, size: 19),
              label: const Text('连接新电脑'),
            ),
          ],
        ),
      ],
    );
  }
}

class _PairedHostsSection extends StatelessWidget {
  const _PairedHostsSection({
    required this.allCount,
    required this.hosts,
    required this.filter,
    required this.busy,
    required this.activeHostId,
    required this.onConnect,
    required this.onFocusActive,
    required this.onRename,
    required this.onRemove,
    required this.onResetFilter,
    required this.onConnectNew,
    required this.onScanLan,
  });

  final int allCount;
  final List<PairedHostInfo> hosts;
  final _HostFilter filter;
  final bool busy;
  final String? activeHostId;
  final ValueChanged<PairedHostInfo> onConnect;
  final VoidCallback onFocusActive;
  final ValueChanged<PairedHostInfo> onRename;
  final ValueChanged<PairedHostInfo> onRemove;
  final VoidCallback onResetFilter;
  final VoidCallback onConnectNew;
  final VoidCallback onScanLan;

  @override
  Widget build(BuildContext context) {
    if (allCount == 0) {
      return FlEmptyState(
        icon: Icons.desktop_windows_rounded,
        title: '还没有已配对的远程电脑',
        message: '在目标 Windows 电脑上打开 FlashLink，局域网内可自动发现，跨网络则可输入 8 位配对码直接连接。',
        action: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Wrap(
            spacing: 10,
            runSpacing: 10,
            alignment: WrapAlignment.center,
            children: [
              FilledButton.icon(
                onPressed: busy ? null : onConnectNew,
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('连接新电脑'),
              ),
              OutlinedButton.icon(
                onPressed: onScanLan,
                icon: const Icon(Icons.radar_rounded, size: 18),
                label: const Text('扫描局域网'),
              ),
            ],
          ),
        ),
      );
    }

    if (hosts.isEmpty && filter == _HostFilter.onlineLan) {
      return FlEmptyState(
        icon: Icons.lan_outlined,
        title: '当前没有局域网在线的电脑',
        message: '已配对的电脑若在其他网络，可切换回「全部电脑」直接通过跨网点对点连接。',
        action: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: TextButton(
            onPressed: onResetFilter,
            child: const Text('查看全部已配对电脑'),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = 16.0;
        final columns = constraints.maxWidth >= 920
            ? 3
            : constraints.maxWidth >= 560
                ? 2
                : 1;
        final cardWidth = (constraints.maxWidth - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final host in hosts)
              SizedBox(
                width: cardWidth,
                child: _PairedHostCard(
                  host: host,
                  busy: busy,
                  isStreamingThis: activeHostId == host.id,
                  onConnect: () => onConnect(host),
                  onFocusActive: onFocusActive,
                  onRename: () => onRename(host),
                  onRemove: () => onRemove(host),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _PairedHostCard extends StatelessWidget {
  const _PairedHostCard({
    required this.host,
    required this.busy,
    required this.isStreamingThis,
    required this.onConnect,
    required this.onFocusActive,
    required this.onRename,
    required this.onRemove,
  });

  final PairedHostInfo host;
  final bool busy;
  final bool isStreamingThis;
  final VoidCallback onConnect;
  final VoidCallback onFocusActive;
  final VoidCallback onRename;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final available = host.onlineLan || host.lastRoute != null || isStreamingThis;
    final subtitle = host.address.isEmpty
        ? '已配对 · 支持跨网 P2P 直连'
        : '${host.address}:${host.port}';

    return FlPressable(
      enabled: !busy || isStreamingThis,
      child: FlCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            AspectRatio(
              aspectRatio: 16 / 9,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  DeviceCover(available: available),
                  Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0.45, 1.0],
                          colors: [
                            Colors.transparent,
                            Colors.black.withValues(alpha: dark ? .45 : .18),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 10,
                    top: 10,
                    child: isStreamingThis
                        ? _CoverBadge(
                            label: '正在控制',
                            dotColor: palette.online,
                          )
                        : FlStatusPill(
                            host.onlineLan
                                ? FlStatus.online
                                : FlStatus.uncertain,
                          ),
                  ),
                  Positioned(
                    right: 6,
                    top: 6,
                    child: Material(
                      color: palette.surface.withValues(alpha: dark ? .78 : .86),
                      shape: const CircleBorder(),
                      clipBehavior: Clip.antiAlias,
                      child: PopupMenuButton<String>(
                        tooltip: '更多操作',
                        icon: Icon(
                          Icons.more_horiz_rounded,
                          size: 18,
                          color: palette.ink,
                        ),
                        padding: const EdgeInsets.all(6),
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        onSelected: (value) {
                          if (value == 'rename') onRename();
                          if (value == 'remove') onRemove();
                        },
                        itemBuilder: (_) => [
                          const PopupMenuItem<String>(
                            value: 'rename',
                            child: Row(
                              children: [
                                Icon(Icons.edit_outlined, size: 18),
                                SizedBox(width: 8),
                                Text('重命名备注'),
                              ],
                            ),
                          ),
                          PopupMenuItem<String>(
                            value: 'remove',
                            enabled: !busy,
                            child: Row(
                              children: [
                                Icon(
                                  Icons.delete_outline_rounded,
                                  size: 18,
                                  color: palette.danger,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '移除配对',
                                  style: TextStyle(color: palette.danger),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (host.lastRoute != null)
                    Positioned(
                      left: 10,
                      bottom: 10,
                      child: _CoverBadge(
                        label: host.lastRoute!,
                        icon: host.lastRoute!.contains('局域网')
                            ? Icons.lan_rounded
                            : Icons.public_rounded,
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.desktop_windows_rounded,
                        size: 17,
                        color: host.onlineLan || isStreamingThis
                            ? palette.pink
                            : palette.muted,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          host.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: palette.muted),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    onPressed: isStreamingThis
                        ? onFocusActive
                        : (busy ? null : onConnect),
                    icon: Icon(
                      isStreamingThis
                          ? Icons.open_in_new_rounded
                          : Icons.play_arrow_rounded,
                      size: 19,
                    ),
                    label: Text(isStreamingThis ? '回到串流窗口' : '进入桌面'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CoverBadge extends StatelessWidget {
  const _CoverBadge({
    required this.label,
    this.dotColor,
    this.icon,
  });

  final String label;
  final Color? dotColor;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.surface.withValues(alpha: dark ? .86 : .92),
        borderRadius: BorderRadius.circular(FlRadius.pill),
        border: Border.all(color: palette.outline),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (dotColor != null) ...[
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: dotColor,
                ),
              ),
              const SizedBox(width: 5),
            ] else if (icon != null) ...[
              Icon(icon, size: 12, color: palette.pink),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: palette.ink,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NearbyLanSection extends StatelessWidget {
  const _NearbyLanSection({
    required this.hosts,
    required this.scanning,
    required this.busy,
    required this.onConnectLan,
    required this.onScanLan,
    required this.onOpenManualIp,
    required this.onOpenWanPair,
  });

  final List<DiscoveredHostInfo> hosts;
  final bool scanning;
  final bool busy;
  final ValueChanged<DiscoveredHostInfo> onConnectLan;
  final VoidCallback onScanLan;
  final VoidCallback onOpenManualIp;
  final VoidCallback onOpenWanPair;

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
              const FlIconBadge(Icons.radar_rounded, size: 40),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '附近可配对的局域网电脑',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '同局域网内尚未配对的 FlashLink 主机将显示在此，首次连接需在被控电脑核对确认码。',
                      style: TextStyle(fontSize: 12.5, color: palette.muted),
                    ),
                  ],
                ),
              ),
              if (hosts.isNotEmpty)
                FlChip(
                  label: '${hosts.length} 台新主机',
                  icon: Icons.wifi_tethering_rounded,
                  pink: true,
                ),
            ],
          ),
          const SizedBox(height: 16),
          if (hosts.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: palette.paper,
                borderRadius: BorderRadius.circular(FlRadius.sm),
                border: Border.all(color: palette.outline),
              ),
              child: Wrap(
                spacing: 12,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  Text(
                    scanning
                        ? '正在扫描同一局域网内的 FlashLink 主机…'
                        : '暂未发现新的局域网主机。已配对的电脑会自动合并到上方卡片列表。',
                    style: TextStyle(
                      fontSize: 13,
                      color: palette.muted,
                      height: 1.45,
                    ),
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      TextButton.icon(
                        onPressed: busy ? null : onOpenManualIp,
                        icon: const Icon(Icons.lan_outlined, size: 17),
                        label: const Text('手动输入 IP'),
                      ),
                      TextButton.icon(
                        onPressed: busy ? null : onOpenWanPair,
                        icon: const Icon(Icons.public_rounded, size: 17),
                        label: const Text('跨网配对码'),
                      ),
                    ],
                  ),
                ],
              ),
            )
          else
            Column(
              children: [
                for (var i = 0; i < hosts.length; i++) ...[
                  if (i > 0) Divider(height: 18, color: palette.outline),
                  Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: const SizedBox(
                          width: 72,
                          height: 44,
                          child: DeviceCover(available: true),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              hosts[i].name,
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '${hosts[i].address}:${hosts[i].port}',
                              style: TextStyle(
                                fontSize: 12,
                                color: palette.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton.tonalIcon(
                        onPressed: busy ? null : () => onConnectLan(hosts[i]),
                        icon: const Icon(Icons.cast_connected_rounded, size: 18),
                        label: const Text('配对并连接'),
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
        FailureCategory.streamConnectionFailed => '串流连接失败',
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
                width: 42,
                height: 42,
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
                            padding: const EdgeInsets.all(10),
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
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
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
                        if (session.route != null)
                          FlChip(
                            label: session.route!,
                            icon: session.route!.contains('局域网')
                                ? Icons.lan_rounded
                                : Icons.public_rounded,
                            pink: isStreaming,
                          ),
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
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '两端完整确认码',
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
                            letterSpacing: 1.4,
                            color: palette.ink,
                          ),
                        ),
                      ],
                    ),
                  ),
                  HostCopyButton(
                    text: session.pairingCode!,
                    tooltip: '复制确认码',
                  ),
                ],
              ),
            ),
          ],
          if (isError &&
              session.diagnostic != null &&
              session.diagnostic!.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: palette.paper,
                borderRadius: BorderRadius.circular(FlRadius.sm),
                border: Border.all(color: palette.outline),
              ),
              child: Row(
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
                    text:
                        '${_failureBadge(session.failureCategory)}\n${session.errorMessage ?? ""}\n${session.diagnostic ?? ""}',
                    tooltip: '复制诊断信息',
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (isStreaming)
                FilledButton.icon(
                  key: const ValueKey<String>('focus-player'),
                  onPressed: () =>
                      unawaited(controller.clientFocusPlayer()),
                  icon: const Icon(Icons.open_in_new_rounded, size: 18),
                  label: const Text('回到串流窗口'),
                ),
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

class _ConnectNewDialog extends StatefulWidget {
  const _ConnectNewDialog({required this.initial});
  final _ConnectMethod initial;

  @override
  State<_ConnectNewDialog> createState() => _ConnectNewDialogState();
}

class _ConnectNewDialogState extends State<_ConnectNewDialog> {
  final _codeController = TextEditingController();
  final _ipController = TextEditingController();
  final _portController = TextEditingController();
  final _portField = GlobalKey<FormFieldState<String>>();
  late _ConnectMethod _method = widget.initial;
  String? _error;

  @override
  void dispose() {
    _codeController.dispose();
    _ipController.dispose();
    _portController.dispose();
    super.dispose();
  }

  void _submit() {
    if (_method == _ConnectMethod.wanCode) {
      final raw = _codeController.text.trim();
      if (raw.isEmpty) {
        setState(() => _error = '请输入被控电脑生成的 8 位临时配对码。');
        return;
      }
      Navigator.pop(context, (_ConnectMethod.wanCode, raw, null));
    } else {
      final ip = _ipController.text.trim();
      if (ip.isEmpty) {
        setState(() => _error = '请输入被控电脑的局域网 IPv4 地址。');
        return;
      }
      if (!(_portField.currentState?.validate() ?? true)) return;
      final port = int.tryParse(_portController.text.trim());
      Navigator.pop(context, (_ConnectMethod.manualIp, ip, port));
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return FlModalDialog(
      icon: Icons.add_to_queue_rounded,
      title: '连接新电脑',
      subtitle: '支持跨网络配对码直连，或同局域网手动指定 IP',
      maxWidth: 460,
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          key: const ValueKey<String>('connect-new-submit'),
          onPressed: _submit,
          icon: Icon(
            _method == _ConnectMethod.wanCode
                ? Icons.link_rounded
                : Icons.lan_rounded,
            size: 18,
          ),
          label: Text(
            _method == _ConnectMethod.wanCode ? '跨网配对并连接' : '连接局域网电脑',
          ),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SegmentedButton<_ConnectMethod>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment<_ConnectMethod>(
                value: _ConnectMethod.wanCode,
                icon: Icon(Icons.public_rounded, size: 17),
                label: Text('跨网配对码'),
              ),
              ButtonSegment<_ConnectMethod>(
                value: _ConnectMethod.manualIp,
                icon: Icon(Icons.lan_rounded, size: 17),
                label: Text('局域网手动 IP'),
              ),
            ],
            selected: <_ConnectMethod>{_method},
            onSelectionChanged: (sel) => setState(() {
              _method = sel.first;
              _error = null;
            }),
          ),
          const SizedBox(height: 16),
          if (_method == _ConnectMethod.wanCode) ...[
            Text(
              '两台电脑不在同一局域网时，请在被控电脑「本机被控」页面生成 2 分钟有效的 8 位配对码后输入：',
              style: TextStyle(
                fontSize: 13,
                color: palette.muted,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              key: const ValueKey<String>('wan-pair-code-input'),
              controller: _codeController,
              autofocus: true,
              textAlign: TextAlign.center,
              textCapitalization: TextCapitalization.characters,
              style: TextStyle(
                fontFamily: FlTheme.monoFontFamily,
                fontFamilyFallback: FlTheme.monoFontFamilyFallback,
                fontSize: 22,
                fontWeight: FontWeight.w700,
                letterSpacing: 2.0,
                color: palette.ink,
              ),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9A-Za-z\- ]')),
                LengthLimitingTextInputFormatter(11),
              ],
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => _submit(),
              decoration: flInputDecoration(
                context,
                labelText: '被控电脑 8 位配对码',
                hintText: 'AB34-CD56',
              ),
            ),
          ] else ...[
            Text(
              '当自动扫描未发现同局域网电脑时，可直接输入其局域网 IPv4 地址建立直连：',
              style: TextStyle(
                fontSize: 13,
                color: palette.muted,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              key: const ValueKey<String>('manual-ip-input'),
              controller: _ipController,
              autofocus: true,
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => _submit(),
              decoration: flInputDecoration(
                context,
                labelText: '局域网 IPv4 地址',
                hintText: '例如 192.168.1.100',
                prefixIcon: const Icon(Icons.computer_rounded, size: 18),
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              key: _portField,
              controller: _portController,
              validator: (text) {
                final value = text?.trim() ?? '';
                if (value.isEmpty) return null;
                final port = int.tryParse(value);
                return port == null || port < 1032 || port > 65514
                    ? '请输入 1032 至 65514 之间的端口'
                    : null;
              },
              keyboardType: TextInputType.number,
              onFieldSubmitted: (_) => _submit(),
              decoration: flInputDecoration(
                context,
                labelText: '基准端口（留空自动发现）',
                hintText: '默认 47989',
                prefixIcon: const Icon(Icons.numbers_rounded, size: 18),
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(
              _error!,
              style: TextStyle(
                color: palette.danger,
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RenameHostDialog extends StatefulWidget {
  const _RenameHostDialog({required this.initialName});
  final String initialName;

  @override
  State<_RenameHostDialog> createState() => _RenameHostDialogState();
}

class _RenameHostDialogState extends State<_RenameHostDialog> {
  late final _nameController = TextEditingController(text: widget.initialName);
  String? _error;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _nameController.text.trim();
    if (value.isEmpty || value.length > 64) {
      setState(() => _error = '请输入 1 至 64 个字符的设备备注名。');
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return FlModalDialog(
      icon: Icons.edit_rounded,
      title: '重命名设备备注',
      subtitle: '仅保存在本机控制端列表，便于区分多台电脑',
      maxWidth: 420,
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('保存名称'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _nameController,
            autofocus: true,
            maxLength: 64,
            onSubmitted: (_) => _submit(),
            decoration: flInputDecoration(
              context,
              labelText: '设备备注名',
              hintText: '例如 工作室台式机',
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 6),
            Text(
              _error!,
              style: TextStyle(color: palette.danger, fontSize: 12.5),
            ),
          ],
        ],
      ),
    );
  }
}
