import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'controller.dart';
import 'pages/console_page.dart';
import 'pages/devices_page.dart';
import 'pages/logs_page.dart';
import 'pages/update_page.dart';
import 'protocol.dart';
import 'widgets/common.dart';

/// The root application widget. Injected controller keeps this testable.
class FlashLinkHostApp extends StatefulWidget {
  const FlashLinkHostApp({
    super.key,
    required this.controller,
    this.autoConnect = false,
  });

  final HostUiController controller;

  /// Whether to open the bridge as soon as the app starts.
  final bool autoConnect;

  @override
  State<FlashLinkHostApp> createState() => _FlashLinkHostAppState();
}

class _FlashLinkHostAppState extends State<FlashLinkHostApp> {
  @override
  void initState() {
    super.initState();
    if (widget.autoConnect) {
      unawaited(widget.controller.start());
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'FlashLink 主机',
        debugShowCheckedModeBanner: false,
        theme: FlTheme.light(),
        darkTheme: FlTheme.dark(),
        themeMode: ThemeMode.system,
        home: HostHome(controller: widget.controller),
      );
}

/// Navigation destinations shown in the left rail.
class _RailItem {
  const _RailItem(this.page, this.icon, this.selectedIcon, this.label);

  final HostPage page;
  final IconData icon;
  final IconData selectedIcon;
  final String label;
}

const List<_RailItem> _railItems = [
  _RailItem(
    HostPage.console,
    Icons.dashboard_outlined,
    Icons.dashboard_rounded,
    '主控台',
  ),
  _RailItem(
    HostPage.devices,
    Icons.devices_outlined,
    Icons.devices_rounded,
    '已授权设备',
  ),
  _RailItem(
    HostPage.update,
    Icons.system_update_alt_outlined,
    Icons.system_update_alt_rounded,
    '更新中心',
  ),
  _RailItem(
    HostPage.logs,
    Icons.article_outlined,
    Icons.article_rounded,
    '日志与许可',
  ),
];

/// The window shell: navigation rail, active page, consent and offer modals.
class HostHome extends StatefulWidget {
  const HostHome({super.key, required this.controller});

  final HostUiController controller;

  @override
  State<HostHome> createState() => _HostHomeState();
}

class _HostHomeState extends State<HostHome> {
  var _seenNotice = 0;

  @override
  void initState() {
    super.initState();
    _seenNotice = widget.controller.notice?.seq ?? 0;
    widget.controller.addListener(_handleControllerChange);
  }

  @override
  void didUpdateWidget(covariant HostHome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChange);
      _seenNotice = widget.controller.notice?.seq ?? 0;
      widget.controller.addListener(_handleControllerChange);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleControllerChange);
    super.dispose();
  }

  void _handleControllerChange() {
    final notice = widget.controller.notice;
    if (!mounted || notice == null || notice.seq == _seenNotice) return;
    _seenNotice = notice.seq;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            backgroundColor:
                notice.isError ? Theme.of(context).colorScheme.error : null,
            content: Text(notice.message),
          ),
        );
    });
  }

  Widget _page(HostUiController controller, FlLayout layout) =>
      AnimatedSwitcher(
        duration: FlMotion.of(context, FlMotion.medium),
        switchInCurve: FlMotion.standard,
        switchOutCurve: FlMotion.standard,
        child: KeyedSubtree(
          key: ValueKey<HostPage>(controller.page),
          child: switch (controller.page) {
            HostPage.console =>
              ConsolePage(controller: controller, layout: layout),
            HostPage.devices =>
              DevicesPage(controller: controller, layout: layout),
            HostPage.update =>
              UpdatePage(controller: controller, layout: layout),
            HostPage.logs => LogsPage(controller: controller, layout: layout),
          },
        ),
      );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) => _buildShell(context),
      );

  Widget _buildShell(BuildContext context) {
    final controller = widget.controller;
    final consent = controller.consent;
    final offer = controller.offer;
    final palette = FlPalette.of(context);
    return Scaffold(
      backgroundColor: palette.paper,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final layout = FlLayout.forWidth(constraints.maxWidth);
          final extended = constraints.maxWidth >= 1000;
          return Stack(
            children: [
              Positioned.fill(
                child: Row(
                  children: [
                    _HostRail(
                      controller: controller,
                      extended: extended,
                    ),
                    Expanded(
                      child: SafeArea(
                        child: _page(controller, layout),
                      ),
                    ),
                  ],
                ),
              ),
              if (consent != null)
                ConsentOverlay(controller: controller, consent: consent)
              else if (offer != null)
                OfferOverlay(controller: controller, offer: offer),
            ],
          );
        },
      ),
    );
  }
}

