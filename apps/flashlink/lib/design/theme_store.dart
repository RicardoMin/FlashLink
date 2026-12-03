import 'dart:io';

import 'package:flutter/foundation.dart';

import 'tokens.dart';

/// Shared reactive controller for the user's selected theme accent.
class FlAccentController extends ValueNotifier<FlAccent> {
  FlAccentController([super.value = FlAccent.pink, this._persist = false]);

  final bool _persist;

  /// App-wide shared accent controller used by default.
  static final FlAccentController shared =
      FlAccentController(FlAccent.pink, true);

  /// Selects a new accent and persists it on desktop/mobile when enabled.
  void select(FlAccent accent) {
    if (value == accent) return;
    value = accent;
    if (_persist) {
      _saveQuietly(accent);
    }
  }

  /// Loads any previously saved accent from local config storage.
  void load() {
    if (!_persist) return;
    try {
      final file = _configFile();
      if (file == null || !file.existsSync()) return;
      value = FlAccent.fromKey(file.readAsStringSync());
    } catch (_) {
      // Ignore storage errors so UI startup never fails.
    }
  }

  void _saveQuietly(FlAccent accent) {
    try {
      final file = _configFile();
      if (file == null) return;
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(accent.storageKey, flush: true);
    } catch (_) {
      // Best-effort persistence only.
    }
  }

  static File? _configFile() {
    if (kIsWeb) return null;
    final env = Platform.environment;
    final base = Platform.isWindows
        ? (env['LOCALAPPDATA'] ?? env['APPDATA'])
        : (env['XDG_CONFIG_HOME'] ?? env['HOME']);
    if (base == null || base.isEmpty) return null;
    final sep = Platform.pathSeparator;
    final dir = Platform.isWindows
        ? '$base${sep}FlashLink'
        : '$base$sep.config${sep}flashlink';
    return File('$dir${sep}theme_accent.txt');
  }
}

/// Convenience reference to the shared accent controller.
FlAccentController get flAccent => FlAccentController.shared;
