import 'dart:ui' as ui;

import 'package:flashlink_host/stream_resolution.dart';
import 'package:flutter_test/flutter_test.dart';

class _DetachedView extends Fake implements ui.FlutterView {
  _DetachedView(this.platformDispatcher, this.error);

  @override
  final ui.PlatformDispatcher platformDispatcher;
  final Error error;

  @override
  ui.Display get display => throw error;
}

void main() {
  testWidgets('uses a remaining display while the old monitor ID is stale',
      (tester) async {
    tester.view.display.size = const ui.Size(2560, 1600);
    addTearDown(tester.view.display.resetSize);
    for (final error in [AssertionError(), TypeError()]) {
      final view = _DetachedView(tester.view.platformDispatcher, error);
      final targets = StreamResolutions.forView(view).toJson();
      expect(targets['auto'], [2560, 1600]);
      expect(targets['hd'], [1728, 1080]);
    }
  });

  test('resolutions follow aspect, stay even, and never upscale', () {
    for (final (w, h, expected) in [
      (3840, 2560, (3240, 2160)),
      (5120, 1440, (3840, 1080)),
      (1920, 1080, (1920, 1080)),
      (1080, 1920, (1080, 1920)),
      (1365, 767, (1364, 766)),
      (1280, 800, (1280, 800)),
    ]) {
      final sizes = StreamResolutions.forDisplay(w, h);
      expect(sizes.resolve(StreamResolutionMode.auto, (0, 0)), expected);
      for (final size in sizes.toJson().values) {
        expect(size.first, inInclusiveRange(640, w));
        expect(size.last, inInclusiveRange(480, h));
        expect(size.first.isEven && size.last.isEven, isTrue);
        expect(size.first / size.last, closeTo(w / h, 0.005));
      }
    }
  });

  test('offers only unique tiers and retains a capped selection', () {
    final sizes = StreamResolutions.forDisplay(1920, 1080);
    const saved = (1920, 1080);
    expect(sizes.choices(StreamResolutionMode.auto, saved), {
      StreamResolutionMode.auto: (1920, 1080),
      StreamResolutionMode.smooth: (1280, 720),
    });
    expect(sizes.choices(StreamResolutionMode.ultra, saved).keys, [
      StreamResolutionMode.auto,
      StreamResolutionMode.smooth,
      StreamResolutionMode.ultra,
    ]);
    final large = StreamResolutions.forDisplay(3840, 2160);
    final legacy = large.choices(StreamResolutionMode.legacy, (2240, 1400));
    expect(legacy.length, 4);
    expect(legacy[StreamResolutionMode.legacy], (2240, 1400));
    expect(StreamResolutions.forDisplay(0, 0).toJson()['auto'], [1920, 1080]);
  });
}