class _HostRail extends StatelessWidget {
  const _HostRail({required this.controller, required this.extended});

  final HostUiController controller;
  final bool extended;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return Container(
      width: extended ? 236 : 76,
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border(right: BorderSide(color: palette.outline)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              extended ? 18 : 16,
              22,
              extended ? 16 : 16,
              20,
            ),
            child: Row(
              children: [
                const FlBrandMark(size: 34),
                if (extended) ...[
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'FlashLink',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: palette.ink,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '主机控制台',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: palette.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          for (final item in _railItems)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              child: _RailButton(
                item: item,
                selected: controller.page == item.page,
                extended: extended,
                onTap: () => controller.selectPage(item.page),
              ),
            ),
          const Spacer(),
          _RailStatus(controller: controller, extended: extended),
          Padding(
            padding: EdgeInsets.fromLTRB(
              extended ? 18 : 0,
              14,
              extended ? 18 : 0,
              18,
            ),
            child: extended
                ? Row(
                    children: [
                      Icon(
                        Icons.lock_outline_rounded,
                        size: 13,
                        color: palette.muted,
                      ),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          '版本 ${controller.snapshot?.hostVersion ?? '—'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: palette.muted,
                          ),
                        ),
                      ),
                    ],
                  )
                : const SizedBox(height: 4),
          ),
        ],
      ),
    );
  }
}

class _RailButton extends StatelessWidget {
  const _RailButton({
    required this.item,
    required this.selected,
    required this.extended,
    required this.onTap,
  });

