import 'package:flashlink/connection.dart';
import 'package:flashlink/design.dart';
import 'package:flashlink/main.dart';
import 'package:flashlink/player.dart';
import 'package:flashlink/session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Player implements Player {
  @override
  Future<List<NearbyDevice>> discover() async => const [
        NearbyDevice(id: 'a', name: '书房电脑', host: '192.168.1.67:47989')
      ];
  @override
  Future<void> openSettings() async {}
  @override
  Future<void> launch(String host, String name, String deviceId,
          int attemptId, VoidCallback onOpened) =>
      Future.value();
}

class _Core implements SessionCore {
  @override
  SessionPhase phase = SessionPhase.idle;
  @override
  int begin(String host) => -1;
  @override
  String target(int attemptId) => '';
  @override
  bool event(int attemptId, PlayerEvent event) => false;
}

void main() {
  test('themes carry the pink-blue palette', () {
    expect(FlTheme.light().extension<FlPalette>(), same(FlPalette.light));
    expect(FlTheme.dark().extension<FlPalette>(), same(FlPalette.dark));
    expect(FlTheme.light().colorScheme.primary, FlPalette.light.blue);
    expect(FlTheme.light().colorScheme.secondary, FlPalette.light.pink);
    final mid = FlPalette.light.lerp(FlPalette.dark, .5);
    expect(mid.cover, hasLength(FlPalette.light.cover.length));
  });

  test('layout breakpoints', () {
    expect(FlLayout.forWidth(360), FlLayout.compact);
    expect(FlLayout.forWidth(799), FlLayout.compact);
    expect(FlLayout.forWidth(800), FlLayout.medium);
    expect(FlLayout.forWidth(1100), FlLayout.expanded);
    expect(FlLayout.compact.twoPane, isFalse);
    expect(FlLayout.medium.twoPane, isTrue);
  });

  testWidgets('entrance is instant when animations are disabled',
      (tester) async {
    await tester.pumpWidget(const MediaQuery(
        data: MediaQueryData(disableAnimations: true),
        child: Directionality(
            textDirection: TextDirection.ltr,
            child: FlEntrance(index: 3, child: Text('ready')))));
    final opacity = tester.widget<Opacity>(find.byType(Opacity));
    expect(opacity.opacity, 1);
  });

  testWidgets('entrance settles with motion enabled', (tester) async {
    await tester.pumpWidget(const Directionality(
        textDirection: TextDirection.ltr,
        child: FlEntrance(index: 9, child: Text('ready'))));
    await tester.pumpAndSettle();
    expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, 1);
  });

  testWidgets('status pill labels', (tester) async {
    await tester.pumpWidget(MaterialApp(
        theme: FlTheme.light(),
        home: const Row(children: [
          FlStatusPill(FlStatus.online),
          FlStatusPill(FlStatus.uncertain),
          FlStatusPill(FlStatus.offline),
        ])));
    expect(find.text('在线'), findsOneWidget);
    expect(find.text('待确认'), findsOneWidget);
    expect(find.text('未发现'), findsOneWidget);
  });

  testWidgets('dark mode renders the client', (tester) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    final controller = ConnectionController(_Core.new, _Player());
    addTearDown(controller.dispose);
    await tester.pumpWidget(FlashLinkApp(controller: controller));
    await tester.pumpAndSettle();
    expect(Theme.of(tester.element(find.text('可控设备'))).brightness,
        Brightness.dark);
    expect(find.text('书房电脑'), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
