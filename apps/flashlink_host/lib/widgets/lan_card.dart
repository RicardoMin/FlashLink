import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';

import '../protocol.dart';

/// Optional network guidance on the installation completion page.
class LanCard extends StatefulWidget {
  const LanCard({
    super.key,
    required this.status,
    required this.changing,
    required this.onSkip,
    required this.onCheck,
    required this.onMakePrivate,
  });

  final LanStatus status;
  final bool changing;
  final VoidCallback onSkip, onCheck;
  final Future<void> Function(String token) onMakePrivate;

  @override
  State<LanCard> createState() => _LanCardState();
}

class _LanCardState extends State<LanCard> {
  bool _expanded = false;
  LanStatus get status => widget.status;
  bool get _busy => status.busy || widget.changing;

  bool get _canCollapse =>
      !widget.changing &&
      status.error.isEmpty &&
      (status.busy && status.profiles.isEmpty ||
          status.profiles.isNotEmpty &&
              status.profiles.every((p) => p.category == 'private') &&
              status.firewall == 'ready');

  Future<void> _confirm(LanProfile profile) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('将此网络设为专用？'),
        content: Text(
          '${profile.name}\n${profile.adapter}  ·  ${profile.address}\n\n'
          '仅在你信任的家庭或办公网络上使用。请勿更改酒店、机场等公共网络。\n\n'
          '此设置会影响整个 Windows 系统，其他应用的专用网络防火墙规则也可能生效。'
          '继续后，请在 Windows 用户账户控制 (UAC) 窗口中确认管理员授权。',
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认更改'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // The network may have changed while the confirmation was visible.
    if (_busy ||
        !status.profiles
            .any((p) => p.canMakePrivate && p.token == profile.token)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('网络状态已更新，请核对后重试。')),
      );
      return;
    }
    await widget.onMakePrivate(profile.token);
  }

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final title = Theme.of(context).textTheme.titleMedium;
    final muted = TextStyle(color: palette.muted);
    final alert = TextStyle(color: palette.danger);
    if (_canCollapse && !_expanded) {
      return FlCard(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
        child: Row(children: [
          Icon(status.busy ? Icons.lan_outlined : Icons.check_circle_rounded,
              size: 20, color: status.busy ? palette.muted : palette.online),
          const SizedBox(width: 12),
          Expanded(
              child: Text(status.busy
                  ? '正在检测局域网连接…'
                  : status.message.isNotEmpty
                      ? status.message
                      : '已连接专用网络，防火墙规则已配置。')),
          TextButton(
            onPressed: () => setState(() => _expanded = true),
            child: const Text('查看详情'),
          ),
        ]),
      );
    }
    final firewall = switch (status.firewall) {
      'ready' => '已配置规则，仅放行专用网络的本地子网',
      'missing' => '规则不完整，请在主机设置中配置防火墙',
      'blocked' => '存在阻止规则，请检查 Windows 防火墙或联系管理员',
      _ => '未能确认规则状态',
    };
    return FlCard(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(child: Text('局域网连接检测', style: title)),
            if (_canCollapse)
              TextButton(
                  onPressed: () => setState(() => _expanded = false),
                  child: const Text('收起'))
            else if (!widget.changing)
              TextButton(onPressed: widget.onSkip, child: const Text('暂时跳过')),
            TextButton.icon(
              onPressed: _busy ? null : widget.onCheck,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: Text(widget.changing
                  ? '正在更改…'
                  : status.busy
                      ? '检测中…'
                      : '重新检测'),
            ),
          ]),
          if (status.warning case final warning?) Text(warning, style: alert),
          if (status.error.isNotEmpty) Text(status.error, style: alert),
          if (status.message.isNotEmpty) Text(status.message, style: muted),
          for (final profile in status.profiles) ...[
            Divider(color: palette.outline, height: 18),
            _profile(context, profile),
          ],
          if (!status.busy || status.firewall.isNotEmpty) ...[
            Divider(color: palette.outline, height: 18),
            Text('防火墙 · $firewall', style: muted),
          ],
        ],
      ),
    );
  }

  Widget _profile(BuildContext context, LanProfile profile) {
    final category = switch (profile.category) {
      'public' => '公用网络',
      'private' => '专用网络',
      'domain' => '域网络',
      _ => '类别未知',
    };
    return Row(children: [
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${profile.name}  ·  $category',
              style: Theme.of(context).textTheme.titleSmall),
          Text('${profile.adapter}  ·  ${profile.address}',
              style: TextStyle(color: FlPalette.of(context).muted)),
        ]),
      ),
      if (profile.canMakePrivate)
        FilledButton.tonal(
          onPressed: _busy ? null : () => _confirm(profile),
          child: const Text('设为专用网络'),
        ),
    ]);
  }
}
