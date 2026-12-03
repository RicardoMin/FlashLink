import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';

import '../controller.dart';
import '../protocol.dart';
import '../widgets/common.dart';

/// The main dashboard: engine, privacy screen, address and quick tools.
class ConsolePage extends StatelessWidget {
  const ConsolePage({
    super.key,
    required this.controller,
    required this.layout,
  });

  final HostUiController controller;
  final FlLayout layout;

  static const double _maxWidth = 1180;

  @override
  Widget build(BuildContext context) {
    final snapshot = controller.snapshot;
    return SingleChildScrollView(
      padding: layout.pagePadding,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FlEntrance(
                index: 0,
                child: HostPageHeader(
                  title: '主机控制台',
                  subtitle: '管理串流引擎、防窥虚拟屏与局域网连接。',
                  trailing: [
                    if (snapshot != null) ...[
                      FlChip(
                        label: snapshot.hostName.isEmpty
                            ? '本机'
                            : snapshot.hostName,
                        icon: Icons.computer_rounded,
                      ),
                      const SizedBox(width: 8),
                    ],
                    HostLinkChip(state: controller.link),
                  ],
                ),
              ),
              const SizedBox(height: FlSpace.xl),
              if (snapshot == null)
                FlEntrance(index: 1, child: _ConnectionCard(controller: controller))
              else
                _Dashboard(
                  controller: controller,
                  snapshot: snapshot,
                  layout: layout,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Dashboard extends StatelessWidget {
  const _Dashboard({
    required this.controller,
    required this.snapshot,
    required this.layout,
  });

  final HostUiController controller;
  final Snapshot snapshot;
  final FlLayout layout;

  @override
  Widget build(BuildContext context) {
    final engine = FlEntrance(
      index: 1,
      child: _EngineCard(controller: controller, snapshot: snapshot),
    );
    final privacy = FlEntrance(
      index: 3,
      child: _PrivacyCard(controller: controller, snapshot: snapshot),
    );
    final address = FlEntrance(
      index: 2,
      child: _AddressCard(snapshot: snapshot),
    );
    final tools = FlEntrance(
      index: 4,
      child: _ToolsCard(controller: controller, snapshot: snapshot),
    );

    if (layout != FlLayout.expanded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          engine,
          const SizedBox(height: FlSpace.lg),
          address,
          const SizedBox(height: FlSpace.lg),
          privacy,
          const SizedBox(height: FlSpace.lg),
          tools,
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          flex: 3,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              engine,
              const SizedBox(height: FlSpace.lg),
              privacy,
            ],
          ),
        ),
        const SizedBox(width: FlSpace.lg),
        Expanded(
          flex: 2,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              address,
              const SizedBox(height: FlSpace.lg),
              tools,
            ],
          ),
        ),
      ],
    );
  }
}

class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({required this.controller});

  final HostUiController controller;

  @override
  Widget build(BuildContext context) {
    final connecting = controller.link == HostLinkState.connecting;
    final canRetry = controller.link == HostLinkState.offline &&
        controller.canConnect;
    return FlEmptyState(
      icon: connecting ? Icons.radar_rounded : Icons.link_off_rounded,
      title: connecting ? '正在连接主机' : '未连接到主机',
      message: controller.linkError ??
          '界面正在通过本地回环端口与主机建立安全连接，请稍候。',
      busy: connecting,
      action: canRetry
          ? FilledButton.icon(
              onPressed: () => unawaited(controller.start()),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重新连接'),
            )
          : null,
    );
  }
}

class _EngineLamp extends StatelessWidget {
  const _EngineLamp({
    required this.state,
    required this.color,
    required this.reduced,
  });

  final EngineState state;
  final Color color;
  final bool reduced;

  @override
  Widget build(BuildContext context) {
    if (state == EngineState.starting && !reduced) {
      return Semantics(
        label: '引擎状态：正在启动',
        child: SizedBox(
          width: 46,
          height: 46,
          child: Padding(
            padding: const EdgeInsets.all(7),
            child: CircularProgressIndicator(strokeWidth: 3, color: color),
          ),
        ),
      );
    }
    return Semantics(
      label: '引擎状态：${engineLabel(state)}',
      child: AnimatedContainer(
        duration: FlMotion.of(context, FlMotion.medium),
        width: 46,
        height: 46,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color.withValues(alpha: .12),
          border: Border.all(color: color.withValues(alpha: .3)),
        ),
        child: Icon(engineIcon(state), color: color, size: 24),
      ),
    );
  }
}

class _EngineCard extends StatelessWidget {
  const _EngineCard({required this.controller, required this.snapshot});

