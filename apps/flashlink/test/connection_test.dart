import 'dart:async';

import 'package:flashlink/connection.dart';
import 'package:flashlink/device_cover.dart';
import 'package:flashlink/main.dart';
import 'package:flashlink/player.dart';
import 'package:flashlink/session.dart';
import 'package:flashlink/remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const device = NearbyDevice(
    id: 'c89278878938771fba8e6c3e6475a79500099056e995880455fcce81f3585767',
    name: '书房电脑',
    host: '192.168.1.67:47989');

class FakeCore implements SessionCore {
  final events = <PlayerEvent>[];
  String? requested;
  @override
  SessionPhase phase = SessionPhase.idle;
  @override
  int begin(String host) {
    if (phase != SessionPhase.idle) return -2;
    requested = host;
    phase = SessionPhase.launching;
    return 7;
  }

  @override
  String target(int attemptId) => 'canonical-host:47989';
  @override
  bool event(int attemptId, PlayerEvent event) {
    if (attemptId != 7 || phase == SessionPhase.idle) return false;
    events.add(event);
    phase = event == PlayerEvent.opened
        ? SessionPhase.playerOpen
        : SessionPhase.idle;
    return true;
  }
}

class FakePlayer implements Player {
  final exit = Completer<void>();
  final launched = <Object>[];
  final launchedPairCodes = <Object>[];
  String? launchedSignal;
  PlatformException? pairingFailure;
  late VoidCallback opened;
  int scans = 0;
  String? lastAddress;
  int settingsCount = 0;
  final wanSettingsFor = <String>[];
  Object? fail;
  Completer<List<NearbyDevice>>? pendingScan;
  List<NearbyDevice> devices = [device];
  List<PairedDeviceCover> paired = [];
  final coverRequests = <NearbyDevice>[];
  Completer<PairedDeviceCover?>? pendingCover;
  @override
  Future<List<PairedDeviceCover>> loadPairedCovers() async => paired;

  @override
  Future<PairedDeviceCover?> refreshDeviceCover(NearbyDevice device) async {
    coverRequests.add(device);
    if (pendingCover case final pending?) return pending.future;
    return paired.where((r) => r.device.id == device.id).firstOrNull;
  }

  @override
  Future<void> openSettings() async => settingsCount++;
  @override
  Future<void> openWanSettings(String deviceId) async =>
      wanSettingsFor.add(deviceId);

  @override
  Future<List<NearbyDevice>> discover({String? address}) async {
    lastAddress = address;
    scans++;
    if (fail case final err?) throw err;
    if (pendingScan case final pending?) return pending.future;
    return devices;
  }

  @override
  Future<void> launch(String host, String name, String deviceId, int attemptId,
      VoidCallback onOpened) {
    launched.addAll([host, name, deviceId, attemptId]);
    opened = onOpened;
    return exit.future;
  }

  @override
  Future<String?> inspectPairSignal(String profile) async =>
      profile == '{"url":"https://signal.example:8443"}'
          ? 'signal.example:8443'
          : null;

  @override
  Future<void> launchPairCode(
      String pairCode, int attemptId, VoidCallback onOpened,
      {String? signalProfile}) {
    launchedPairCodes.addAll([pairCode, attemptId]);
    launchedSignal = signalProfile;
    if (pairingFailure case final error?) return Future.error(error);
    opened = onOpened;
    return exit.future;
  }
}

