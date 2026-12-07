import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/daemon_config_store.dart';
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

/// Daemon-level runtime settings page (currently idle session auto-sleep).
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
    try {
      await AppScope.of(context).daemonConfig.refreshSettings(widget.daemonId);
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

  @override
  Widget build(BuildContext context) {
    final DaemonConfigStore store = AppScope.of(context).daemonConfig;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text('${widget.daemonName} Settings')),
      body: ListenableBuilder(
        listenable: store,
        builder: (BuildContext context, Widget? _) {
          final DaemonSettings? settings = store.settingsFor(widget.daemonId);
          final bool loading =
              store.isLoadingSettings(widget.daemonId) && settings == null;
          final bool saving = store.isSavingSettings(widget.daemonId);
          final int current =
              settings?.autoSleepMinutes ?? kDefaultAutoSleepMinutes;
          final List<int> options = <int>[
            ...kAutoSleepPresetMinutes,
            if (!kAutoSleepPresetMinutes.contains(current)) current,
          ];
          return RefreshIndicator(
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(16),
              children: <Widget>[
                Text(
                  'Idle sessions',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 8),
                Text(
                  'Put idle session agents to sleep to free memory. '
                  'Conversations stay where they are and wake automatically '
                  'when you send a message or choose Wake. Sessions running '
                  'background tasks never sleep automatically.',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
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
                                  style: Theme.of(context).textTheme.titleMedium,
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
              ],
            ),
          );
        },
      ),
    );
  }
}
