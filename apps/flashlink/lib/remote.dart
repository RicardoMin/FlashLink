/// Presentation model shared by the mobile and desktop adapters. It never
/// opens a channel, chooses a transport, or starts a player.
enum DevicePlatform {
  unknown('电脑'),
  windows('Windows'),
  macos('macOS'),
  linux('Linux'),
  android('Android'),
  ios('iOS'),
  ipados('iPadOS');

  const DevicePlatform(this.label);
  final String label;
}

enum PrivacyAvailability { unknown, available, unavailable, unsupported }

final class RemoteDeviceInfo {
  const RemoteDeviceInfo({
    this.platform = DevicePlatform.unknown,
    this.roles = const {},
    this.privacy = PrivacyAvailability.unknown,
    this.reason = '',
  });
  final DevicePlatform platform;
  final Set<String> roles;
  final PrivacyAvailability privacy;
  final String reason;

  // Discovery never supplies this object. Cached records are identity-only.
  factory RemoteDeviceInfo.read(Object? data, {bool live = false}) {
    if (data is! Map) return const RemoteDeviceInfo();
    final roles = data['roles'];
    final known = roles is List
        ? roles
            .whereType<String>()
            .where((r) => r == 'host' || r == 'client')
            .toSet()
        : <String>{};
    final reason = data['reason'];
    return RemoteDeviceInfo(
      platform: DevicePlatform.values
              .where((v) => v.name == data['platform'])
              .firstOrNull ??
          DevicePlatform.unknown,
      roles: Set.unmodifiable(known),
      privacy: !live || !known.contains('host')
          ? PrivacyAvailability.unknown
          : switch (data['privacy']) {
              'available' when reason == 'none' =>
                PrivacyAvailability.available,
              'unavailable' => PrivacyAvailability.unavailable,
              'unsupported' => PrivacyAvailability.unsupported,
              _ => PrivacyAvailability.unknown,
            },
      reason: live && reason is String ? reason : '',
    );
  }

  String get description => [
        platform.label,
        if (roles.contains('host')) '被控端',
        if (roles.contains('client')) '控制端',
      ].join(' · ');

  String? get privacyHint => switch (privacy) {
        PrivacyAvailability.unavailable => switch (reason) {
            'heartbeat_required' => '防窥需要当前设备保持会话心跳',
            'stream_required' => '请先进入桌面再使用防窥',
            'locked' => '请先解锁被控电脑',
            'busy' => '显示状态切换中，请稍后重试',
            _ => '防窥暂不可用',
          },
        PrivacyAvailability.available => '支持防窥',
        _ => null,
      };
}

abstract interface class RemoteDevice {
  String get id;
  String get name;
}

/// Keep an authenticated alias even if discovery races the paired list.
/// Discovery and saved records may have entirely different native payloads.
final class DeviceGroups<P extends RemoteDevice, D extends RemoteDevice> {
  DeviceGroups({
    required Iterable<P> saved,
    required Iterable<D> discovered,
    required bool Function(P) visible,
    bool Function(D)? alreadyPaired,
  }) {
    final pairedIds = <String>{};
    final offline = <P>[];
    for (final host in saved) {
      if (host.id.isEmpty || !pairedIds.add(host.id)) continue;
      (visible(host) ? online : offline).add(host);
    }
    paired.addAll(online);
    paired.addAll(offline);
    for (final host in discovered) {
      if (host.id.isNotEmpty &&
          !(alreadyPaired?.call(host) ?? false) &&
          pairedIds.add(host.id)) {
        nearby.add(host);
      }
    }
  }
  final paired = <P>[];
  final online = <P>[];
  final nearby = <D>[];
}

enum ClientSessionPhase {
  idle,
  connecting,
  pairing,
  streaming,
  failed;

  static ClientSessionPhase parse(Object? value) => switch (value) {
        'connecting' ||
        'preparing' ||
        'starting' ||
        'waiting_for_frame' ||
        'switching' ||
        'backoff' ||
        'stopping' ||
        'releasing' =>
          connecting,
        'pairing' || 'authorizing' => pairing,
        'streaming' || 'playing' => streaming,
        'failed' => failed,
        _ => idle,
      };
}

enum FailureCategory {
  none,
  hostOffline,
  authRevoked,
  connectionSetupFailed,
  directConnectFailed,
  relayFailed,
  streamConnectionFailed,
  signalingUnavailable,
  pairingFailed,
  playerFailed;

  static FailureCategory parse(Object? value) => switch (value) {
        'host_offline' => hostOffline,
        'auth_revoked' || 'revoked' || 'identity' => authRevoked,
        'connection_setup_failed' || 'setup' => connectionSetupFailed,
        'direct_connect_failed' => directConnectFailed,
        'relay_failed' => relayFailed,
        'stream_connection_failed' ||
        'network' ||
        'expired' =>
          streamConnectionFailed,
        'signaling_unavailable' => signalingUnavailable,
        'pairing_failed' || 'pairing_timeout' => pairingFailed,
        'player_failed' || 'player' => playerFailed,
        _ => none,
      };
}

class RemoteSession {
  const RemoteSession({
    this.phase = ClientSessionPhase.idle,
    this.hostId,
    this.attemptId,
    this.actualPath,
    this.transport,
    this.failureCategory = FailureCategory.none,
    this.canRetry = false,
    this.retryCount = 0,
    bool? canCancel,
    this.needsPairCode = false,
    this.device = const RemoteDeviceInfo(),
    this.step = '',
  }) : _canCancel = canCancel;
  final ClientSessionPhase phase;
  final String? hostId, actualPath, transport;
  final int? attemptId;
  final FailureCategory failureCategory;
  final bool canRetry, needsPairCode;
  final int retryCount;
  final bool? _canCancel;
  final RemoteDeviceInfo device;
  final String step;

