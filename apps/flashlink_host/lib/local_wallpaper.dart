// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'window_channel.dart';

/// A single, bounded, in-memory still. A wallpaper change or resize can race
/// decoding, so only the latest request may replace the displayed image.
class LocalWallpaper extends ValueNotifier<ui.Image?> {
  LocalWallpaper(this._source) : super(null) {
    _subscription = _source?.wallpaperChanges.listen((_) => _schedule());
  }

  final WallpaperSource? _source;
  StreamSubscription<void>? _subscription;
  Timer? _debounce;
  int _generation = 0;
  int _width = 0;
  (String, DateTime, int, int)? _previous;
  bool _visible = true;

  void setVisible(bool visible) {
    if (visible == _visible) return;
    _visible = visible;
    _schedule();
  }

  /// A width of zero suspends work while another page or privacy mode is open.
  void resize(double pixels) {
    final width = pixels <= 0 ? 0 : (pixels / 192).ceil().clamp(1, 8) * 192;
    if (width == _width) return;
    _width = width;
    _schedule();
  }

  void _schedule() {
    _debounce?.cancel();
    final generation = ++_generation;
    if (!_visible || _source == null || _width == 0) return;
    _debounce =
        Timer(const Duration(milliseconds: 160), () => _read(generation));
  }

  Future<void> _read(int generation) async {
    ui.Image? image;
    (String, DateTime, int, int)? stamp;
    try {
      final path = await _source!.primaryWallpaper();
      if (generation != _generation) return;
      if (path != null && path.isNotEmpty) {
        final stat = await File(path).stat();
        if (generation != _generation) return;
        if (stat.type == FileSystemEntityType.file &&
            stat.size > 0 &&
            stat.size <= 64 * 1024 * 1024) {
          stamp = (path, stat.modified, stat.size, _width);
          if (_previous == stamp) return;
          image = await _decode(path, _width);
        }
      }
    } catch (_) {
      // The theme gradient is the fallback. Never log a user's file path.
    }
    if (generation != _generation) {
      image?.dispose();
      return;
    }
    _previous = image == null ? null : stamp;
    final old = value;
    value = image;
    old?.dispose();
  }

  static Future<ui.Image?> _decode(String path, int targetWidth) async {
    final buffer = await ui.ImmutableBuffer.fromFilePath(path);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width;
      final height = descriptor.height;
      if (width * height > 64 * 1024 * 1024) return null;
      final scale =
          (targetWidth / width).clamp(0.0, 1.0).clamp(0.0, 1152 / height);
      codec = await descriptor.instantiateCodec(
        targetWidth: (width * scale).ceil(),
        targetHeight: (height * scale).ceil(),
      );
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  @override
  void dispose() {
    _generation++;
    _debounce?.cancel();
    unawaited(_subscription?.cancel());
    value?.dispose();
    super.dispose();
  }
}
