import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';

import '../controller.dart';
import '../protocol.dart';
import '../widgets/common.dart';

/// The main dashboard: engine control, LAN address and privacy screen.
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
    final pad = layout.pagePadding;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(pad.left, 4, pad.right, pad.bottom),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (snapshot == null)
                FlEntrance(
                    index: 0, child: _ConnectionCard(controller: controller))
              else
                _Dashboard(
                  controller: controller,
                  snapshot: snapshot,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Dashboard extends StatelessWidget {
  const _Dashboard({required this.controller, required this.snapshot});

  final HostUiController controller;
  final Snapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final lan = _AddressCard(snapshot: snapshot);
    final pair = _WanPairCard(controller: controller, snapshot: snapshot);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FlEntrance(
            index: 0,
            child: _EngineCard(controller: controller, snapshot: snapshot)),
        const SizedBox(height: 22),
        Text('连接方式', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 12),
        FlEntrance(
            index: 1,
            child: LayoutBuilder(builder: (context, constraints) {
              if (constraints.maxWidth < 610 ||
                  MediaQuery.textScalerOf(context).scale(14) > 18) {
                return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [lan, const SizedBox(height: 14), pair]);
              }
              return IntrinsicHeight(
                  child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: lan),
                  const SizedBox(width: 16),
                  Expanded(child: pair),
                ],
              ));
            })),
        const SizedBox(height: 16),
        FlEntrance(
            index: 2,
            child: _PrivacyCard(controller: controller, snapshot: snapshot)),
      ],
    );
  }
}

class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({required this.controller});

  final HostUiController controller;

  @override
  Widget build(BuildContext context) {
    final connecting = controller.link != HostLinkState.offline;
    final canRetry =
        controller.link == HostLinkState.offline && controller.canConnect;
    return FlEmptyState(
      icon: connecting ? Icons.radar_rounded : Icons.link_off_rounded,
      title: connecting ? '正在连接本机服务' : '未连接到本机服务',
      message: controller.linkError ??
          (connecting ? '正在获取本机状态，请稍候。' : '请重新连接。如仍无法连接，请重启 FlashLink。'),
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

class _EngineCard extends StatefulWidget {
  const _EngineCard({required this.controller, required this.snapshot});

  final HostUiController controller;
  final Snapshot snapshot;

  @override
  State<_EngineCard> createState() => _EngineCardState();
}

enum _EngineAction { restart, stop }

class _EngineCardState extends State<_EngineCard> {
  @override
  void dispose() {
    widget.controller.wallpaper.resize(0);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final controller = widget.controller;
    final snapshot = widget.snapshot;
    final state = snapshot.engine.state;
    final color = state == EngineState.online
        ? palette.online
        : engineColor(state, palette);
    final starting = state == EngineState.starting;
    final halted = state == EngineState.stopped || state == EngineState.failed;
    final enabled = snapshot.hostEnabled;
    final title = snapshot.engine.title;
    final background =
        Color.alphaBlend(palette.pink.withValues(alpha: 0.08), palette.surface);
    final showWallpaper = !snapshot.privacy.active && !snapshot.privacy.busy;
    return FlCard(
        child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 540;
          final width = constraints.maxWidth;
          controller.wallpaper.resize(showWallpaper
              ? width * .72 * MediaQuery.devicePixelRatioOf(context)
              : 0);
          return Stack(children: [
            Positioned.fill(
                child: DecoratedBox(
              decoration: BoxDecoration(
                  gradient: LinearGradient(colors: [
                background,
                palette.pinkSoft,
                palette.blueSoft,
              ])),
            )),
            if (showWallpaper)
              Positioned.fill(
                  child: ValueListenableBuilder(
                valueListenable: controller.wallpaper,
                builder: (context, image, _) => image == null
                    ? const SizedBox.shrink()
                    : Stack(fit: StackFit.expand, children: [
                        Padding(
                            padding: EdgeInsets.only(left: width * .28),
                            child: RawImage(
                                image: image,
                                fit: BoxFit.cover,
                                key: const ValueKey('primary-wallpaper'))),
                        DecoratedBox(
                            decoration: BoxDecoration(
                                gradient: LinearGradient(
                          colors: [
                            background,
                            background,
                            background.withValues(alpha: .92),
                            background.withValues(alpha: compact ? .7 : .06)
                          ],
                          stops: [
                            0,
                            .30,
                            compact ? .76 : .49,
                            compact ? 1 : .73
                          ],
                        ))),
                      ]),
              )),
            Padding(
              padding:
                  EdgeInsets.fromLTRB(24, 25, compact ? 24 : width * .49, 20),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Container(
                        width: 16,
                        height: 16,
                        padding: const EdgeInsets.all(3.5),
                        decoration: BoxDecoration(
                            color: color.withValues(alpha: .15),
                            shape: BoxShape.circle),
                        child: DecoratedBox(
                            decoration: BoxDecoration(
                                color: color, shape: BoxShape.circle)),
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                          child: Text(
                              title.isEmpty ? engineLabel(state) : title,
                              style: Theme.of(context).textTheme.titleLarge)),
                    ]),
                    if (snapshot.engine.details.isNotEmpty) ...[
                      const SizedBox(height: 7),
                      Text(snapshot.engine.details,
                          style: TextStyle(
                              fontSize: 13, height: 1.5, color: palette.ink)),
                    ],
                    const SizedBox(height: 16),
                    Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (halted && enabled)
                            FilledButton.icon(
                                onPressed: () =>
                                    unawaited(controller.restartEngine()),
                                icon: const Icon(Icons.play_arrow_rounded,
                                    size: 17),
                                label: const Text('启动引擎')),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                                backgroundColor: palette.surface,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 12)),
                            onPressed: () =>
                                unawaited(controller.requestSnapshot()),
                            icon: const Icon(Icons.refresh_rounded, size: 17),
                            label: const Text('刷新状态'),
                          ),
                          if (enabled && !halted)
                            PopupMenuButton<_EngineAction>(
                              tooltip: '更多引擎操作',
                              enabled: !starting,
                              onSelected: (action) {
                                if (action == _EngineAction.restart) {
                                  unawaited(controller.restartEngine());
                                } else {
                                  unawaited(controller.stopEngine());
                                }
                              },
                              itemBuilder: (context) => const [
                                PopupMenuItem(
                                    value: _EngineAction.restart,
                                    child: Text('重新启动')),
                                PopupMenuItem(
                                    value: _EngineAction.stop,
                                    child: Text('停止引擎')),
                              ],
                              child: Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                    color: palette.surface,
                                    border: Border.all(color: palette.outline),
                                    borderRadius: BorderRadius.circular(10)),
                                child: Icon(Icons.more_horiz_rounded,
                                    size: 19,
                                    color:
                                        starting ? palette.muted : palette.ink),
                              ),
                            ),
                        ]),
                  ]),
            ),
          ]);
        }),
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 11),
            child: Row(children: [
              Expanded(
                  child: Text('允许其他设备连接本机',
                      style: Theme.of(context).textTheme.titleSmall)),
              Switch(
                  activeThumbColor: palette.buttonFg,
                  activeTrackColor: palette.buttonBg,
                  value: enabled,
                  onChanged: starting
                      ? null
                      : (value) => unawaited(controller.setHostEnabled(value))),
            ])),
        if (controller.lan?.warning case final warning?
            when enabled && state == EngineState.online)
          Padding(
              padding: const EdgeInsets.fromLTRB(22, 0, 22, 16),
              child: Row(children: [
                Icon(Icons.warning_amber_rounded,
                    size: 20, color: palette.danger),
                const SizedBox(width: 8),
                Expanded(
                    child:
                        Text(warning, style: TextStyle(color: palette.danger))),
              ])),
      ],
    ));
  }
}

