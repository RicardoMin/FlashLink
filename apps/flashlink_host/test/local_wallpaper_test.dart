// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flashlink_host/local_wallpaper.dart';
import 'package:flashlink_host/window_channel.dart';
import 'package:flutter_test/flutter_test.dart';

class _Source implements WallpaperSource {
  final changes = StreamController<void>.broadcast();
  String? path;
  int reads = 0;
  Completer<String?>? pending;

  @override
  Stream<void> get wallpaperChanges => changes.stream;

  @override
  Future<String?> primaryWallpaper() async {
    reads++;
    return pending == null ? path : await pending!.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('coalesces changes, bounds decoded pixels and falls back on deletion',
      () async {
    final temp = await Directory.systemTemp.createTemp('flashlink-wallpaper');
    addTearDown(() => temp.delete(recursive: true));
    final file = File('${temp.path}/desktop.png');
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xff663399), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final original = await picture.toImage(3840, 2160);
    picture.dispose();
    final data = await original.toByteData(format: ui.ImageByteFormat.png);
    original.dispose();
    await file.writeAsBytes(data!.buffer.asUint8List());

    final source = _Source()..path = file.path;
    final wallpaper = LocalWallpaper(source);
    addTearDown(source.changes.close);
    addTearDown(wallpaper.dispose);
    Future<void> changed() {
      final ready = Completer<void>();
      void listener() {
        wallpaper.removeListener(listener);
        ready.complete();
      }

      wallpaper.addListener(listener);
      return ready.future.timeout(const Duration(seconds: 5));
    }

    final first = changed();
    wallpaper.resize(200);
    wallpaper.resize(210);
    wallpaper.resize(2600);
    await first;
    final image = wallpaper.value!;
    expect(source.reads, 1);
    expect(image.width, 1536);
    expect(image.height, 864);
    source.changes.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(source.reads, 2);
    expect(wallpaper.value, same(image));

    wallpaper.setVisible(false);
    wallpaper.resize(280);
    source.changes.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(source.reads, 2);
    final resized = changed();
    wallpaper.setVisible(true);
    await resized;
    expect(wallpaper.value!.width, 384);

    // A slow older request cannot put the wallpaper back after it is removed.
    final late = Completer<String?>();
    source.pending = late;
    source.changes.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(source.reads, 4);
    source.pending = null;
    final cleared = changed();
    await file.delete();
    source.changes.add(null);
    await cleared;
    late.complete(source.path);
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(wallpaper.value, isNull);
    wallpaper.resize(0);
    source.changes.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(source.reads, 5);
  });
}
