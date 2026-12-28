import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'player.dart';
import 'remote.dart';
import 'session.dart';

final class ConnectionController extends ChangeNotifier {
  ConnectionController(this._loadCore, this._player) {
    final player = _player;
    if (player is PlayerUpdates) {
      (player as PlayerUpdates).onSession = _snapshot;
    }
  }

  RemoteSession session = const RemoteSession();
  PlaybackPreferences? preferences;
  int? _launchId;
  int _preferenceRead = 0;

  void _snapshot(Map<Object?, Object?> data) {
    if (_disposed || _launchId == null || data['attemptId'] != _launchId) {
      return;
    }
    final next = session.applyMobile(data);
    if (identical(next, session)) return;
    session = next;
    activeDevice = next.hostId;
    _refresh();
  }

  void _start(int id, String? deviceId, SessionCore core) {
    _launchId = id;
    activeDevice = deviceId;
    session =
        RemoteSession(hostId: deviceId, phase: ClientSessionPhase.connecting);
    phase = core.phase;
    _coverRead++;
    _refresh();
  }

  void _finish(SessionCore core) {
    _launchId = null;
    session = const RemoteSession();
    phase = core.phase;
    activeDevice = null;
    _refresh();
    unawaited(_syncCovers(_discovery ?? Future<void>.value()));
  }

  Future<void> loadPreferences() async {
    final player = _player;
    if (_disposed || player is! PlayerUpdates) return;
    final read = ++_preferenceRead;
    try {
      final result = await (player as PlayerUpdates).readPreferences();
      if (_disposed || read != _preferenceRead) return;
      preferences = result;
      _refresh();
    } on MissingPluginException {
      // An older editor can still open without a preview.
    } on PlatformException {
      // Keep the last saved preview on a transient native error.
    }
  }

  final SessionCore Function() _loadCore;
  final Player _player;
  final _known = <String, NearbyDevice>{};
  final _paired = <String, PairedDeviceCover>{};
  Set<String> _visible = {};
  SessionCore? _core;
  Future<void>? _discovery;
  SessionPhase phase = SessionPhase.idle;
  String? activeDevice;
  String? discoveryError;
  bool _silent = false;
  bool get scanning => _discovery != null && !_silent;
  bool scanned = false;
  bool _disposed = false;
  int _coverRead = 0;
  bool _devicesPageActive = true;
  bool _locating = false;
  int _lookup = 0;
  bool get locating => _locating;
  bool get busy => _locating || phase != SessionPhase.idle;

  bool get canPlayCover => _devicesPageActive && !busy;
  PairedDeviceCover? coverFor(String id) => _paired[id];
  bool isPaired(String id) => _paired.containsKey(id);
  bool isOnlineOnLan(String id) => _visible.contains(id);

  DeviceGroups<NearbyDevice, NearbyDevice> get groups => DeviceGroups(
      saved: _paired.values.map((record) => record.device),
      visible: (d) => _visible.contains(d.id),
      discovered: nearby);

  List<NearbyDevice> get previouslySeenUnpaired => _known.values
      .where((d) => !_visible.contains(d.id) && !_paired.containsKey(d.id))
      .toList();

  void setDevicesPageActive(bool active) {
    if (_devicesPageActive == active) return;
    _devicesPageActive = active;
    if (!active) {
      _coverRead++;
      _lookup++;
      _locating = false;
    }
    _refresh();
  }

  List<NearbyDevice> get nearby =>
      _known.values.where((d) => _visible.contains(d.id)).toList();
  List<NearbyDevice> get unavailable => [
        ..._known.values.where((d) => !_visible.contains(d.id)),
        for (final entry in _paired.entries)
          if (!_known.containsKey(entry.key)) entry.value.device
      ];

  Future<void> discover({bool background = false}) {
    if (_disposed || !canPlayCover) return Future.value();
    final pending = _discovery;
    if (pending != null) return pending;
    _silent = background && scanned;
    final request = _discovery = _scan();
    unawaited(_syncCovers(request));
    if (!_silent) _refresh();
    return request;
  }

  // The native bridge recreates objects on each scan. Compare their visible
  // contents, including authenticated metadata and content-addressed paths.
  static bool _sameDevice(NearbyDevice? a, NearbyDevice b) =>
      a != null && a.id == b.id && a.name == b.name && a.host == b.host;