  final HostUiController controller;
  final Snapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final state = snapshot.engine.state;
    final color = engineColor(state, palette);
    final starting = state == EngineState.starting;
    final halted = state == EngineState.stopped || state == EngineState.failed;
    return FlCard(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _EngineLamp(
                state: state,
                color: color,
                reduced: FlMotion.reduced(context),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      snapshot.engine.title.isEmpty
                          ? engineLabel(state)
                          : snapshot.engine.title,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 5),
                    Text(
                      snapshot.engine.details,
                      style: TextStyle(color: palette.muted, height: 1.5),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              HostEnginePill(state: state),
            ],
          ),
          const SizedBox(height: 20),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              Tooltip(
                message: starting
                    ? '引擎正在启动，请稍候'
                    : halted
                        ? '启动串流引擎'
                        : '重新启动串流引擎',
                child: FilledButton.icon(
                  onPressed:
                      starting ? null : () => unawaited(controller.restartEngine()),
                  icon: Icon(
                    halted
                        ? Icons.play_arrow_rounded
                        : Icons.restart_alt_rounded,
                    size: 19,
                  ),
                  label: Text(halted ? '启动引擎' : '重新启动'),
                ),
              ),
              Tooltip(
                message: '停止串流引擎并断开已连接的设备',
                child: OutlinedButton.icon(
                  onPressed: state == EngineState.stopped || starting
                      ? null
                      : () => unawaited(controller.stopEngine()),
                  icon: const Icon(Icons.stop_rounded, size: 18),
                  label: const Text('停止引擎'),
                ),
              ),
              Tooltip(
                message: '向主机请求最新状态',
                child: TextButton.icon(
                  onPressed: () => unawaited(controller.requestSnapshot()),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('刷新状态'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AddressCard extends StatelessWidget {
  const _AddressCard({required this.snapshot});

  final Snapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final endpoint = snapshot.endpoint;
    return FlCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const FlIconBadge(Icons.lan_rounded, pink: true),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  '局域网地址',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              if (endpoint != null)
                HostCopyButton(
                  text: endpoint,
                  tooltip: '复制地址与端口',
                ),
            ],
          ),
          const SizedBox(height: 14),
          if (endpoint == null)
            Text(
              '主机上线后显示连接地址。',
              style: TextStyle(color: palette.muted, height: 1.5),
            )
          else
            SelectableText(
              endpoint,
              style: TextStyle(
                fontFamily: 'Consolas',
                fontSize: 23,
                fontWeight: FontWeight.w700,
                letterSpacing: .4,
                color: palette.ink,
              ),
            ),
          const SizedBox(height: 10),
          Text(
            '让手机或平板连接同一网络后，在设备列表中选择这台电脑。',
            style: TextStyle(
              fontSize: 12.5,
              color: palette.muted,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}

class _PrivacyCard extends StatelessWidget {
  const _PrivacyCard({required this.controller, required this.snapshot});

  final HostUiController controller;
  final Snapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final privacy = snapshot.privacy;
    final canToggle = snapshot.engine.state.isRunning && !privacy.busy;
    return FlCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              FlIconBadge(
                Icons.visibility_off_rounded,
                pink: privacy.active,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '防窥虚拟屏',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      privacy.active ? '已开启 · 桌面仅推送到远程设备' : '未开启',
                      style: TextStyle(fontSize: 12.5, color: palette.muted),
                    ),
                  ],
                ),
              ),
              Tooltip(
                message: canToggle
                    ? '开启或关闭防窥虚拟屏'
                    : '串流引擎就绪后才能切换防窥模式',
                child: Semantics(
                  label: '防窥虚拟屏开关',
                  child: Switch(
                    value: privacy.active,
                    onChanged: canToggle
                        ? (value) {
                            if (value != privacy.active) {
                              unawaited(controller.togglePrivacy());
                            }
                          }
                        : null,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            privacy.message.isEmpty
                ? '开启后，桌面只显示在已连接的远程设备上。'
                : privacy.message,
            style: TextStyle(color: palette.muted, height: 1.5),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: Tooltip(
              message: '先在主机上恢复物理显示；引擎在线时会被拒绝',
              child: TextButton.icon(
                onPressed: () => unawaited(controller.restoreDisplay()),
                icon: const Icon(Icons.monitor_rounded, size: 18),
                label: const Text('恢复实体屏'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolsCard extends StatelessWidget {
  const _ToolsCard({required this.controller, required this.snapshot});

  final HostUiController controller;
  final Snapshot snapshot;

  @override
  Widget build(BuildContext context) {
    return FlCard(
      padding: const EdgeInsets.all(17),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 11),
            child: Text(
              '快捷工具',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              const gap = 10.0;
              final width = (constraints.maxWidth - gap) / 2;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  SizedBox(
                    width: width,
                    child: HostToolTile(
                      icon: Icons.shield_outlined,
                      title: '防火墙规则',
                      subtitle: snapshot.firewallAvailable
                          ? '放行专用网络与串流端口'
                          : '主机就绪后可配置',
                      busy: snapshot.firewallBusy,
                      onTap: snapshot.firewallAvailable && !snapshot.firewallBusy
                          ? () => unawaited(controller.configureFirewall())
                          : null,
                    ),
                  ),
                  SizedBox(
                    width: width,
                    child: HostToolTile(
                      icon: Icons.description_outlined,
                      title: '导出测试报告',
                      subtitle: snapshot.reportBusy ? '正在收集信息' : '收集日志与系统信息',
                      busy: snapshot.reportBusy,
                      onTap: snapshot.reportBusy
                          ? null
                          : () => unawaited(controller.exportReport()),
                    ),
                  ),
                  SizedBox(
                    width: width,
                    child: HostToolTile(
                      icon: Icons.system_update_alt_rounded,
                      title: '检查更新',
                      subtitle: '获取最新主机版本',
                      onTap: () => unawaited(controller.checkUpdate()),
                    ),
                  ),
                  SizedBox(
                    width: width,
                    child: HostToolTile(
                      icon: Icons.article_outlined,
                      title: '日志与许可',
                      subtitle: '运行日志与开源声明',
                      pink: true,
                      onTap: () => controller.selectPage(HostPage.logs),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
