import 'dart:math' as math;
import 'dart:ui' show Display, FlutterView;

typedef StreamSize = (int, int);

extension StreamDimensions on StreamSize {
  String get pixels => '${this.$1}×${this.$2}';
}

/// Legacy sizes are read-only; choosing any new option exits this mode.
enum StreamResolutionMode { auto, smooth, hd, ultra, legacy }

/// One set of video targets for the controller's current physical display.
/// Window size and desktop scaling must not change the requested resolution.
class StreamResolutions {
  StreamResolutions._(this._sizes);

  factory StreamResolutions.forView(FlutterView view) {
    final available = view.platformDispatcher.displays;
    if (available.isEmpty) {
      return StreamResolutions.forDisplay(1920, 1080);
    }
    // During hot-unplug the display list can update before the view's ID.
    // Flutter asserts in debug and null-checks that stale ID in release.
    Display current;
    try {
      current = view.display;
    } on AssertionError {
      current = available.first;
    } on TypeError {
      current = available.first;
    }
    final display = current.size;
    if (!display.isFinite) return StreamResolutions.forDisplay(1920, 1080);
    return StreamResolutions.forDisplay(
      display.width.round(),
      display.height.round(),
    );
  }

  factory StreamResolutions.forDisplay(int width, int height) {
    if (width <= 0 || height <= 0) {
      return StreamResolutions.forDisplay(1920, 1080);
    }
    final maxScale = math.min(1.0, math.min(3840 / width, 2160 / height));
    final minScale = math.max(640 / width, 480 / height);
    if (minScale > maxScale) {
      return StreamResolutions.forDisplay(1920, 1080);
    }
    StreamSize fit(int shortEdge) {
      final scale =
          (shortEdge / math.min(width, height)).clamp(minScale, maxScale);
      int even(int side) =>
          math.min((side * scale / 2).round() * 2, side ~/ 2 * 2);
      return (even(width), even(height));
    }

    return StreamResolutions._({
      StreamResolutionMode.auto: fit(2160),
      StreamResolutionMode.smooth: fit(720),
      StreamResolutionMode.hd: fit(1080),
      StreamResolutionMode.ultra: fit(1440),
    });
  }

  final Map<StreamResolutionMode, StreamSize> _sizes;

  StreamSize resolve(StreamResolutionMode mode, StreamSize saved) =>
      _sizes[mode] ?? saved;

  /// Hide capped duplicates. Keep the active tier visible after moving to a
  /// smaller display, so the user can still explicitly switch back to Auto.
  Map<StreamResolutionMode, StreamSize> choices(
    StreamResolutionMode mode,
    StreamSize saved,
  ) {
    final native = _sizes[StreamResolutionMode.auto]!;
    final selected = resolve(mode, saved);
    final result = {StreamResolutionMode.auto: native};
    for (final entry in _sizes.entries.skip(1)) {
      if (entry.key == mode ||
          (entry.value != selected && !result.containsValue(entry.value))) {
        result[entry.key] = entry.value;
      }
    }
    if (mode == StreamResolutionMode.legacy) {
      if (result.length == 4) result.remove(result.keys.last);
      result[mode] = saved;
    }
    return result;
  }

  Map<String, List<int>> toJson() => {
        for (final entry in _sizes.entries)
          entry.key.name: [entry.value.$1, entry.value.$2],
      };
}
