import 'dart:async';

import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/buddy_voice_store.dart';
import '../../theme.dart';
import 'buddy_color.dart';
import 'buddy_status_glyph.dart';

/// In-pane live voice call stage shown at the top of [BuddyChatPane] while
/// talking to that Buddy.
///
/// Reuses [BuddyStatusGlyph] so the flame character blazes while speaking,
/// keeps warm during tool calls, and cools to dormant if the daemon drops.
class BuddyCallStage extends StatefulWidget {
  const BuddyCallStage({
    super.key,
    required this.call,
    required this.dormant,
    required this.onToggleMute,
    required this.onToggleSpeakerphone,
    required this.onEndCall,
  });

  final ActiveBuddyVoiceCall call;
  final bool dormant;
  final VoidCallback onToggleMute;
  final VoidCallback onToggleSpeakerphone;
  final VoidCallback onEndCall;

  @override
  State<BuddyCallStage> createState() => _BuddyCallStageState();
}

class _BuddyCallStageState extends State<BuddyCallStage> {
  Timer? _clock;
  DateTime _now = DateTime.now().toUtc();

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _now = DateTime.now().toUtc());
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final SpeedDialColors colors = theme.speedDialColors;
    final ActiveBuddyVoiceCall call = widget.call;
    final Color? buddyColor = parseBuddyColor(call.buddyColor);
    final Duration elapsed = _now.difference(call.session.startedAt);
    final String elapsedLabel = _formatElapsed(elapsed);
    final String routeLabel = switch (call.audioRoute) {
      'bluetooth' => 'Earbuds',
      'wired' => 'Headset',
      'speaker' => 'Speaker',
      _ => 'Phone',
    };
    final (String phaseLabel, Color phaseColor) = switch (call.phase) {
      BuddyVoiceCallPhase.connecting => ('Connecting…', colors.running),
      BuddyVoiceCallPhase.connected => (
        call.muted ? 'Muted' : 'Live',
        call.muted ? scheme.onSurfaceVariant : scheme.primary,
      ),
      BuddyVoiceCallPhase.reconnecting => (
        'Reconnecting…',
        colors.waitingPermission,
      ),
      BuddyVoiceCallPhase.ending => ('Ending…', scheme.onSurfaceVariant),
    };
    final BuddyStatus glyphStatus = switch (call.phase) {
      BuddyVoiceCallPhase.connecting => BuddyStatus.waking,
      BuddyVoiceCallPhase.reconnecting => BuddyStatus.checking,
      BuddyVoiceCallPhase.ending => BuddyStatus.idle,
      BuddyVoiceCallPhase.connected =>
        call.runningTools.isNotEmpty
            ? BuddyStatus.checking
            : (call.muted ? BuddyStatus.idle : BuddyStatus.onCall),
    };

    return Container(
      key: const Key('buddy-call-stage'),
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 6),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: widget.dormant
              ? colors.border
              : phaseColor.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              BuddyStatusGlyph(
                status: glyphStatus,
                size: 40,
                dormant: widget.dormant,
                glow: call.phase == BuddyVoiceCallPhase.connected && !call.muted,
                color: buddyColor,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            phaseLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                              color: widget.dormant
                                  ? scheme.onSurfaceVariant
                                  : phaseColor,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          elapsedLabel,
                          key: const Key('buddy-call-timer'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: 'IBM Plex Mono',
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${call.session.model} · $routeLabel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (call.runningTools.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: colors.running.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: <Widget>[
                  Icon(Icons.build_outlined, size: 14, color: colors.running),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Running ${call.runningTools.join(', ')}…',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.running,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (call.liveCaption != null && call.liveCaption!.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              key: const Key('buddy-call-caption'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: colors.border),
              ),
              child: Text(
                '${call.captionSpeaker == 'user' ? 'You' : call.buddyName}: '
                '${call.liveCaption}',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
            ),
          ],
          if (call.notice != null && call.notice!.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              call.notice!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.waitingPermission,
              ),
            ),
          ],
          if (widget.dormant) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              'Daemon unreachable — audio stays live, DB/MCP tools paused',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: OutlinedButton.icon(
                  key: const Key('buddy-call-mute-button'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 10,
                    ),
                  ),
                  onPressed: call.phase == BuddyVoiceCallPhase.ending
                      ? null
                      : widget.onToggleMute,
                  icon: Icon(
                    call.muted ? Icons.mic_off : Icons.mic,
                    size: 18,
                  ),
                  label: Text(
                    call.muted ? 'Unmute' : 'Mute',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  key: const Key('buddy-call-speaker-button'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 10,
                    ),
                  ),
                  onPressed: call.phase == BuddyVoiceCallPhase.ending
                      ? null
                      : widget.onToggleSpeakerphone,
                  icon: Icon(
                    call.speakerphone
                        ? Icons.volume_up
                        : (call.audioRoute == 'bluetooth'
                              ? Icons.headphones
                              : Icons.hearing),
                    size: 18,
                  ),
                  label: Text(
                    call.speakerphone ? 'Speaker' : routeLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.icon(
                  key: const Key('buddy-call-end-button'),
                  onPressed: call.phase == BuddyVoiceCallPhase.ending
                      ? null
                      : widget.onEndCall,
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.error,
                    foregroundColor: scheme.onError,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 10,
                    ),
                  ),
                  icon: const Icon(Icons.call_end, size: 18),
                  label: const Text(
                    'End',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Slim persistent top strip shown when a Buddy voice call is active while the
/// user browses another session or Home. Tapping returns straight to the Buddy.
class ActiveBuddyCallStrip extends StatelessWidget {
  const ActiveBuddyCallStrip({super.key});

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.buddyVoice,
        data.selection,
        data.connections,
      ]),
      builder: (BuildContext context, Widget? _) {
        final ActiveBuddyVoiceCall? call = data.buddyVoice.activeCall;
        if (call == null) return const SizedBox.shrink();
        // When already viewing the Buddy on the call, BuddyCallStage is shown.
        if (data.selection.selectedDaemonId == call.daemonId &&
            data.selection.selectedBuddyId == call.buddyId) {
          return const SizedBox.shrink();
        }
        final ThemeData theme = Theme.of(context);
        final ColorScheme scheme = theme.colorScheme;
        final SpeedDialColors colors = theme.speedDialColors;
        final bool dormant = data.connections.statusOf(call.daemonId).outOfReach;
        final Color? buddyColor = parseBuddyColor(call.buddyColor);

        return Material(
          key: const Key('active-buddy-call-strip'),
          color: scheme.surfaceContainerHigh,
          child: InkWell(
            onTap: () => data.selection.selectBuddy(
              daemonId: call.daemonId,
              buddyId: call.buddyId,
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(
                    color: scheme.primary.withValues(alpha: 0.45),
                  ),
                ),
              ),
              child: Row(
                children: <Widget>[
                  BuddyStatusGlyph(
                    status: BuddyStatus.onCall,
                    size: 18,
                    dormant: dormant,
                    color: buddyColor,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'On call with ${call.buddyName}'
                      '${call.muted ? ' · Muted' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: call.muted ? 'Unmute' : 'Mute',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      call.muted ? Icons.mic_off : Icons.mic,
                      size: 18,
                    ),
                    onPressed: () => unawaited(data.buddyVoice.toggleMute()),
                  ),
                  IconButton(
                    tooltip: 'End call',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.call_end, size: 18, color: colors.error),
                    onPressed: () => unawaited(
                      data.buddyVoice.endCall(reason: 'ended by user'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

String _formatElapsed(Duration d) {
  final int total = d.inSeconds < 0 ? 0 : d.inSeconds;
  final int hours = total ~/ 3600;
  final int minutes = (total % 3600) ~/ 60;
  final int seconds = total % 60;
  final String mm = minutes.toString().padLeft(2, '0');
  final String ss = seconds.toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$mm:$ss' : '$mm:$ss';
}
