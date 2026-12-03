import 'package:flashlink_host/app.dart';
import 'package:flashlink_host/controller.dart';
import 'package:flashlink_host/protocol.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

/// Pumps the app at desktop size with a connected fake host.
Future<(HostUiController, FakeHostBridge)> _pumpConnected(
  WidgetTester tester,
  Snapshot snapshot,
) async {
  tester.view.physicalSize = const Size(1400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  final bridge = FakeHostBridge();
  final controller = HostUiController(bridge: bridge);
  addTearDown(controller.dispose);
  await controller.start();
  bridge.emit(welcome(snapshot));
  // pumpEventQueue uses a zero-delay timer, which fake async never fires
  // without a frame; flush the stream microtasks directly instead.
  await tester.idle();

  await tester.pumpWidget(FlashLinkHostApp(controller: controller));
  await tester.pumpAndSettle();
  return (controller, bridge);
}

void main() {
  testWidgets('console shows host, endpoint and quick tools', (tester) async {
    final (_, bridge) = await _pumpConnected(tester, sampleSnapshot());

    expect(find.text('主机控制台'), findsWidgets);
    expect(find.text('DESKTOP-TEST'), findsOneWidget);
    expect(find.text('192.168.1.5:47989'), findsOneWidget);
    expect(find.text('防窥虚拟屏'), findsOneWidget);
    expect(find.text('快捷工具'), findsOneWidget);
    expect(find.text('已授权设备'), findsOneWidget);
    expect(find.text('已就绪'), findsWidgets);

    await tester.ensureVisible(find.text('检查更新'));
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    expect(
      bridge.commands.where((command) => command.type == 'check_update'),
      hasLength(1),
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('consent modal answers and closes when the host dismisses it',
      (tester) async {
    final (_, bridge) = await _pumpConnected(
      tester,
      sampleSnapshot(
        consent: const ConsentRequest(
          id: 'pair-1',
          name: 'Pixel 9',
          address: '192.168.1.9',
          code: '482913',
        ),
      ),
    );

    expect(find.text('首次连接请求'), findsOneWidget);
    expect(find.text('Pixel 9'), findsWidgets);
    expect(find.text('192.168.1.9'), findsOneWidget);
    expect(find.text('482913'), findsOneWidget);
    expect(find.text('允许连接'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('consent-allow')));
    await tester.pump();
    expect(find.text('正在处理…'), findsOneWidget);

    final answer = bridge.commands
        .lastWhere((command) => command.type == 'respond_consent');
    expect(answer.toJson(), <String, Object?>{
      'type': 'respond_consent',
      'id': 'pair-1',
      'allow': true,
    });

    bridge.emit(SnapshotMessage(snapshot: sampleSnapshot()));
    await tester.idle();
    await tester.pumpAndSettle();
    expect(find.text('首次连接请求'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('devices can be listed and revoked', (tester) async {
    final (_, bridge) = await _pumpConnected(
      tester,
      sampleSnapshot(
        devices: const [
          DeviceInfo(id: 'dev-1', name: 'Pixel 9', enabled: true),
        ],
      ),
    );

    await tester.tap(find.byKey(const ValueKey<String>('nav-devices')));
    await tester.pumpAndSettle();
    expect(find.text('Pixel 9'), findsOneWidget);
    expect(find.text('已启用'), findsOneWidget);
    expect(find.textContaining('设备 ID：dev-1'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('revoke-dev-1')));
    await tester.pumpAndSettle();
    expect(find.text('撤销设备授权？'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('revoke-confirm')));
    await tester.pumpAndSettle();
    final revoke = bridge.commands
        .lastWhere((command) => command.type == 'revoke_device');
    expect(revoke.toJson(), <String, Object?>{
      'type': 'revoke_device',
      'id': 'dev-1',
    });

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('update offer modal answers and disappears', (tester) async {
    final (_, bridge) = await _pumpConnected(
      tester,
      sampleSnapshot(
        update: const UpdateInfo(
          state: UpdateState.available,
          text: '有新版本 0.5.0',
          offer: OfferInfo(
            from: '0.4.0',
            version: '0.5.0',
            notes: '修复若干问题',
          ),
        ),
      ),
    );

    expect(find.text('发现新版本 0.5.0'), findsOneWidget);
    expect(find.textContaining('修复若干问题'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey<String>('offer-accept')));
    await tester.pumpAndSettle();
    expect(find.text('发现新版本 0.5.0'), findsNothing);

    final answer = bridge.commands
        .lastWhere((command) => command.type == 'respond_update');
    expect(answer.toJson(), <String, Object?>{
      'type': 'respond_update',
      'accept': true,
    });

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('update center renders download progress', (tester) async {
    await _pumpConnected(
      tester,
      sampleSnapshot(
        update: const UpdateInfo(
          state: UpdateState.downloading,
          text: '正在下载更新',
          progress: UpdateProgress(done: 50, total: 200),
        ),
      ),
    );

    await tester.tap(find.byKey(const ValueKey<String>('nav-update')));
    await tester.pumpAndSettle();
    expect(find.text('25%'), findsOneWidget);
    expect(find.text('50 B / 200 B'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('logs and licenses render in their tabs', (tester) async {
    final (_, bridge) = await _pumpConnected(tester, sampleSnapshot());
    bridge.emit(
      const LogsMessage(text: 'sunshine ready\nlistening on 47989', truncated: true),
    );
    bridge.emit(const LicensesMessage(text: 'GPL-3.0-only\nMIT'));
    await tester.idle();

    await tester.tap(find.byKey(const ValueKey<String>('nav-logs')));
    await tester.pumpAndSettle();
    expect(find.textContaining('sunshine ready'), findsOneWidget);
    expect(find.text('仅显示最近 256 KiB'), findsOneWidget);

    await tester.tap(find.text('开源许可'));
    await tester.pumpAndSettle();
    expect(find.textContaining('GPL-3.0-only'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('reduced motion leaves entrances fully visible', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

    await _pumpConnected(tester, sampleSnapshot());

    final opacities = tester.widgetList<Opacity>(find.byType(Opacity));
    expect(opacities, isNotEmpty);
    for (final opacity in opacities) {
      expect(opacity.opacity, 1);
    }
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('dark mode uses the shared palette', (tester) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(
        tester.platformDispatcher.clearPlatformBrightnessTestValue);

    await _pumpConnected(tester, sampleSnapshot());

    final heading = find.text('主机控制台').first;
    expect(Theme.of(tester.element(heading)).brightness, Brightness.dark);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('offline preview shows a friendly error', (tester) async {
    final controller =
        HostUiController.preview(message: '未检测到主机桥接环境变量。');
    addTearDown(controller.dispose);

    await tester.pumpWidget(FlashLinkHostApp(controller: controller));
    await tester.pumpAndSettle();

    expect(find.text('未连接到主机'), findsOneWidget);
    expect(find.text('未检测到主机桥接环境变量。'), findsOneWidget);
    expect(find.text('重新连接'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });
}
