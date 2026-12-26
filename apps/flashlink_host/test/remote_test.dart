import 'package:flashlink/remote.dart';
import 'package:flashlink_host/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
      'saved identity wins over discovery and an offline pairing stays visible',
      () {
    final snapshot = ClientSnapshot.fromJson({
      'paired': [
        {
          'id': 'mac',
          'name': '小明的 Mac',
          'online_lan': false,
          'device': {
            'platform': 'macos',
            'roles': ['host'],
            'privacy': 'available',
            'reason': 'none'
          }
        },
        {'id': 'pc', 'name': '书房', 'online_lan': true},
      ],
      'discovered': [
        {'id': 'pc', 'name': '新名称'},
        {'id': 'other', 'name': '书房'},
        {'id': 'other', 'name': '书房'},
        {'id': 'missing', 'paired': true},
      ],
    });
    final groups = snapshot.groups;
    expect(groups.online.single.name, '书房');
    expect(groups.nearby.single.id, 'other');
    expect(groups.paired.map((d) => d.id), ['pc', 'mac']);
    expect(groups.paired.last.device.description, 'macOS · 被控端');
    expect(groups.paired.last.device.privacy, PrivacyAvailability.unknown);
    expect(groups.paired.first.device.platform, DevicePlatform.unknown);
  });

  test('native steps and cancellation agree with the desktop bridge', () {
    for (final step in ['waiting_for_frame', 'backoff', 'releasing']) {
      final desktop = ClientSessionInfo.fromJson({
        'phase': 'connecting',
        'step': step,
        'attempt_id': 2,
        'can_cancel': step != 'releasing',
        'retry_count': 1,
      });
      final mobile = const RemoteSession().applyMobile({
        'phase': step,
        'generation': 2,
        'canCancel': step != 'releasing',
        'retryCount': 1,
      });
      expect(desktop.progress, mobile.progress);
      expect(desktop.canCancel, mobile.canCancel);
      expect(desktop.canCancel, step != 'releasing');
    }
    // A pre-upgrade desktop bridge already understood cancel.
    expect(
        ClientSessionInfo.fromJson({'phase': 'connecting'}).canCancel, isTrue);
  });

  test('mobile and desktop snapshots agree on presentation and retry semantics',
      () {
    final desktop = ClientSessionInfo.fromJson({
      'phase': 'streaming',
      'attempt_id': 3,
      'transport': 'quic-v2',
      'actual_path': 'ice_direct',
      'device': {
        'platform': 'windows',
        'roles': ['host', 'client'],
        'privacy': 'available',
        'reason': 'none'
      },
    });
    final mobile = const RemoteSession().applyMobile({
      'phase': 'playing',
      'generation': 3,
      'actualPath': 'ice_direct',
      'transport': 'quic-v2',
    });
    expect(desktop.attemptId, mobile.attemptId);
    expect(desktop.phase, mobile.phase);
    expect(desktop.progress, mobile.progress);
    expect(desktop.actualPath, mobile.actualPath);
    expect(desktop.device.privacy, PrivacyAvailability.available);
    final failure = ClientSessionInfo.fromJson({
      'phase': 'failed',
      'failure_category': 'auth_revoked',
      'needs_pair_code': true,
      'can_retry': true,
    });
    expect(failure.retryAllowed, isFalse);
    expect(
        failure.progress,
        const RemoteSession().applyMobile({
          'generation': 1,
          'phase': 'finished',
          'failureCategory': 'revoked',
        }).progress);
  });
}