  bool get busy =>
      phase == ClientSessionPhase.connecting ||
      phase == ClientSessionPhase.pairing ||
      phase == ClientSessionPhase.streaming;
  bool get retryAllowed =>
      phase == ClientSessionPhase.failed && canRetry && !needsPairCode;
  bool get canCancel => busy && (_canCancel ?? true);
  String get progress => switch (phase) {
        ClientSessionPhase.idle => '',
        ClientSessionPhase.streaming => '正在控制',
        ClientSessionPhase.pairing => '请在被控电脑核对确认码',
        ClientSessionPhase.failed => switch (failureCategory) {
            FailureCategory.hostOffline => '无法联系被控电脑',
            FailureCategory.authRevoked => '设备身份验证失败',
            FailureCategory.connectionSetupFailed => '连接准备失败',
            FailureCategory.directConnectFailed => '无法建立直连',
            FailureCategory.relayFailed => '个人中继连接失败',
            FailureCategory.streamConnectionFailed => '串流连接失败',
            FailureCategory.signalingUnavailable => '信令请求失败',
            FailureCategory.pairingFailed => '配对未完成',
            FailureCategory.playerFailed => '播放器异常',
            FailureCategory.none => '连接异常',
          },
        ClientSessionPhase.connecting => switch (step) {
            'waiting_for_frame' => '等待首帧…',
            'switching' => '正在切换线路…',
            'backoff' when retryCount > 0 => '等待第 $retryCount 次重连…',
            'backoff' => '等待重连…',
            'stopping' || 'releasing' => '正在断开…',
            _ => '正在连接…',
          },
      };

  // The Android launch id and the inner Rust generation have different lifetimes.
  RemoteSession applyMobile(Map data) {
    final generation = data['generation'];
    final raw = data['phase'];
    if (generation is! int ||
        generation <= 0 ||
        generation < (attemptId ?? 0) ||
        raw is! String) {
      return this;
    }
    final failed = raw == 'finished' &&
        data['failureCategory'] != '' &&
        data['failureCategory'] != null &&
        data['failureCategory'] != 'cancelled';
    final next =
        failed ? ClientSessionPhase.failed : ClientSessionPhase.parse(raw);
    if (next == ClientSessionPhase.idle && raw != 'finished') return this;
    final id = data['hostId'];
    if (hostId != null && id is String && id.isNotEmpty && hostId != id) {
      return this;
    }
    final same = generation == attemptId;
    if (same) {
      // A retry starts a new generation. An old snapshot must never revive a
      // retiring player or roll a presented frame back to setup.
      if (step == 'finished' || phase == ClientSessionPhase.failed) return this;
      final retiring = const {'stopping', 'releasing', 'switching', 'backoff'}
          .contains(step);
      final setup = const {
        'preparing',
        'starting',
        'waiting_for_frame',
        'authorizing'
      }.contains(raw);
      if (retiring && (setup || next == ClientSessionPhase.streaming)) {
        return this;
      }
      if (phase == ClientSessionPhase.streaming && setup) return this;
    }
    final playing = next == ClientSessionPhase.streaming;
    String? nonEmpty(Object? value) =>
        value is String && value.isNotEmpty ? value : null;
    return RemoteSession(
      phase: next,
      hostId: hostId ?? nonEmpty(id),
      attemptId: generation,
      step: raw,
      actualPath: nonEmpty(data['actualPath']),
      transport: nonEmpty(data['transport']),
      failureCategory: FailureCategory.parse(data['failureCategory']),
      canRetry: data['canRetry'] == true,
      retryCount: data['retryCount'] is int ? data['retryCount'] : 0,
      canCancel: data['canCancel'] == true,
      needsPairCode: data['needsPairCode'] == true,
      device: playing && same && !data.containsKey('device')
          ? device
          : RemoteDeviceInfo.read(data['device'], live: playing),
    );
  }
}

/// Values saved by the user. Never update them from a temporary encoder target.
final class PlaybackPreferences {
  const PlaybackPreferences({
    required this.width,
    required this.height,
    required this.fps,
    required this.bitrateKbps,
    this.relayBitrateKbps,
    this.autoBitrate = false,
    this.audioRoute,
    this.compatibilityMode,
  });
  final int width, height, fps, bitrateKbps;
  final bool autoBitrate;
  final int? relayBitrateKbps;
  final String? audioRoute;
  final bool? compatibilityMode;

  static PlaybackPreferences? mobile(Map? row) {
    if (row == null) return null;
    final values = [
      row['width'],
      row['height'],
      row['fps'],
      row['bitrateKbps']
    ];
    if (values.any((n) => n is! int || n <= 0)) return null;
    return PlaybackPreferences(
      width: values[0],
      height: values[1],
      fps: values[2],
      bitrateKbps: values[3],
      autoBitrate: row['autoBitrate'] == true,
      audioRoute: row['audioRoute'] is String ? row['audioRoute'] : null,
    );
  }

  String _mbps(int kbps) =>
      kbps % 1000 == 0 ? '${kbps ~/ 1000} Mbps' : '${kbps / 1000} Mbps';

  String get summary => [
        '$width×$height',
        '$fps FPS',
        if (relayBitrateKbps case final relay?)
          '直连 ${_mbps(bitrateKbps)} / 中继 ${_mbps(relay)}'
        else
          '${autoBitrate ? "上限 " : ""}${_mbps(bitrateKbps)}',
        if (audioRoute == 'controller') '本机播放',
        if (audioRoute == 'both') '两端播放',
        if (audioRoute == 'host') '被控端播放',
        if (compatibilityMode != null) compatibilityMode! ? '兼容模式' : '自动选路',
      ].join(' · ');
}