void main() {
  test(
      'identical periodic discoveries stay quiet and streaming suspends polling',
      () async {
    final player = FakePlayer()..paired = [const PairedDeviceCover(device)];
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await controller.discover();
    await pumpEventQueue();
    int updates = 0;
    controller.addListener(() => updates++);
    final copy =
        NearbyDevice(id: device.id, host: device.host, name: device.name);
    player
      ..devices = [copy]
      ..paired = [PairedDeviceCover(copy)];
    await controller.discover(background: true);
    await pumpEventQueue();
    expect(updates, 0);
    player.paired = [PairedDeviceCover(copy, posterPath: '/new.jpg')];
    await controller.discover(background: true);
    await pumpEventQueue();
    expect(updates, 1);
    final stream = controller.connect(device);
    final scans = player.scans;
    await controller.discover(background: true);
    expect(player.scans, scans);
    player.exit.complete();
    await stream;
    controller.setDevicesPageActive(false);
    await controller.discover(background: true);
    expect(player.scans, scans);
  });

  testWidgets(
      'cancelled manual lookup cannot open a late result or a second launch',
      (tester) async {
    final player = FakePlayer()
      ..paired = [
        const PairedDeviceCover(device,
            info: RemoteDeviceInfo(
                platform: DevicePlatform.windows, roles: {'host'}))
      ];
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    expect(find.text('Windows'), findsOneWidget);
    expect(find.textContaining('192.168.'), findsNothing);
    final directed = Completer<List<NearbyDevice>>();
    player.pendingScan = directed;
    final lookup = controller.connectAddress('192.168.1.67');
    await tester.pump();
    expect(find.text('正在查找电脑…'), findsOneWidget);
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '进入桌面'))
            .onPressed,
        isNull);
    await tester.tap(find.text(device.name));
    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(controller.locating, isFalse);
    directed.complete([device]);
    await lookup;
    expect(player.launched, isEmpty);
    await tester.tap(find.byTooltip('查看书房电脑详情'));
    await tester.pumpAndSettle();
    expect(find.textContaining(device.host), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'a rejected code returns to the system field, retains signal and requires fresh input',
      (tester) async {
    const profile = '{"url":"https://signal.example:8443"}';
    final player = FakePlayer()
      ..pairingFailure =
          PlatformException(code: 'pairing_failed', message: '配对码已过期');
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('使用跨网配对码'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('使用自建信令'));
    await tester.tap(find.text('使用自建信令'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, profile);
    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': '7bhf-3xqk'} : null);
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(find.text('粘贴'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '7BHF3XQK');
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
    expect(find.text('配对码已过期'), findsOneWidget);
    expect(find.text('自建信令 · signal.example:8443'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull);
    expect(controller.busy, isFalse);
    expect(player.launchedPairCodes, ['7BHF3XQK', 7]);
    player.pairingFailure = null;
    await tester.enterText(find.byType(TextField), 'aBCd 2345');
    await tester.pump();
    await tester.tap(find.text('下一步'));
    expect(player.launchedPairCodes, ['7BHF3XQK', 7, 'ABCD2345', 7]);
    expect(player.launchedSignal, profile);
    player.exit.complete();
    await tester.pumpAndSettle();
    expect(find.text('使用跨网配对码'), findsOneWidget);
  });

  test(
      'WAN settings belong to the specific paired device even when it is offline',
      () async {
    final player = FakePlayer()
      ..devices = []
      ..paired = [const PairedDeviceCover(device)];
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await controller.discover();
    await controller.openWanSettings('unknown');
    await controller.openWanSettings(device.id);
    expect(player.wanSettingsFor, [device.id]);
  });
  test('cold start restores a paired offline device before LAN scan finishes',
      () async {
    const cached = PairedDeviceCover(device, posterPath: '/cache/poster.jpg');
    final scan = Completer<List<NearbyDevice>>();
    final player = FakePlayer()
      ..paired = [cached]
      ..pendingScan = scan;
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);

    final request = controller.discover();
    await Future<void>.delayed(Duration.zero);
    expect(controller.scanning, isTrue);
    expect(controller.nearby, isEmpty);
    expect(controller.unavailable, [device]);
    expect(controller.coverFor(device.id), same(cached));
    scan.complete([]);
    await request;
    expect(player.coverRequests, isEmpty);
  });

  test(
      'connects to a paired host by its saved address when broadcast is silent',
      () async {
    final core = FakeCore();
    final player = FakePlayer()
      ..devices = []
      ..paired = [const PairedDeviceCover(device)];
    final controller = ConnectionController(() => core, player);
    addTearDown(controller.dispose);
    await controller.discover();
    await pumpEventQueue();
    final launch = controller.connect(controller.unavailable.single);
    expect(core.requested, device.host);
    expect(player.launched[2], device.id);
    player.exit.complete();
    await launch;
  });

  test(
      'manual IP uses only the directed discovery response and its fingerprint',
      () async {
    final player = FakePlayer()..devices = [];
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    expect(await controller.connectAddress('192.168.1.67'), isNotNull);
    expect(player.launched, isEmpty);
    player.devices = [device];
    final launch = controller.connectAddress('192.168.1.67');
    await pumpEventQueue();
    expect(player.lastAddress, '192.168.1.67');
    expect(player.launched[2], device.id);
    player.exit.complete();
    await launch;
  });

  test('cover requests use paired identity, run independently, handle removal',
      () async {
    const saved = PairedDeviceCover(device, posterPath: '/cache/poster.jpg');
    final other =
        NearbyDevice(id: 'other', name: device.name, host: device.host);
    final update = Completer<PairedDeviceCover?>();
    final player = FakePlayer()
      ..devices = [other, device]
      ..paired = [saved]
      ..pendingCover = update;
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);

    await controller.discover();
    await Future<void>.delayed(Duration.zero);
    expect(controller.scanning, isFalse);
    expect(controller.coverFor(other.id), isNull);
    expect(controller.unavailable, isEmpty);
    expect(player.coverRequests, [device]);
    update.complete(null);
    await Future<void>.delayed(Duration.zero);
    expect(controller.coverFor(device.id), isNull);
    expect(controller.nearby, [other, device]);
  });

  testWidgets('picks only the focused device cover for animation',
      (tester) async {
    tester.view.physicalSize = const Size(380, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final player = FakePlayer()..paired = [const PairedDeviceCover(device)];
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    Iterable<DeviceCover> covers() =>
        tester.widgetList<DeviceCover>(find.byType(DeviceCover));
    expect(covers().single.playMotion, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    // Paused apps stop producing frames; the next build must use the poster.
    expect(controller.canPlayCover, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    player.devices = [
      device,
      const NearbyDevice(id: '2', name: '电脑2', host: 'pc2')
    ];
    await tester.pumpAndSettle();
    await controller.discover();
    await tester.pumpAndSettle();
    expect(covers().where((c) => c.playMotion), isEmpty);
    tester.view.physicalSize = const Size(1140, 800);
    await tester.pumpAndSettle();
    expect(
        covers().where((c) => c.playMotion).single.cover?.device.id, device.id);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('reduced motion and offline covers always select the poster',
      (tester) async {
    const cover = PairedDeviceCover(device,
        posterPath: '/covers/poster.jpg', motionPath: '/covers/motion.gif');
    Future<void> show({required bool online, required bool reduce}) =>
        tester.pumpWidget(Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
                data: MediaQueryData(disableAnimations: reduce),
                child: DeviceCover(
                    cover: cover, available: online, playMotion: true))));
    final motion = find.byKey(ValueKey(cover.motionPath!));
    final poster = find.byKey(ValueKey(cover.posterPath!));

    await show(online: true, reduce: false);
    expect(motion, findsOneWidget);
    final preview = tester.widget<Image>(motion);
    final fallback = preview.errorBuilder!(
        tester.element(motion), StateError('invalid GIF'), null);
    expect(fallback.key, ValueKey(cover.posterPath!));
    await show(online: true, reduce: true);
    expect(motion, findsNothing);
    expect(poster, findsOneWidget);
    await show(online: false, reduce: false);
    expect(motion, findsNothing);
    expect(poster, findsOneWidget);
  });

  test('overlapping refreshes wait for the same discovery result', () async {
    final scan = Completer<List<NearbyDevice>>();
    final player = FakePlayer()..pendingScan = scan;
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);

    final automatic = controller.discover();
    var refreshed = false;
    final manual = controller.discover().then((_) => refreshed = true);
    await Future<void>.value();
    expect(refreshed, isFalse);
    expect(controller.scanning, isTrue);
    expect(player.scans, 1);
    scan.complete([device]);
    await manual;
    expect(controller.nearby, [device]);
    expect(controller.scanning, isFalse);
    await automatic;
  });

  test('lost device cannot launch and discovery failure does not imply offline',
      () async {
    final core = FakeCore();
    final player = FakePlayer();
    final controller = ConnectionController(() => core, player);
    addTearDown(controller.dispose);
    await controller.discover();
    expect(controller.nearby, [device]);
    player.devices = [];
    await controller.discover();
    expect(controller.unavailable, [device]);
    expect(controller.discoveryError, isNull);
    await controller.connect(device);
    expect(player.launched, isEmpty);
    player.fail = const FormatException();
    await controller.discover();
    expect(controller.discoveryError, isNotNull);
    expect(controller.unavailable, [device]);
    player
      ..fail = null
      ..devices = [device];
    await controller.discover();
    expect(controller.discoveryError, isNull);
    expect(controller.unavailable, isEmpty);
    expect(controller.nearby, [device]);
  });

  for (final width in [360.0, 1024.0]) {
    testWidgets('opens discovered device using pinned identity at width $width',
        (tester) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final core = FakeCore();
      final player = FakePlayer();
      final controller = ConnectionController(() => core, player);
      addTearDown(controller.dispose);
      await tester.pumpWidget(FlashLinkApp(controller: controller));
      await tester.pumpAndSettle();
      expect(player.scans, 1);
      expect(find.text('附近的新设备 1'), findsOneWidget);
      expect(find.text('局域网在线'), findsWidgets);
      await tester.tap(find.text('书房电脑').first);
      await tester.pump();
      expect(core.requested, device.host);
      expect(
          player.launched, ['canonical-host:47989', device.name, device.id, 7]);
      await controller.connect(device);
      await controller.openSettings();
      expect(player.launched.length, 4);
      expect(player.settingsCount, 0);
      player.opened();
      expect(controller.phase, SessionPhase.playerOpen);
      player.exit.complete();
      await tester.pumpAndSettle();
      expect(core.events, [PlayerEvent.opened, PlayerEvent.returned]);
      expect(controller.phase, SessionPhase.idle);
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(find.text('画面、声音、触控与外设'), findsOneWidget);
      await tester.tap(find.text('播放设置'));
      expect(player.settingsCount, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('enters a manual IP from the empty device list', (tester) async {
    final core = FakeCore();
    final player = FakePlayer()..devices = [];
    final controller = ConnectionController(() => core, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('输入电脑 IP'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '192.168.1.67');
    player.devices = [device];
    await tester.tap(find.widgetWithText(TextButton, '连接'));
    await tester.pump();
    expect(player.lastAddress, '192.168.1.67');
    expect(core.requested, device.host);
    expect(player.launched[2], device.id);
    player.exit.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'opens a remembered paired host directly from the list on cellular',
      (tester) async {
    final player = FakePlayer()
      ..paired = [const PairedDeviceCover(device)]
      ..fail = PlatformException(code: 'no_wifi');
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    expect(find.text('无法查找电脑'), findsNothing);
    await tester.tap(find.text(device.name).first);
    await tester.pump();
    expect(player.launched[2], device.id);
    player.exit.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('pairing errors are shown once without leaking into settings',
      (tester) async {
    final player = FakePlayer();
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text(device.name).first);
    player.exit
        .completeError(PlatformException(code: 'denied', message: '配对被拒绝'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(SnackBar, '配对被拒绝'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('配对被拒绝'), findsNothing);
    expect(find.text('播放设置'), findsOneWidget);
  });

  testWidgets('foreground refresh and manual refresh repair discovery failures',
      (tester) async {
    final player = FakePlayer()..fail = PlatformException(code: 'no_wifi');
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    expect(find.text('无法查找电脑'), findsOneWidget);
    player
      ..fail = null
      ..devices = [];
    await tester.tap(find.byTooltip('刷新设备'));
    await tester.pumpAndSettle();
    expect(find.text('暂未发现电脑'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    player.devices = [device];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('书房电脑'), findsWidgets);
    expect(player.scans, 3);
    await tester.tap(find.text('连接帮助'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 20));
    expect(player.scans, 3);
    await tester.tap(find.text('我的设备'));
    await tester.pumpAndSettle();
    expect(player.scans, 4);
  });
  testWidgets('device details follow a lost host and filter hides missing rows',
      (tester) async {
    tester.view.physicalSize = const Size(375, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final player = FakePlayer();
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('查看书房电脑详情'));
    await tester.pumpAndSettle();
    expect(find.text('进入桌面'), findsOneWidget);
    player.devices = [];
    await controller.discover();
    await tester.pumpAndSettle();
    await tester.tap(find.text('设备不可用'));
    expect(player.launched, isEmpty);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('此前发现 1'), findsOneWidget);
    await tester.tap(find.byTooltip('按局域网可见性筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅局域网可见'));
    await tester.pumpAndSettle();
    expect(find.text('此前发现 1'), findsNothing);
    expect(find.text('暂未发现电脑'), findsOneWidget);
    await tester.tap(find.text('首次连接'));
    await tester.pumpAndSettle();
    expect(find.text('从外网首次连接'), findsOneWidget);
    expect(find.textContaining('8 位一次性配对码'), findsOneWidget);
    expect(find.text('核对确认码'), findsOneWidget);
    expect(find.textContaining('配置自己的 TURN 中继'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'paired hosts stay prioritized over nearby devices and remain one-tap connectable off Wi-Fi',
      (tester) async {
    tester.view.physicalSize = const Size(412, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const nearbyNew = NearbyDevice(
      id: 'new-lan-pc',
      name: '客厅新电脑',
      host: '192.168.1.88:47989',
    );
    final player = FakePlayer()
      ..paired = [const PairedDeviceCover(device)]
      ..devices = [device, nearbyNew];
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);

    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();

    // A single remembered computer leads the page without a redundant group header.
    expect(find.text(device.name), findsOneWidget);
    expect(find.text('附近的新设备 1'), findsOneWidget);
    expect(find.text('在线设备 0'), findsNothing);
    expect(find.text('局域网在线'), findsNWidgets(2));
    expect(
      tester.getTopLeft(find.text(device.name)).dy,
      lessThan(tester.getTopLeft(find.text('附近的新设备 1')).dy),
    );

    // Simulate switching off LAN / Wi-Fi to cellular.
    player
      ..devices = []
      ..fail = PlatformException(code: 'no_wifi');
    await controller.discover();
    await tester.pumpAndSettle();

    // A failed scan is different from a successful discovery with no response.
    expect(find.text('待确认'), findsNWidgets(2));
    expect(find.text('离线'), findsNothing);
    player.fail = null;
    await controller.discover();
    await tester.pumpAndSettle();
    expect(find.text(device.name), findsOneWidget);
    expect(find.text('此前发现 1'), findsOneWidget); // only the unpaired nearby PC
    expect(find.text('在线设备 0'), findsNothing);
    expect(find.text('离线'), findsNWidgets(2));
    expect(find.textContaining('上次'), findsNothing);
    expect(find.textContaining('尝试远程连接'), findsNothing);

    // Filter clarifies LAN visibility only, and can reset to show all devices.
    await tester.tap(find.byTooltip('按局域网可见性筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅局域网可见'));
    await tester.pumpAndSettle();
    expect(find.text('已配对电脑 0'), findsOneWidget);
    expect(find.text('局域网内暂未发现已配对电脑'), findsOneWidget);
    await tester.tap(find.text('查看全部设备'));
    await tester.pumpAndSettle();
    expect(find.text(device.name), findsOneWidget);

    // Default list lets the user connect to the paired PC with a single tap.
    await tester.tap(find.text(device.name).first);
    await tester.pump();
    expect(player.launched[2], device.id);
    player.exit.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  test('validates one-time WAN pair code and keeps it out of the seat target',
      () async {
    final core = FakeCore();
    final player = FakePlayer()..devices = [];
    final controller = ConnectionController(() => core, player);
    addTearDown(controller.dispose);

    expect(ConnectionController.normalizePairCode(' abcd-2345 '), 'ABCD2345');
    expect(ConnectionController.normalizePairCode('ABCD-0001'), isNull);
    expect(await controller.connectPairCode('bad-code'), isNotNull);
    expect(core.requested, isNull);
    expect(player.launchedPairCodes, isEmpty);

    final run = controller.connectPairCode('abcd-2345');
    await pumpEventQueue();
    expect(core.requested, 'wan-pair.invalid');
    expect(player.launchedPairCodes, ['ABCD2345', 7]);
    player.opened();
    expect(controller.phase, SessionPhase.playerOpen);
    player.exit.complete();
    expect(await run, isNull);
    expect(core.events, [PlayerEvent.opened, PlayerEvent.returned]);
    expect(controller.phase, SessionPhase.idle);
  });

  testWidgets('enters a WAN pair code from the device page toolbar',
      (tester) async {
    final core = FakeCore();
    final player = FakePlayer()..devices = [];
    final controller = ConnectionController(() => core, player);
    addTearDown(controller.dispose);

    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    await tester.tap(find.text('使用跨网配对码'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isFalse);
    final field = find.byType(TextField);
    expect(tester.widget<TextField>(field).keyboardType, TextInputType.text);
    await tester.tap(field);
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.enterText(field, 'abcd-2345');
    await tester.pumpAndSettle();
    await tester.tap(find.text('下一步'));
    await tester.pump();
    expect(player.launchedPairCodes, ['ABCD2345', 7]);
    expect(player.launchedSignal, isNull);
    player.exit.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('self-hosted first pairing validates before reserving a seat',
      (tester) async {
    const profile = '{"url":"https://signal.example:8443"}';
    final core = FakeCore();
    final player = FakePlayer()..devices = [];
    final controller = ConnectionController(() => core, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    Future<void> tap(String text) async {
      await tester.ensureVisible(find.text(text).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text(text).last);
      await tester.pumpAndSettle();
    }

    await tap('使用跨网配对码');
    await tester.enterText(find.byType(TextField), 'abcd-2345');
    await tap('使用自建信令');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        throw PlatformException(code: 'clipboard_unavailable');
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tap('粘贴');
    expect(find.textContaining('无法读取剪贴板'), findsOneWidget);
    expect(core.requested, isNull);
    await tester.enterText(find.byType(TextField).last, '{}');
    await tap('导入');
    expect(find.textContaining('配置无效'), findsOneWidget);
    expect(core.requested, isNull);
    await tester.enterText(find.byType(TextField).last, profile);
    await tap('导入');
    expect(find.text('自建信令 · signal.example:8443'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'ABCD2345');
    expect(core.requested, isNull);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tap('使用跨网配对码');
    expect(find.text('官方信令'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty);
    await tap('使用自建信令');
    await tester.enterText(find.byType(TextField).last, profile);
    await tap('导入');
    await tap('恢复官方信令');
    expect(find.text('官方信令'), findsOneWidget);
    await tap('使用自建信令');
    await tester.enterText(find.byType(TextField).last, profile);
    await tap('导入');
    await tester.enterText(find.byType(TextField), 'abcd-2345');
    await tap('下一步');
    expect(player.launchedPairCodes, ['ABCD2345', 7]);
    expect(player.launchedSignal, profile);
    expect(core.requested, 'wan-pair.invalid');
    player.exit.complete();
    await tester.pumpAndSettle();
  });

  for (final (size, keyboard, scale) in [
    (const Size(320, 568), 256.0, 1.0),
    (const Size(320, 568), 256.0, 1.5),
    (const Size(360, 640), 288.0, 1.0),
    (const Size(360, 640), 288.0, 1.5),
    (const Size(640, 360), 202.0, 1.0),
    (const Size(640, 360), 202.0, 1.5),
  ]) {
    testWidgets(
        'pair code and IP stay visible above keyboard at $size × $scale',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final player = FakePlayer()..devices = [];
      final controller = ConnectionController(FakeCore.new, player);
      addTearDown(controller.dispose);
      await tester.pumpWidget(FlashLinkApp(controller: controller));
      await tester.pumpAndSettle();
      for (final (action, pairing) in [
        (find.text('使用跨网配对码'), true),
        (find.byTooltip('输入电脑 IP'), false),
      ]) {
        await tester.ensureVisible(action);
        await tester.pumpAndSettle();
        await tester.tap(action);
        await tester.pumpAndSettle();
        if (pairing) {
          expect(tester.testTextInput.isVisible, isFalse);
          await tester.ensureVisible(find.byType(TextField));
          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          expect(tester.testTextInput.isVisible, isTrue);
        }
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await tester.pumpAndSettle();
        final field = find.byType(TextField);
        final widget = tester.widget<TextField>(field);
        expect(widget.autocorrect, isFalse);
        expect(widget.enableSuggestions, isFalse);
        expect(widget.enableIMEPersonalizedLearning, isFalse);
        expect(widget.textCapitalization,
            pairing ? TextCapitalization.characters : TextCapitalization.none);
        if (pairing) {
          expect(
              tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
              isNull);
          await tester.enterText(field, '0001-IOOO');
        } else {
          await tester.tap(find.widgetWithText(TextButton, '连接'));
        }
        await tester.pumpAndSettle();
        final error = find
            .text(pairing ? '请输入 8 位字母或数字，不含 0、1、I、O。' : '请输入电脑的局域网 IPv4 地址。');
        expect(error, findsOneWidget);
        expect(tester.getTopLeft(error).dy, greaterThanOrEqualTo(0));
        expect(tester.getBottomRight(error).dy,
            lessThanOrEqualTo(size.height - keyboard));
        await tester.enterText(field, pairing ? 'ABCD2345' : '192.0.2.10');
        await tester.pumpAndSettle();
        expect(error, findsNothing);
        final cancel = pairing && size.height - keyboard >= 240
            ? find.byType(BackButton)
            : find.widgetWithText(TextButton, '取消');
        final submit =
            pairing ? find.text('下一步') : find.widgetWithText(TextButton, '连接');
        for (final element in [field, submit, cancel]) {
          expect(tester.getTopLeft(element).dy, greaterThanOrEqualTo(0));
          expect(tester.getBottomRight(element).dy,
              lessThanOrEqualTo(size.height - keyboard));
          expect(element.hitTestable(), findsOneWidget);
        }
        await tester.tap(cancel);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      expect(player.launchedPairCodes, isEmpty);
    });
  }
}