  final _RailItem item;
  final bool selected;
  final bool extended;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return Semantics(
      button: true,
      selected: selected,
      label: item.label,
      child: Tooltip(
        message: item.label,
        child: Material(
          color: selected ? palette.pinkSoft : Colors.transparent,
          animationDuration: FlMotion.of(context, FlMotion.quick),
          borderRadius: BorderRadius.circular(FlRadius.sm),
          child: InkWell(
            key: ValueKey<String>('nav-${item.page.name}'),
            borderRadius: BorderRadius.circular(FlRadius.sm),
            onTap: onTap,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: extended ? 12 : 0,
                vertical: 11,
              ),
              child: Row(
                mainAxisAlignment: extended
                    ? MainAxisAlignment.start
                    : MainAxisAlignment.center,
                children: [
                  Icon(
                    selected ? item.selectedIcon : item.icon,
                    size: 21,
                    color: selected ? palette.pink : palette.muted,
                  ),
                  if (extended) ...[
                    const SizedBox(width: 11),
                    Expanded(
                      child: Text(
                        item.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                          color: selected ? palette.ink : palette.muted,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RailStatus extends StatelessWidget {
  const _RailStatus({required this.controller, required this.extended});

  final HostUiController controller;
  final bool extended;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final snapshot = controller.snapshot;
    final (label, color) = snapshot == null
        ? controller.link == HostLinkState.connecting
            ? ('正在连接', palette.blue)
            : ('未连接', palette.offline)
        : (engineLabel(snapshot.engine.state),
            engineColor(snapshot.engine.state, palette));
    return Tooltip(
      message: '引擎状态：$label',
      child: Container(
        margin: EdgeInsets.symmetric(horizontal: extended ? 14 : 12),
        padding: EdgeInsets.symmetric(
          horizontal: extended ? 12 : 0,
          vertical: 11,
        ),
        decoration: BoxDecoration(
          color: palette.paper,
          borderRadius: BorderRadius.circular(FlRadius.sm),
          border: Border.all(color: palette.outline),
        ),
        child: Row(
          mainAxisAlignment: extended
              ? MainAxisAlignment.start
              : MainAxisAlignment.center,
          children: [
            AnimatedContainer(
              duration: FlMotion.of(context, FlMotion.medium),
              width: 8,
              height: 8,
              decoration: BoxDecoration(shape: BoxShape.circle, color: color),
            ),
            if (extended) ...[
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: palette.ink,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _OverlayHeader extends StatelessWidget {
  const _OverlayHeader({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [palette.pink, palette.blue],
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white.withValues(alpha: .22),
            ),
            child: Icon(icon, color: Colors.white, size: 24),
          ),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: .88),
                    fontSize: 12.5,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Blocks the app until the user answers a pairing request.
class ConsentOverlay extends StatelessWidget {
  const ConsentOverlay({
    super.key,
    required this.controller,
    required this.consent,
  });

  final HostUiController controller;
  final ConsentRequest consent;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final busy = controller.consentAnswering;
    final name = consent.name.isEmpty ? '未知设备' : consent.name;
    void allow() {
      if (!busy) unawaited(controller.respondConsent(consent.id, true));
    }

    void deny() {
      if (!busy) unawaited(controller.respondConsent(consent.id, false));
    }

    return Positioned.fill(
      child: Stack(
        children: [
          ModalBarrier(
            dismissible: false,
            color: palette.ink.withValues(alpha: .45),
          ),
          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 470),
                child: CallbackShortcuts(
                  bindings: <ShortcutActivator, VoidCallback>{
                    const SingleActivator(LogicalKeyboardKey.enter): allow,
                    const SingleActivator(LogicalKeyboardKey.numpadEnter): allow,
                    const SingleActivator(LogicalKeyboardKey.escape): deny,
                  },
                  child: FocusScope(
                    autofocus: true,
                    child: Semantics(
                      scopesRoute: true,
                      explicitChildNodes: true,
                      label: '首次连接请求',
                      child: Material(
                        elevation: 18,
                        color: palette.surface,
                        surfaceTintColor: Colors.transparent,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(FlRadius.lg),
                          side: BorderSide(color: palette.outline),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _OverlayHeader(
                              icon: Icons.phonelink_lock_rounded,
                              title: '首次连接请求',
                              subtitle: '来自新的手机或平板',
                            ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(22, 18, 22, 20),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    '$name 请求连接这台电脑。请确认两台设备上的配对码一致后再允许。',
                                    style: TextStyle(
                                      color: palette.ink,
                                      height: 1.55,
                                    ),
                                  ),
                                  const SizedBox(height: 16),
                                  _ConsentRow(
                                    icon: Icons.smartphone_rounded,
                                    label: '设备名称',
                                    value: name,
                                  ),
                                  const SizedBox(height: 8),
                                  _ConsentRow(
                                    icon: Icons.lan_rounded,
                                    label: '设备地址',
                                    value: consent.address.isEmpty
                                        ? '未知'
                                        : consent.address,
                                  ),
                                  const SizedBox(height: 14),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                      vertical: 14,
                                    ),
                                    decoration: BoxDecoration(
                                      color: palette.blueSoft,
                                      borderRadius:
                                          BorderRadius.circular(FlRadius.md),
                                    ),
                                    child: Column(
                                      children: [
                                        Text(
                                          '配对码',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: palette.muted,
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        SelectableText(
                                          consent.code,
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            fontFamily: 'Consolas',
                                            fontSize: 30,
                                            letterSpacing: 7,
                                            fontWeight: FontWeight.w700,
                                            color: palette.ink,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(height: 18),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: OutlinedButton(
                                          key: const ValueKey<String>(
                                              'consent-deny'),
                                          onPressed: busy ? null : deny,
                                          child: const Text('拒绝'),
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: FilledButton(
                                          key: const ValueKey<String>(
                                              'consent-allow'),
                                          onPressed: busy ? null : allow,
                                          child: Text(busy ? '正在处理…' : '允许连接'),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    'Enter 允许 · Esc 拒绝',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: palette.muted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConsentRow extends StatelessWidget {
  const _ConsentRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return Row(
      children: [
        Icon(icon, size: 16, color: palette.muted),
        const SizedBox(width: 7),
        Text(
          label,
          style: TextStyle(fontSize: 12.5, color: palette.muted),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: palette.ink,
            ),
          ),
        ),
      ],
    );
  }
}

/// Presents an available update and asks whether to install it now.
class OfferOverlay extends StatelessWidget {
  const OfferOverlay({
    super.key,
    required this.controller,
    required this.offer,
  });

  final HostUiController controller;
  final OfferInfo offer;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    void later() => unawaited(controller.respondUpdate(false));
    void accept() => unawaited(controller.respondUpdate(true));
    final currentVersion = controller.snapshot?.hostVersion;

    return Positioned.fill(
      child: Stack(
        children: [
          ModalBarrier(
            dismissible: false,
            color: palette.ink.withValues(alpha: .42),
          ),
          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 500),
                child: CallbackShortcuts(
                  bindings: <ShortcutActivator, VoidCallback>{
                    const SingleActivator(LogicalKeyboardKey.escape): later,
                  },
                  child: FocusScope(
                    autofocus: true,
                    child: Semantics(
                      scopesRoute: true,
                      explicitChildNodes: true,
                      label: '发现新版本',
                      child: Material(
                        elevation: 18,
                        color: palette.surface,
                        surfaceTintColor: Colors.transparent,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(FlRadius.lg),
                          side: BorderSide(color: palette.outline),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _OverlayHeader(
                              icon: Icons.new_releases_rounded,
                              title: '发现新版本 ${offer.version}',
                              subtitle: offer.from.isEmpty
                                  ? '来自官方更新通道'
                                  : '来自 ${offer.from}',
                            ),
                            Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(22, 18, 22, 20),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    currentVersion == null
                                        ? '更新包将由主机下载并在完成后安装。'
                                        : '当前版本 $currentVersion → ${offer.version}',
                                    style: TextStyle(
                                      color: palette.ink,
                                      height: 1.5,
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  Container(
                                    constraints:
                                        const BoxConstraints(maxHeight: 220),
                                    width: double.infinity,
                                    padding: const EdgeInsets.all(14),
                                    decoration: BoxDecoration(
                                      color: palette.paper,
                                      borderRadius: BorderRadius.circular(
                                          FlRadius.sm),
                                      border:
                                          Border.all(color: palette.outline),
                                    ),
                                    child: SingleChildScrollView(
                                      primary: false,
                                      child: SelectableText(
                                        offer.notes.isEmpty
                                            ? '本次更新没有提供额外的说明。'
                                            : offer.notes,
                                        style: TextStyle(
                                          fontSize: 13,
                                          height: 1.6,
                                          color: palette.ink,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 18),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: OutlinedButton(
                                          key: const ValueKey<String>(
                                              'offer-later'),
                                          onPressed: later,
                                          child: const Text('稍后提醒'),
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: FilledButton.icon(
                                          key: const ValueKey<String>(
                                              'offer-accept'),
                                          onPressed: accept,
                                          icon: const Icon(
                                            Icons.download_rounded,
                                            size: 19,
                                          ),
                                          label: const Text('立即更新'),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
