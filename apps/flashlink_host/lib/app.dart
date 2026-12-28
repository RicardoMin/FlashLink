import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'controller.dart';
import 'pages/connect_page.dart';
import 'pages/console_page.dart';
import 'pages/devices_page.dart';
import 'pages/settings_page.dart';
import 'protocol.dart';
import 'widgets/common.dart';

/// The root application widget. Injected controller keeps this testable.
class FlashLinkHostApp extends StatefulWidget {
  const FlashLinkHostApp({
    super.key,
    required this.controller,
    this.autoConnect = false,
    this.accent,
  });

  final HostUiController controller;

  /// Whether to open the bridge as soon as the app starts.
  final bool autoConnect;

  /// Optional accent controller for tests; defaults to [flAccent].
  final FlAccentController? accent;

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
  Widget build(BuildContext context) {
    final accentController = widget.accent ?? flAccent;
    return ValueListenableBuilder<FlAccent>(
      valueListenable: accentController,
      builder: (context, accent, _) => MaterialApp(
        title: 'FlashLink',
        debugShowCheckedModeBanner: false,
        theme: FlTheme.light(accent: accent),
        darkTheme: FlTheme.dark(accent: accent),
        themeMode: ThemeMode.system,
        home: HostHome(
          controller: widget.controller,
          accent: accentController,
        ),
      ),
    );
  }
}

/// Visual top-level destinations shown in the left rail.
enum _HostSection { connect, console, devices, settings }

_HostSection _sectionOf(HostPage page) => switch (page) {
      HostPage.connect => _HostSection.connect,
      HostPage.console => _HostSection.console,
      HostPage.devices => _HostSection.devices,
      HostPage.update || HostPage.logs => _HostSection.settings,
    };

/// Navigation destinations shown in the left rail.
class _RailItem {
  const _RailItem(
    this.section,
    this.targetPage,
    this.icon,
    this.selectedIcon,
    this.label,
  );

  final _HostSection section;
  final HostPage targetPage;
  final IconData icon;
  final IconData selectedIcon;
  final String label;
}

const List<_RailItem> _railItems = [
  _RailItem(
    _HostSection.connect,
    HostPage.connect,
    Icons.desktop_windows_outlined,
    Icons.desktop_windows_rounded,
    '远程桌面',
  ),
  _RailItem(
    _HostSection.console,
    HostPage.console,
    Icons.dashboard_outlined,
    Icons.dashboard_rounded,
    '本机被控',
  ),
  _RailItem(
    _HostSection.devices,
    HostPage.devices,
    Icons.devices_outlined,
    Icons.devices_rounded,
    '已授权设备',
  ),
  _RailItem(
    _HostSection.settings,
    HostPage.update,
    Icons.settings_outlined,
    Icons.settings_rounded,
    '设置',
  ),
];

/// The window shell: navigation rail, active page, consent and offer modals.
class HostHome extends StatefulWidget {
  const HostHome({
    super.key,
    required this.controller,
    this.accent,
  });

  final HostUiController controller;
  final FlAccentController? accent;

  @override
  State<HostHome> createState() => _HostHomeState();
}

class _HostHomeState extends State<HostHome> {
  var _seenNotice = 0;
  late HostPage _lastPage;
  var _settingsTab = HostSettingsTab.general;
  (String, bool)? _lastSyncedAppearance;
  bool _wasOnline = false;

  @override
  void initState() {
    super.initState();
    _seenNotice = widget.controller.notice?.seq ?? 0;
    _lastPage = widget.controller.page;
    _syncSettingsTabForPage(_lastPage);
    widget.controller.addListener(_handleControllerChange);
  }

