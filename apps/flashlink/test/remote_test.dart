import 'dart:async';

import 'package:flashlink/connection.dart';
import 'package:flashlink/main.dart';
import 'package:flashlink/player.dart';
import 'package:flashlink/remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'connection_test.dart' show device, FakeCore, FakePlayer;

const _mac = {
  'platform': 'macos',
  'roles': ['host'],
  'privacy': 'unsupported',
  'reason': 'unsupported',
};
const _pc = {
  'platform': 'windows',
  'roles': ['host', 'client'],
  'privacy': 'available',
  'reason': 'none',
};

class _Player extends FakePlayer implements PlayerUpdates {
  @override
  void Function(Map<Object?, Object?>)? onSession;

  @override
  Future<PlaybackPreferences?> readPreferences() async =>
      PlaybackPreferences.mobile({
        'width': 2560,
        'height': 1600,
        'fps': 60,
        'bitrateKbps': 15500,
        'autoBitrate': true,
        'audioRoute': 'controller',
      });

  void emit(String phase,
          {int request = 7, int generation = 1, Object? info}) =>
      onSession?.call({
        'attemptId': request,
        'generation': generation,
        'phase': phase,
        'hostId': device.id,
        'device': info,
        'actualPath': 'ice_direct',
        'transport': 'quic-v2',
      });
}

void main() {
  test('cached and malformed values cannot grant a live operation', () {
    expect(RemoteDeviceInfo.read(_pc).privacy, PrivacyAvailability.unknown);
    expect(RemoteDeviceInfo.read(_mac, live: true).privacy,
        PrivacyAvailability.unsupported);
    for (final data in [
      null,
      {},
      {'roles': 'host', 'privacy': 'available'},
      {..._pc, 'privacy': 'future'},
      {
        ..._pc,
        'roles': ['client']
      }
    ]) {
      expect(RemoteDeviceInfo.read(data, live: true).privacy,
          PrivacyAvailability.unknown);
    }
    final future = RemoteDeviceInfo.read({
      'platform': 'next',
      'roles': ['observer']
    });
    expect(future.description, '电脑');
    expect(
        RemoteDeviceInfo.read({
          ..._pc,
          'privacy': 'unavailable',
          'reason': 'heartbeat_required'
        }, live: true)
            .privacyHint,
        contains('心跳'));
  });

  test(
      'page open, first presentation, release and late generations stay distinct',
      () async {
    final player = _Player()..devices = [device];
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await controller.discover();
    final launch = controller.connect(device);
    player.opened();
    expect(controller.session.phase, ClientSessionPhase.connecting);
    player.emit('waiting_for_frame');
    expect(controller.session.progress, '等待首帧…');
    player.emit('playing', request: 6, info: _pc);
    expect(controller.session.phase, ClientSessionPhase.connecting);
    player.emit('playing', info: _pc);
    expect(controller.session.device.privacy, PrivacyAvailability.available);
    expect(controller.session.transport, 'quic-v2');
    player.emit('playing');
    expect(controller.session.device.privacy, PrivacyAvailability.unknown);
    player.emit('releasing');
    player.emit('playing', info: _pc);
    expect(controller.session.device.privacy, PrivacyAvailability.unknown);
    player.emit('preparing', generation: 2);
    player.emit('playing', generation: 1, info: _pc);
    expect(controller.session.attemptId, 2);
    expect(controller.session.phase, ClientSessionPhase.connecting);
    player.exit.complete();
    await launch;
    player.emit('playing', generation: 2, info: _pc);
    expect(controller.session.phase, ClientSessionPhase.idle);
  });

  test('slow cover from an older scan cannot remove a newer paired record',
      () async {
    final old = Completer<PairedDeviceCover?>();
    final player = _Player()
      ..devices = [device]
      ..paired = [const PairedDeviceCover(device)]
      ..pendingCover = old;
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await controller.discover();
    await pumpEventQueue();
    player.pendingCover = null;
    player.paired = [
      PairedDeviceCover(device, info: RemoteDeviceInfo.read(_mac))
    ];
    await controller.discover();
    await pumpEventQueue();
    old.complete(null);
    await pumpEventQueue();
    expect(controller.coverFor(device.id)?.info.platform, DevicePlatform.macos);
    expect(controller.groups.paired, [device]);
    expect(controller.groups.nearby, isEmpty);
  });

  testWidgets(
      'paired platform survives LAN absence and rotation without duplicate launch',
      (tester) async {
    tester.view.physicalSize = const Size(380, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final player = _Player()
      ..devices = []
      ..paired = [
        PairedDeviceCover.fromMap({
          'name': '小明的 Mac Studio',
          'id': device.id,
          'host': device.host,
          'device': _mac,
        })
      ];
    final controller = ConnectionController(FakeCore.new, player);
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    expect(find.text('离线'), findsOneWidget);
    expect(find.textContaining('尝试远程连接'), findsNothing);
    expect(controller.coverFor(device.id)?.info.platform, DevicePlatform.macos);
    expect(find.byIcon(Icons.desktop_mac_rounded), findsWidgets);
    await tester.tap(find.text('小明的 Mac Studio'));
    await tester.pump();
    player.opened();
    player.emit('waiting_for_frame');
    tester.view.physicalSize = const Size(1200, 800);
    await tester.pumpAndSettle();
    expect(find.text('等待首帧…'), findsWidgets);
    expect(player.launched, hasLength(4));
    player.exit.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('saved preferences render separately from the live link', () async {
    final controller = ConnectionController(FakeCore.new, _Player());
    addTearDown(controller.dispose);
    await controller.loadPreferences();
    expect(controller.preferences?.summary,
        '2560×1600 · 60 FPS · 上限 15.5 Mbps · 本机播放');
    expect(PlaybackPreferences.mobile({'width': 'bad'}), isNull);
  });
}