  static bool _sameCover(PairedDeviceCover? a, PairedDeviceCover b) =>
      a != null &&
      _sameDevice(a.device, b.device) &&
      a.motionPath == b.motionPath &&
      a.posterPath == b.posterPath &&
      a.info.platform == b.info.platform &&
      setEquals(a.info.roles, b.info.roles) &&
      a.info.privacy == b.info.privacy &&
      a.info.reason == b.info.reason;

  // Restore paired records immediately, even while discovery is still waiting
  // for a LAN response. A cover request never holds up the list or a launch.
  Future<void> _syncCovers(Future<void> discovery) async {
    if (!canPlayCover || _disposed) return;
    final read = ++_coverRead;
    try {
      final records = await _player.loadPairedCovers();
      if (_disposed || read != _coverRead) return;
      if (_paired.length != records.length ||
          records.any((r) => !_sameCover(_paired[r.device.id], r))) {
        _paired
          ..clear()
          ..addEntries(records.map((r) => MapEntry(r.device.id, r)));
        _refresh();
      }
      await discovery;
      if (_disposed || !canPlayCover || read != _coverRead) return;
      await Future.wait(nearby
          .where((device) => _paired.containsKey(device.id))
          .map((d) => _updateCover(d, read)));
    } catch (_) {
      // Discovery and local display remain available with an older bridge.
    }
  }

  Future<void> _updateCover(NearbyDevice device, int read) async {
    try {
      final result = await _player.refreshDeviceCover(device);
      if (_disposed || read != _coverRead) return;
      if (result == null) {
        if (_paired.remove(device.id) == null) return;
      } else {
        if (result.device.id != device.id ||
            _sameCover(_paired[device.id], result)) {
          return;
        }
        _paired[device.id] = result;
      }
      _refresh();
    } catch (_) {
      // A transient error can occur after an online host leaves the LAN.
    }
  }

  Future<void> _scan() async {
    var changed = false;
    try {
      final devices = await Future.sync(_player.discover);
      if (_disposed) return;
      final visible = {for (final device in devices) device.id};
      changed = discoveryError != null || !setEquals(_visible, visible);
      _visible = visible;
      for (final device in devices) {
        if (!_sameDevice(_known[device.id], device)) changed = true;
        _known[device.id] = device;
      }
      discoveryError = null;
    } catch (_) {
      changed = _visible.isNotEmpty || discoveryError == null;
      _visible = {};
      discoveryError = '设备发现暂时不可用，请检查 Wi-Fi 后重新查找。';
    } finally {
      _discovery = null;
      scanned = true;
      if (!_silent || changed) _refresh();
    }
  }

  Future<String?> openSettings() async {
    if (_disposed || phase != SessionPhase.idle) return null;
    try {
      await _player.openSettings();
    } catch (_) {
      return '播放设置未能打开，请重试。';
    }
    return null;
  }

  Future<String?> openWanSettings(String deviceId) async {
    if (_disposed || busy || !_paired.containsKey(deviceId)) {
      return null;
    }
    try {
      await _player.openWanSettings(deviceId);
      return null;
    } catch (_) {
      return '无法打开这台电脑的连接设置。';
    }
  }

  static const _pairCodeAlphabet = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';

  static String? normalizePairCode(String input) {
    final normalized = pairCodePrefix(input);
    return normalized?.length == 8 ? normalized : null;
  }

  static String? pairCodePrefix(String input) {
    final buffer = StringBuffer();
    for (final unit in input.toUpperCase().codeUnits) {
      final ch = String.fromCharCode(unit);
      if (ch == ' ' || ch == '-' || ch == '\t' || ch == '\r' || ch == '\n') {
        continue;
      }
      if (!_pairCodeAlphabet.contains(ch)) return null;
      buffer.write(ch);
    }
    return buffer.length <= 8 ? buffer.toString() : null;
  }

  Future<String?> inspectPairSignal(String profile) async {
    if (_disposed || phase != SessionPhase.idle) return null;
    try {
      return await _player.inspectPairSignal(profile);
    } on PlatformException {
      return null;
    }
  }