  @override
  void didUpdateWidget(covariant HostHome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChange);
      _seenNotice = widget.controller.notice?.seq ?? 0;
      _lastPage = widget.controller.page;
      _syncSettingsTabForPage(_lastPage);
      widget.controller.addListener(_handleControllerChange);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleControllerChange);
    super.dispose();
  }

  void _syncSettingsTabForPage(HostPage page) {
    if (page == HostPage.logs) {
      _settingsTab = HostSettingsTab.logs;
    } else if (page == HostPage.update &&
        _settingsTab != HostSettingsTab.licenses &&
        _settingsTab != HostSettingsTab.remote) {
      _settingsTab = HostSettingsTab.general;
    }
  }

  void _maybeSyncAppearance(BuildContext context) {
    final online = widget.controller.link == HostLinkState.online;
    if (!online) {
      _wasOnline = false;
      return;
    }
    final accent = (widget.accent ?? flAccent).value.storageKey;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final current = (accent, dark);
    if (_wasOnline && _lastSyncedAppearance == current) return;
    _wasOnline = true;
    _lastSyncedAppearance = current;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
          widget.controller.clientSetAppearance(accent: accent, dark: dark));
    });
  }

  void _handleControllerChange() {
    if (widget.controller.link == HostLinkState.offline) {
      // Dismiss menus and confirmations that belonged to the old service.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.controller.snapshot == null) {
          Navigator.of(context).popUntil((route) => route.isFirst);
        }
      });
    }
    final page = widget.controller.page;
    if (page != _lastPage) {
      _lastPage = page;
      if (page == HostPage.logs) {
        _settingsTab = HostSettingsTab.logs;
      } else if (page == HostPage.update) {
        _settingsTab = HostSettingsTab.general;
      }
    }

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

  void _selectSection(_HostSection section) {
    final controller = widget.controller;
    switch (section) {
      case _HostSection.connect:
        controller.selectPage(HostPage.connect);
      case _HostSection.console:
        controller.selectPage(HostPage.console);
      case _HostSection.devices:
        controller.selectPage(HostPage.devices);
      case _HostSection.settings:
        if (_sectionOf(controller.page) == _HostSection.settings) return;
        controller.selectPage(
          _settingsTab == HostSettingsTab.logs
              ? HostPage.logs
              : HostPage.update,
        );
    }
  }

  Widget _page(HostUiController controller, FlLayout layout) {
    if (controller.snapshot == null) {
      return ConsolePage(controller: controller, layout: layout);
    }
    final section = _sectionOf(controller.page);
    return FlPageSwitcher(
      child: KeyedSubtree(
        key: ValueKey<_HostSection>(section),
        child: switch (section) {
          _HostSection.connect =>
            ConnectPage(controller: controller, layout: layout),
          _HostSection.console =>
            ConsolePage(controller: controller, layout: layout),
          _HostSection.devices =>
            DevicesPage(controller: controller, layout: layout),
          _HostSection.settings => SettingsPage(
              controller: controller,
              layout: layout,
              accent: widget.accent ?? flAccent,
              tab: _settingsTab,
              onTabChanged: (tab) => setState(() => _settingsTab = tab),
            ),
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) => _buildShell(context),
      );

  Widget _buildShell(BuildContext context) {
    _maybeSyncAppearance(context);
    final controller = widget.controller;
    final consent = controller.consent;
    final offer = controller.offer;
    final palette = FlPalette.of(context);
    return Scaffold(
      backgroundColor: palette.paper,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final layout = FlLayout.forWidth(constraints.maxWidth);
          final extended = constraints.maxWidth >= 880;
          return Stack(
            children: [
              Positioned.fill(
                child: ExcludeFocus(
                  excluding: consent != null || offer != null,
                  child: Row(
                    children: [
                      _HostRail(
                        controller: controller,
                        extended: extended,
                        onSelectSection: _selectSection,
                      ),
                      Expanded(
                        child: SafeArea(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _HostHeaderBar(
                                controller: controller,
                                layout: layout,
                              ),
                              Expanded(child: _page(controller, layout)),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (consent != null)
                ConsentOverlay(
                  key: ValueKey(consent.id),
                  controller: controller,
                  consent: consent,
                )
              else if (offer != null)
                OfferOverlay(controller: controller, offer: offer),
            ],
          );
        },
      ),
    );
  }
}

/// Fixed heading shared by each section.
class _HostHeaderBar extends StatelessWidget {
  const _HostHeaderBar({
    required this.controller,
    required this.layout,
  });

  final HostUiController controller;
  final FlLayout layout;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final snapshot = controller.snapshot;
    final section = _sectionOf(controller.page);
    final pad = layout.pagePadding;

    final String title;
    final List<Widget> trailing;

    switch (section) {
      case _HostSection.connect:
        title = '远程桌面';
        trailing = [
          if (snapshot?.client?.session.phase == ClientSessionPhase.streaming)
            const FlChip(
                label: '串流中', icon: Icons.cast_connected_rounded, pink: true),
        ];
      case _HostSection.console:
        title = '本机被控';
        trailing = [
          if (snapshot != null) ...[
            Icon(Icons.desktop_windows_outlined,
                size: 16, color: palette.muted),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 155),
              child: Text(snapshot.hostName.isEmpty ? '本机' : snapshot.hostName,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge),
            ),
            const SizedBox(width: 14),
            SizedBox(
                height: 16,
                child: VerticalDivider(width: 1, color: palette.outline)),
            const SizedBox(width: 14),
          ],
          HostLinkChip(
              state: controller.link == HostLinkState.online && snapshot == null
                  ? HostLinkState.connecting
                  : controller.link),
        ];
      case _HostSection.devices:
        title = '已授权设备';
        trailing = [
          Tooltip(
            message: '刷新设备列表',
            child: IconButton(
              key: const ValueKey<String>('refresh-devices'),
              onPressed: snapshot == null
                  ? null
                  : () => unawaited(controller.listDevices()),
              icon: const Icon(Icons.refresh_rounded),
            ),
          ),
        ];
      case _HostSection.settings:
        title = '设置';
        trailing = [];
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(pad.left, pad.top, pad.right, 8),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: FlEntrance(
                    key: ValueKey<_HostSection>(section),
                    bouncy: false,
                    offset: 6,
                    child: Semantics(
                      header: true,
                      child: Text(
                        title,
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                    ),
                  ),
                ),
                if (trailing.isNotEmpty)
                  Flexible(
                    flex: 2,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                          mainAxisSize: MainAxisSize.min, children: trailing),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HostRail extends StatelessWidget {
  const _HostRail({
    required this.controller,
    required this.extended,
    required this.onSelectSection,
  });

  final HostUiController controller;
  final bool extended;
  final ValueChanged<_HostSection> onSelectSection;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final activeSection = _sectionOf(controller.page);
    return Container(
      width: extended ? 202 : 76,
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border(right: BorderSide(color: palette.outline)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(extended ? 22 : 20, 26, 12, 34),
            child: Row(children: [
              const FlBrandMark(size: 34),
              if (extended) ...[
                const SizedBox(width: 9),
                Flexible(
                    child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('FlashLink',
                      style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          color: palette.ink)),
                )),
              ]
            ]),
          ),
          Expanded(
              child: SingleChildScrollView(
                  child: Column(children: [
            for (final item in _railItems)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
                child: _RailButton(
                  item: item,
                  selected: activeSection == item.section,
                  extended: extended,
                  onTap: () => onSelectSection(item.section),
                ),
              ),
          ]))),
          if (extended && controller.snapshot != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(30, 12, 12, 22),
              child: Text('v${controller.snapshot!.hostVersion}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: palette.muted)),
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
        child: FlPressable(
          child: Material(
            color: selected ? palette.pinkSoft : Colors.transparent,
            animationDuration: FlMotion.of(context, FlMotion.quick),
            borderRadius: BorderRadius.circular(FlRadius.sm),
            child: InkWell(
              key: ValueKey<String>('nav-${item.section.name}'),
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
                    AnimatedScale(
                      scale: selected ? 1.08 : 1.0,
                      duration: FlMotion.of(context, FlMotion.medium),
                      curve: FlMotion.spring,
                      child: Icon(
                        selected ? item.selectedIcon : item.icon,
                        size: 21,
                        color: selected ? palette.actionText : palette.muted,
                      ),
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
                            color:
                                selected ? palette.actionText : palette.muted,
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
    final fg = palette.buttonFg;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: palette.brandGradient,
        ),
        border: palette.buttonBordered
            ? Border(bottom: BorderSide(color: palette.outline))
            : null,
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: fg.withValues(alpha: .16),
            ),
            child: Icon(icon, color: fg, size: 24),
          ),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: fg,
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: fg.withValues(alpha: .84),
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
                              subtitle: '来自新的远程控制设备',
                            ),
                            Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(22, 18, 22, 20),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    '$name 请求连接这台电脑。请核对两台设备上的确认码，一致后再允许连接。',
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
                                          '确认码',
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
                                            fontFamily: FlTheme.monoFontFamily,
                                            fontFamilyFallback:
                                                FlTheme.monoFontFamilyFallback,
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
                                          autofocus: true,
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
                                      borderRadius:
                                          BorderRadius.circular(FlRadius.sm),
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
