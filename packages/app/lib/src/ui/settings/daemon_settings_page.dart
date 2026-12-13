import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../push/push_platform.dart';
import '../../scope.dart';
import '../../state/daemon_config_store.dart';
import '../../state/push_store.dart';
import '../toast.dart';

/// Preset inactivity timeouts for idle session sleep, in minutes; 0 = never.
const List<int> kAutoSleepPresetMinutes = <int>[0, 15, 30, 60, 120, 300];

/// Human-readable label for a whole-minute idle-sleep timeout.
String formatAutoSleepMinutes(int minutes) => switch (minutes) {
  0 => 'Never',
  15 => '15 minutes',
  30 => '30 minutes',
  60 => '1 hour',
  final int m when m % 60 == 0 => '${m ~/ 60} hours',
  1 => '1 minute',
  final int m => '$m minutes',
};

/// Daemon-level runtime settings page (idle session auto-sleep and per-daemon
/// mobile push notifications).
class DaemonSettingsPage extends StatefulWidget {
  const DaemonSettingsPage({
    super.key,
    required this.daemonId,
    required this.daemonName,
  });

  final String daemonId;
  final String daemonName;

  @override
  State<DaemonSettingsPage> createState() => _DaemonSettingsPageState();
}

class _DaemonSettingsPageState extends State<DaemonSettingsPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((Duration _) => _refresh());
  }

  Future<void> _refresh() async {
    final AppData data = AppScope.of(context);
    try {
      await Future.wait<void>(<Future<void>>[
        data.daemonConfig.refreshSettings(widget.daemonId),
        data.push.refreshDevices(widget.daemonId),
        if (data.push.isSupported) data.push.refreshPlatformStatus(),
      ]);
    } on Object catch (error) {
      if (mounted) {
        showToast(context, error.toString(), tone: ToastTone.error);
      }
    }
  }

  Future<void> _selectSleepMinutes(int minutes) async {
    final DaemonConfigStore store = AppScope.of(context).daemonConfig;
    try {
      await store.setAutoSleepMinutes(widget.daemonId, minutes);
      if (!mounted) return;
      showToast(
        context,
        minutes == 0
            ? 'Automatic session sleep disabled'
            : 'Idle sessions sleep after ${formatAutoSleepMinutes(minutes)}',
        tone: ToastTone.success,
      );
    } on Object catch (error) {
      if (mounted) {
        showToast(context, error.toString(), tone: ToastTone.error);
      }
    }
  }

  Future<void> _toggleMobilePush(bool enabled) async {
    final DaemonConfigStore store = AppScope.of(context).daemonConfig;
    try {
      await store.setMobilePushEnabled(widget.daemonId, enabled);
      if (!mounted) return;
      showToast(
        context,
        enabled
            ? 'Mobile push notifications enabled'
            : 'Mobile push notifications disabled',
        tone: ToastTone.success,
      );
    } on Object catch (error) {
      if (mounted) {
        showToast(context, error.toString(), tone: ToastTone.error);
      }
    }
  }

  Future<void> _requestPermission() async {
    final PushStore push = AppScope.of(context).push;
    try {
      final PushPermissionStatus status = await push
          .requestPermissionAndRegister();
      if (!mounted) return;
      if (status == PushPermissionStatus.granted) {
        await push.refreshDevices(widget.daemonId);
        if (!mounted) return;
        showToast(
          context,
          'Notifications enabled on this phone',
          tone: ToastTone.success,
        );
      } else {
        showToast(
          context,
          'Notification permission denied. Enable it in Android settings.',
          tone: ToastTone.error,
        );
      }
    } on Object catch (error) {
      if (mounted) {
        showToast(context, error.toString(), tone: ToastTone.error);
      }
    }
  }

  Future<void> _registerThisDevice() async {
    final PushStore push = AppScope.of(context).push;
    try {
      await push.registerCurrentDevice(widget.daemonId);
      if (!mounted) return;
      showToast(
        context,
        'Registered this phone on ${widget.daemonName}',
        tone: ToastTone.success,
      );
    } on Object catch (error) {
      if (mounted) {
        showToast(context, error.toString(), tone: ToastTone.error);
      }
    }
  }

  Future<void> _removeDevice(PushDevice device) async {
    final PushStore push = AppScope.of(context).push;
    try {
      await push.removeDevice(widget.daemonId, device.id);
      if (!mounted) return;
      showToast(
        context,
        'Removed ${device.name ?? 'device'}',
        tone: ToastTone.info,
      );
    } on Object catch (error) {
      if (mounted) {
        showToast(context, error.toString(), tone: ToastTone.error);
      }
    }
  }

  Future<void> _sendTestPush() async {
    final PushStore push = AppScope.of(context).push;
    try {
      final PushTestResult result = await push.sendTest(widget.daemonId);
      if (!mounted) return;
      if (result.sent > 0 && result.failed == 0) {
        showToast(
          context,
          result.sent == 1
              ? 'Test notification sent'
              : 'Test notification sent to ${result.sent} devices',
          tone: ToastTone.success,
        );
      } else if (result.sent > 0) {
        showToast(
          context,
          'Sent to ${result.sent}, failed for ${result.failed}'
          '${result.removed > 0 ? ' (${result.removed} stale removed)' : ''}',
          tone: ToastTone.info,
        );
      } else {
        showToast(
          context,
          result.removed > 0
              ? 'Registered device token expired and was removed'
              : 'Could not deliver test notification',
          tone: ToastTone.error,
        );
      }
    } on Object catch (error) {
      if (mounted) {
        showToast(context, error.toString(), tone: ToastTone.error);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final DaemonConfigStore store = data.daemonConfig;
    final PushStore push = data.push;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text('${widget.daemonName} Settings')),
      body: ListenableBuilder(
        listenable: Listenable.merge(<Listenable>[store, push]),
        builder: (BuildContext context, Widget? _) {
          final DaemonSettings? settings = store.settingsFor(widget.daemonId);
          final bool loading =
              store.isLoadingSettings(widget.daemonId) && settings == null;
          final bool saving = store.isSavingSettings(widget.daemonId);
          final int current =
              settings?.autoSleepMinutes ?? kDefaultAutoSleepMinutes;
          final bool mobilePushEnabled =
              settings?.mobilePushEnabled ?? kDefaultMobilePushEnabled;
          final List<int> options = <int>[
            ...kAutoSleepPresetMinutes,
            if (!kAutoSleepPresetMinutes.contains(current)) current,
          ];
          final List<PushDevice> devices = push.devicesFor(widget.daemonId);
          final bool loadingDevices =
              push.isLoadingDevices(widget.daemonId) && devices.isEmpty;
          final bool testingPush = push.isTesting(widget.daemonId);

          return RefreshIndicator(
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(16),
              children: <Widget>[
                Text('Idle sessions', style: textTheme.headlineSmall),
                const SizedBox(height: 8),
                Text(
                  'Put idle session agents to sleep to free memory. '
                  'Conversations stay where they are and wake automatically '
                  'when you send a message or choose Wake. Sessions running '
                  'background tasks never sleep automatically.',
                  style: textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 20),
                if (loading)
                  const Center(child: CircularProgressIndicator())
                else
                  Card(
                    clipBehavior: Clip.antiAlias,
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              const Icon(Icons.bedtime_outlined, size: 20),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Sleep idle sessions after',
                                  style: textTheme.titleMedium,
                                ),
                              ),
                              if (saving)
                                const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: <Widget>[
                              for (final int minutes in options)
                                ChoiceChip(
                                  key: ValueKey<String>(
                                    'auto-sleep-option-$minutes',
                                  ),
                                  label: Text(formatAutoSleepMinutes(minutes)),
                                  selected: current == minutes,
                                  onSelected: saving
                                      ? null
                                      : (bool selected) {
                                          if (selected && current != minutes) {
                                            _selectSleepMinutes(minutes);
                                          }
                                        },
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                const SizedBox(height: 28),
                Text(
                  'Mobile push notifications',
                  style: textTheme.headlineSmall,
                ),
                const SizedBox(height: 8),
                Text(
                  'Notify registered Android devices via speeddial.sh when a '
                  'turn finishes, an agent requests permission or asks a '
                  'question, a turn fails, or a Buddy replies.',
                  style: textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  clipBehavior: Clip.antiAlias,
                  child: SwitchListTile(
                    key: const ValueKey<String>('mobile-push-switch'),
                    secondary: Icon(
                      mobilePushEnabled
                          ? Icons.notifications_active_outlined
                          : Icons.notifications_off_outlined,
                    ),
                    title: const Text('Send mobile push notifications'),
                    subtitle: Text(
                      mobilePushEnabled
                          ? 'Active for ${widget.daemonName}'
                          : 'Paused for ${widget.daemonName}',
                    ),
                    value: mobilePushEnabled,
                    onChanged: saving ? null : _toggleMobilePush,
                  ),
                ),
                if (push.isSupported) ...<Widget>[
                  const SizedBox(height: 12),
                  _ThisPhonePushCard(
                    daemonName: widget.daemonName,
                    push: push,
                    registered: push.isCurrentDeviceRegisteredOn(
                      widget.daemonId,
                    ),
                    onRequestPermission: _requestPermission,
                    onRegister: _registerThisDevice,
                  ),
                ],
                const SizedBox(height: 12),
                Card(
                  clipBehavior: Clip.antiAlias,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            const Icon(Icons.smartphone_outlined, size: 20),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Registered devices',
                                style: textTheme.titleMedium,
                              ),
                            ),
                            OutlinedButton(
                              key: const ValueKey<String>('push-send-test'),
                              onPressed: devices.isEmpty || testingPush
                                  ? null
                                  : _sendTestPush,
                              child: testingPush
                                  ? const SizedBox.square(
                                      dimension: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Text('Send test'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        if (loadingDevices)
                          const Center(
                            child: Padding(
                              padding: EdgeInsets.symmetric(vertical: 8),
                              child: CircularProgressIndicator(),
                            ),
                          )
                        else if (devices.isEmpty)
                          Text(
                            'No Android devices registered yet. Connect to '
                            '${widget.daemonName} from the SpeedDial Android '
                            'app with notifications allowed to register it.',
                            style: textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          )
                        else
                          Column(
                            children: <Widget>[
                              for (int i = 0; i < devices.length; i += 1) ...<Widget>[
                                if (i > 0) const Divider(height: 1),
                                _RegisteredDeviceRow(
                                  device: devices[i],
                                  isCurrentDevice:
                                      devices[i].id == push.deviceId,
                                  onRemove: () => _removeDevice(devices[i]),
                                ),
                              ],
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _ThisPhonePushCard extends StatelessWidget {
  const _ThisPhonePushCard({
    required this.daemonName,
    required this.push,
    required this.registered,
    required this.onRequestPermission,
    required this.onRegister,
  });

  final String daemonName;
  final PushStore push;
  final bool registered;
  final VoidCallback onRequestPermission;
  final VoidCallback onRegister;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;

    if (!push.isConfigured) {
      return Card(
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(Icons.info_outline, size: 20, color: scheme.onSurfaceVariant),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Firebase is not configured in this Android build. Drop '
                  'google-services.json into packages/app/android/app/ and '
                  'rebuild to receive FCM push notifications.',
                  style: textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (push.permission != PushPermissionStatus.granted) {
      return Card(
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: <Widget>[
              Icon(Icons.notifications_none, size: 20, color: scheme.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  push.permission == PushPermissionStatus.denied
                      ? 'Notifications are blocked for SpeedDial on this phone.'
                      : 'Allow notifications on this phone to register it for '
                            'mobile push alerts.',
                  style: textTheme.bodyMedium,
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.tonal(
                key: const ValueKey<String>('push-request-permission'),
                onPressed: onRequestPermission,
                child: const Text('Allow'),
              ),
            ],
          ),
        ),
      );
    }

    if (registered) {
      return Card(
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: <Widget>[
              Icon(Icons.check_circle_outline, size: 20, color: scheme.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'This phone is registered on $daemonName.',
                  style: textTheme.bodyMedium,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: <Widget>[
            Icon(Icons.phonelink_ring_outlined, size: 20, color: scheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                'This phone is ready to register on $daemonName.',
                style: textTheme.bodyMedium,
              ),
            ),
            const SizedBox(width: 12),
            FilledButton.tonal(
              key: const ValueKey<String>('push-register-device'),
              onPressed: onRegister,
              child: const Text('Register'),
            ),
          ],
        ),
      ),
    );
  }
}

class _RegisteredDeviceRow extends StatelessWidget {
  const _RegisteredDeviceRow({
    required this.device,
    required this.isCurrentDevice,
    required this.onRemove,
  });

  final PushDevice device;
  final bool isCurrentDevice;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    final DateTime local = device.updatedAt.toLocal();
    final String updated =
        '${local.year}-${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')} '
        '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        device.name ?? 'Android device',
                        style: textTheme.bodyLarge,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (isCurrentDevice) ...<Widget>[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primaryContainer,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          'This phone',
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '${device.platform.wire.toUpperCase()} · Updated $updated',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            key: ValueKey<String>('push-device-remove-${device.id}'),
            tooltip: 'Remove device',
            icon: const Icon(Icons.delete_outline, size: 20),
            onPressed: onRemove,
          ),
        ],
      ),
    );
  }
}