class _MethodTitle extends StatelessWidget {
  const _MethodTitle(this.icon, this.title, this.hint);
  final IconData icon;
  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) => Row(children: [
        HostIcon(icon),
        const SizedBox(width: 12),
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(hint,
              style: TextStyle(
                  fontSize: 12.5,
                  height: 1.45,
                  color: FlPalette.of(context).muted)),
        ])),
      ]);
}

class _ConnectionValue extends StatelessWidget {
  const _ConnectionValue(this.value, this.tooltip);
  final String value;
  final String tooltip;

  @override
  Widget build(BuildContext context) => Row(children: [
        Expanded(
            child: SelectableText(value,
                style: TextStyle(
                  fontFamily: FlTheme.monoFontFamily,
                  fontFamilyFallback: FlTheme.monoFontFamilyFallback,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: FlPalette.of(context).ink,
                ))),
        HostCopyButton(text: value, tooltip: tooltip),
      ]);
}

class _AddressCard extends StatelessWidget {
  const _AddressCard({required this.snapshot});
  final Snapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final online =
        snapshot.hostEnabled && snapshot.engine.state == EngineState.online;
    final endpoint = online && snapshot.port != null ? snapshot.endpoint : null;
    return FlCard(
      padding: const EdgeInsets.fromLTRB(20, 20, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          const _MethodTitle(Icons.lan_outlined, '局域网直连', '同一局域网内可输入此地址连接'),
          const SizedBox(height: 14),
          if (endpoint != null)
            _ConnectionValue(endpoint, '复制地址与端口')
          else
            Text(online ? '暂未获取到局域网地址' : '主机就绪后显示地址和端口',
                style: TextStyle(color: FlPalette.of(context).muted)),
        ],
      ),
    );
  }
}