  Future<String?> connectPairCode(String rawCode,
      {String? signalProfile}) async {
    if (_disposed || _locating || phase != SessionPhase.idle) return null;
    final code = normalizePairCode(rawCode);
    if (code == null) {
      return '配对码格式无效，请输入电脑端显示的 8 位配对码。';
    }
    final SessionCore core;
    final int attemptId;
    try {
      core = _core ??= _loadCore();
      // Reserve the single local player seat without placing the one-time code in the seat target.
      attemptId = core.begin('wan-pair.invalid');
    } catch (_) {
      return '连接组件不可用，请重新安装 FlashLink。';
    }
    if (attemptId <= 0) {
      return attemptId == -2 ? '已有连接正在进行，请先返回设备页。' : '暂时无法发起跨网配对，请稍后重试。';
    }
    _start(attemptId, null, core);
    try {
      await _player.launchPairCode(code, attemptId, () {
        if (core.event(attemptId, PlayerEvent.opened)) {
          phase = core.phase;
          _refresh();
        }
      }, signalProfile: signalProfile);
      core.event(attemptId, PlayerEvent.returned);
    } on PlatformException catch (error) {
      core.event(attemptId, PlayerEvent.launchFailed);
      return error.message?.trim().isNotEmpty == true
          ? error.message
          : '跨网配对未完成，请重试。';
    } catch (_) {
      core.event(attemptId, PlayerEvent.launchFailed);
      return '跨网配对未能开始，请重试。';
    } finally {
      _finish(core);
    }
    return null;
  }

  Future<String?> connect(NearbyDevice device) async {
    if (_locating) return null;
    final target = _visible.contains(device.id)
        ? _known[device.id]
        : _paired[device.id]?.device;
    return target == null ? null : _launch(target);
  }

  void cancelLookup() {
    if (!_locating) return;
    _lookup++;
    _locating = false;
    _refresh();
  }

  Future<String?> connectAddress(String address) async {
    if (_disposed || busy) return null;
    final lookup = ++_lookup;
    _locating = true;
    _refresh();
    try {
      final matches = await _player.discover(address: address);
      if (_disposed || lookup != _lookup || !_devicesPageActive) return null;
      if (matches.isEmpty) return '这台电脑没有应答，请检查 IP 并确认主机已就绪。';
      if (matches.length != 1) return '这个地址返回了多个设备，请确认电脑 IP 后重试。';
      return _launch(matches.single);
    } on PlatformException catch (e) {
      if (lookup != _lookup) return null;
      return e.message ?? '无法连接这台电脑，请检查局域网。';
    } on FormatException {
      if (lookup != _lookup) return null;
      return '电脑返回的设备信息无效，请检查 IP 后重试。';
    } finally {
      if (lookup == _lookup) {
        _locating = false;
        _refresh();
      }
    }
  }

  Future<String?> _launch(NearbyDevice target) async {
    if (_disposed || phase != SessionPhase.idle) return null;
    final SessionCore core;
    final int attemptId;
    try {
      core = _core ??= _loadCore();
      attemptId = core.begin(target.host);
    } catch (_) {
      return '连接组件不可用，请重新安装 FlashLink。';
    }
    if (attemptId <= 0) {
      return attemptId == -2 ? '已有连接正在进行，请先返回设备页。' : '暂时无法连接这台电脑，请刷新设备列表。';
    }
    _start(attemptId, target.id, core);
    try {
      await _player.launch(
          core.target(attemptId), target.name, target.id, attemptId, () {
        if (core.event(attemptId, PlayerEvent.opened)) {
          phase = core.phase;
          _refresh();
        }
      });
      core.event(attemptId, PlayerEvent.returned);
    } on PlatformException catch (error) {
      core.event(attemptId, PlayerEvent.launchFailed);
      return error.message?.trim().isNotEmpty == true
          ? error.message
          : '连接未完成，请重试。';
    } catch (_) {
      core.event(attemptId, PlayerEvent.launchFailed);
      return '连接未能开始，请重试。';
    } finally {
      _finish(core);
    }
    return null;
  }

  void _refresh() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    final player = _player;
    if (player is PlayerUpdates) (player as PlayerUpdates).onSession = null;
    super.dispose();
  }
}
