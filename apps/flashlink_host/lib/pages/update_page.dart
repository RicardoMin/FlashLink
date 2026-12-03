import 'dart:async';

import 'package:flashlink/design.dart';
import 'package:flutter/material.dart';

import '../controller.dart';
import '../protocol.dart';
import '../widgets/common.dart';

/// Update center: status, download progress and the pending offer.
class UpdatePage extends StatelessWidget {
  const UpdatePage({
    super.key,
    required this.controller,
    required this.layout,
  });

  final HostUiController controller;
  final FlLayout layout;

  static const double _maxWidth = 980;

  @override
  Widget build(BuildContext context) {
    final snapshot = controller.snapshot;
    final offer = controller.visibleOffer;
    return SingleChildScrollView(
      padding: layout.pagePadding,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FlEntrance(
                index: 0,
                child: HostPageHeader(
                  title: '更新中心',
                  subtitle: '检查、下载并安装最新的主机版本。更新期间已连接的设备会收到提示。',
                  trailing: [
                    if (snapshot != null)
                      FlChip(
                        label: '当前版本 ${snapshot.hostVersion}',
                        icon: Icons.info_outline_rounded,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: FlSpace.xl),
              if (snapshot == null)
                const FlEntrance(
                  index: 1,
                  child: FlEmptyState(
                    icon: Icons.system_update_alt_rounded,
                    title: '尚未获取更新状态',
                    message: '连接主机后即可检查新版本。',
                  ),
                )
              else ...[
                FlEntrance(
                  index: 1,
                  child: _UpdateStatusCard(
                    controller: controller,
                    update: snapshot.update,
                  ),
                ),
                if (offer != null) ...[
                  const SizedBox(height: FlSpace.lg),
                  FlEntrance(
                    index: 2,
                    child: _OfferCard(
                      controller: controller,
                      offer: offer,
                    ),
                  ),
                ],
                const SizedBox(height: FlSpace.lg),
                const FlEntrance(
                  index: 3,
                  child: _UpdateNotesCard(),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _UpdateStatusCard extends StatelessWidget {
  const _UpdateStatusCard({required this.controller, required this.update});

  final HostUiController controller;
  final UpdateInfo update;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    final (label, icon, color) = switch (update.state) {
      UpdateState.idle => ('空闲', Icons.verified_rounded, palette.offline),
      UpdateState.checking => ('正在检查', Icons.radar_rounded, palette.blue),
      UpdateState.available => ('有新版本', Icons.new_releases_rounded, palette.pink),
      UpdateState.downloading => ('正在下载', Icons.downloading_rounded, palette.blue),
      UpdateState.ready => ('可以安装', Icons.rocket_launch_rounded, palette.online),
    };
    final progress = update.progress;
    final busy = update.state == UpdateState.checking ||
        update.state == UpdateState.downloading;
    return FlCard(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              FlIconBadge(icon, size: 46, pink: update.state == UpdateState.available),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          label,
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        const SizedBox(width: 10),
                        FlChip(label: _stateWireLabel(update.state)),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      update.text.isEmpty ? '尚未检查更新。' : update.text,
                      style: TextStyle(color: palette.muted, height: 1.5),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Tooltip(
                message: busy ? '更新器正在工作' : '立即检查新版本',
                child: OutlinedButton.icon(
                  key: const ValueKey<String>('check-update'),
                  onPressed: busy
                      ? null
                      : () => unawaited(controller.checkUpdate()),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('检查更新'),
                ),
              ),
            ],
          ),
          if (progress != null || update.state == UpdateState.downloading) ...[
            const SizedBox(height: 18),
            ClipRRect(
              borderRadius: BorderRadius.circular(FlRadius.pill),
              child: LinearProgressIndicator(
                value: progress?.fraction,
                minHeight: 8,
                color: color,
                backgroundColor: color.withValues(alpha: .15),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    progress == null
                        ? '正在下载更新…'
                        : '${_formatBytes(progress.done)} / ${_formatBytes(progress.total)}',
                    style: TextStyle(fontSize: 12.5, color: palette.muted),
                  ),
                ),
                if (progress?.fraction != null)
                  Text(
                    '${(progress!.fraction! * 100).round()}%',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: color,
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _OfferCard extends StatelessWidget {
  const _OfferCard({required this.controller, required this.offer});

  final HostUiController controller;
  final OfferInfo offer;

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return FlCard(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const FlIconBadge(Icons.new_releases_rounded, pink: true),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '可用版本 ${offer.version}',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      offer.from.isEmpty ? '来自官方更新通道' : '来自 ${offer.from}',
                      style: TextStyle(fontSize: 12.5, color: palette.muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: palette.paper,
              borderRadius: BorderRadius.circular(FlRadius.sm),
              border: Border.all(color: palette.outline),
            ),
            child: SelectableText(
              offer.notes.isEmpty ? '本次更新没有提供额外的说明。' : offer.notes,
              style: TextStyle(
                fontSize: 13,
                height: 1.6,
                color: palette.ink,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  key: const ValueKey<String>('update-accept'),
                  onPressed: () => unawaited(controller.respondUpdate(true)),
                  icon: const Icon(Icons.download_rounded, size: 19),
                  label: const Text('立即更新'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey<String>('update-later'),
                  onPressed: () => unawaited(controller.respondUpdate(false)),
                  icon: const Icon(Icons.schedule_rounded, size: 18),
                  label: const Text('稍后提醒'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _UpdateNotesCard extends StatelessWidget {
  const _UpdateNotesCard();

  @override
  Widget build(BuildContext context) {
    final palette = FlPalette.of(context);
    return FlCard(
      padding: const EdgeInsets.all(18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const FlIconBadge(Icons.verified_user_outlined),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '安全更新',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 4),
                Text(
                  '更新包由主机下载并校验。下载完成后主机可以自动重启安装，已连接的手机或平板会暂时断开并在完成后恢复。',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.55,
                    color: palette.muted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _stateWireLabel(UpdateState state) => switch (state) {
      UpdateState.idle => 'idle',
      UpdateState.checking => 'checking',
      UpdateState.available => 'available',
      UpdateState.downloading => 'downloading',
      UpdateState.ready => 'ready',
    };

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = <String>['B', 'KiB', 'MiB', 'GiB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  if (unit == 0) return '${value.round()} ${units[unit]}';
  return '${value.toStringAsFixed(1)} ${units[unit]}';
}