class _WanPairCard extends StatelessWidget {
  const _WanPairCard({required this.controller, required this.snapshot});
  final HostUiController controller;
  final Snapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final online =
        snapshot.hostEnabled && snapshot.engine.state == EngineState.online;
    final pair = online ? snapshot.wanPair : null;
    return FlCard(
      padding: const EdgeInsets.fromLTRB(20, 20, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          const _MethodTitle(
              Icons.public_rounded, '跨网配对', 'Windows / Android · 2 分钟内限用一次'),
          const SizedBox(height: 14),
          if (pair == null)
            FilledButton.icon(
              onPressed: online
                  ? () => unawaited(controller.generateWanPairCode())
                  : null,
              icon: const Icon(Icons.key_rounded, size: 18),
              label: const Text('生成配对码'),
            )
          else ...[
            if (pair.code.isNotEmpty) _ConnectionValue(pair.code, '复制跨网配对码'),
            Row(children: [
              Expanded(
                  child: Text(
                      pair.code.isEmpty
                          ? pair.status
                          : '${pair.status} · 剩余 ${pair.expiresInSecs} 秒',
                      style: TextStyle(fontSize: 12.5, color: palette.muted))),
              TextButton(
                  onPressed: () => unawaited(controller.cancelWanPairCode()),
                  child: const Text('取消配对')),
            ]),
          ],
        ],
      ),
    );
  }
}

class _PrivacyCard extends StatefulWidget {
  const _PrivacyCard({required this.controller, required this.snapshot});

  final HostUiController controller;
  final Snapshot snapshot;

  @override
  State<_PrivacyCard> createState() => _PrivacyCardState();
}

class _PrivacyCardState extends State<_PrivacyCard> {
  bool _expanded = false;
  HostUiController get controller => widget.controller;
  Snapshot get snapshot => widget.snapshot;

  Future<void> _confirmRestore(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('恢复实体屏？'),
        content: const Text('继续后，旁人将能在这台电脑的实体屏上看到 Windows 桌面。'),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确认恢复'),
          ),
        ],
      ),
    );
    if (confirmed == true) await controller.restoreDisplay();
  }

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final privacy = snapshot.privacy;
    final engineReady = snapshot.engine.state.isRunning;
    final needsSetup = privacy.control == PrivacyControl.install;
    final canToggle =
        engineReady && !privacy.busy && (privacy.active || privacy.canEnable);
    final status = privacy.active
        ? '已开启 · 桌面仅推送到远程设备'
        : !engineReady
            ? '引擎未运行'
            : privacy.busy
                ? '正在处理…'
                : needsSetup
                    ? '需要准备防窥组件'
                    : privacy.canEnable
                        ? '当前会话可开启'
                        : '连接支持防窥的设备后可开启';
    final details = <String>{
      if (!privacy.active && privacy.condition != null) privacy.condition!,
      if (privacy.message.isNotEmpty) privacy.message,
    };
    final canRestore = snapshot.engine.state != EngineState.online;
    return FlCard(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: _MethodTitle(Icons.shield_outlined, '防窥虚拟屏', status)),
          IconButton(
            tooltip: _expanded ? '收起防窥说明' : '查看防窥说明',
            isSelected: _expanded,
            onPressed: () => setState(() => _expanded = !_expanded),
            icon: const Icon(Icons.info_outline_rounded, size: 18),
          ),
          if (needsSetup)
            TextButton(
                onPressed: engineReady
                    ? () => unawaited(controller.togglePrivacy())
                    : null,
                child: const Text('准备防窥组件'))
          else
            Tooltip(
              message: canToggle ? '开启或关闭防窥虚拟屏' : (privacy.condition ?? status),
              child: Semantics(
                label: '防窥虚拟屏开关',
                child: Switch(
                  activeThumbColor: palette.buttonFg,
                  activeTrackColor: palette.buttonBg,
                  key: const ValueKey<String>('privacy-toggle'),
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
        ]),
        if (_expanded ||
            canRestore ||
            privacy.active ||
            privacy.busy ||
            privacy.message.isNotEmpty && privacy.message != privacy.condition)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
                details.isEmpty ? '开启后，桌面只显示在已连接的远程设备上。' : details.join('\n'),
                style: TextStyle(
                    color: palette.muted, fontSize: 12.5, height: 1.5)),
          ),
        if (canRestore || _expanded)
          Tooltip(
            message: '引擎停止后可在本机恢复实体屏',
            child: TextButton.icon(
              onPressed: canRestore ? () => _confirmRestore(context) : null,
              icon: const Icon(Icons.monitor_rounded, size: 18),
              label: const Text('恢复实体屏'),
            ),
          ),
      ]),
    );
  }
}
