import 'dart:async';

import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/buddy_voice_store.dart';
import '../../theme.dart';
import 'buddy_color.dart';
import 'buddy_status_glyph.dart';

/// In-pane live voice call stage shown at the top of [BuddyChatPane] while
/// ringing or talking to that Buddy.
///
/// Reuses [BuddyStatusGlyph] so the flame character rings outward with a
/// double-pulse halo while ringing/connecting (matching SpeedDial's oven timer),
/// blazes warmly while live, keeps warm during tool calls, and cools to dormant
/// if the daemon drops.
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

  bool get _shouldTickClock =>
      widget.call.phase == BuddyVoiceCallPhase.connected ||
      widget.call.phase == BuddyVoiceCallPhase.reconnecting;

  @override
  void initState() {
    super.initState();
    _syncClock();
  }

  @override
  void didUpdateWidget(BuddyCallStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.call.phase != widget.call.phase) {
      _now = DateTime.now().toUtc();
      _syncClock();
    }
  }

  void _syncClock() {
    if (_shouldTickClock) {
      _clock ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() => _now = DateTime.now().toUtc());
      });
    } else {
      _clock?.cancel();
      _clock = null;
    }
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
    final bool isRinging = call.phase == BuddyVoiceCallPhase.ringing;
    final bool isSettingUp =
        isRinging || call.phase == BuddyVoiceCallPhase.connecting;
    final DateTime timerAnchor =
        call.connectedAt ?? call.session?.startedAt ?? call.startedAt;
    final Duration elapsed = _now.difference(timerAnchor);
    final String elapsedLabel = _formatElapsed(elapsed);
    final String routeLabel = switch (call.audioRoute) {
      'bluetooth' => 'Earbuds',
      'wired' => 'Headset',
      'speaker' => 'Speaker',
      _ => 'Phone',
    };
    final (String phaseLabel, Color phaseColor) = switch (call.phase) {
      BuddyVoiceCallPhase.ringing => ('Ringing…', buddyColor ?? scheme.primary),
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
      BuddyVoiceCallPhase.ringing => BuddyStatus.waking,
      BuddyVoiceCallPhase.connecting => BuddyStatus.waking,
      BuddyVoiceCallPhase.reconnecting => BuddyStatus.checking,
      BuddyVoiceCallPhase.ending => BuddyStatus.idle,
      BuddyVoiceCallPhase.connected =>
        call.runningTools.isNotEmpty
            ? BuddyStatus.checking
            : (call.muted ? BuddyStatus.idle : BuddyStatus.onCall),
    };
    final String subtitle = switch (call.phase) {
      BuddyVoiceCallPhase.ringing => 'Waking ${call.buddyName} · ${call.model}',
      BuddyVoiceCallPhase.connecting => 'Opening audio · ${call.model}',
      _ => '${call.model} · $routeLabel',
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
              _CallRingHalo(
                key: const Key('buddy-call-ring-halo'),
                active: isSettingUp,
                dormant: widget.dormant,
                color: widget.dormant ? colors.idle : phaseColor,
                child: BuddyStatusGlyph(
                  status: glyphStatus,
                  size: 38,
                  dormant: widget.dormant,
                  glow:
                      call.phase == BuddyVoiceCallPhase.connected &&
                      !call.muted,
                  color: buddyColor,
                ),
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
                        if (_shouldTickClock) ...<Widget>[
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
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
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
                    disabledForegroundColor: scheme.onSurfaceVariant.withValues(
                      alpha: 0.45,
                    ),
                    side: BorderSide(
                      color: (isRinging ||
                              call.phase == BuddyVoiceCallPhase.ending)
                          ? colors.border.withValues(alpha: 0.6)
                          : colors.border,
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 10,
                    ),
                  ),
                  onPressed: isRinging || call.phase == BuddyVoiceCallPhase.ending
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
                    disabledForegroundColor: scheme.onSurfaceVariant.withValues(
                      alpha: 0.45,
                    ),
                    side: BorderSide(
                      color: (isRinging ||
                              call.phase == BuddyVoiceCallPhase.ending)
                          ? colors.border.withValues(alpha: 0.6)
                          : colors.border,
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 10,
                    ),
                  ),
                  onPressed: isRinging || call.phase == BuddyVoiceCallPhase.ending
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
                  label: Text(
                    isRinging ? 'Cancel' : 'End',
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

/// Double-pulse ringing halo around [child] while a Buddy voice call is
/// ringing or connecting — echoes SpeedDial's oven timer chime without moving
/// layout. Holds one calm static ring under reduced motion and stops all
/// tickers once connected, ending, or dormant.
class _CallRingHalo extends StatefulWidget {
  const _CallRingHalo({
    super.key,
    required this.active,
    required this.dormant,
    required this.color,
    required this.child,
  });

  final bool active;
  final bool dormant;
  final Color color;
  final Widget child;

  @override
  State<_CallRingHalo> createState() => _CallRingHaloState();
}

class _CallRingHaloState extends State<_CallRingHalo>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ring = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(_CallRingHalo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active ||
        oldWidget.dormant != widget.dormant) {
      _syncTicker();
    }
  }

  void _syncTicker() {
    final bool reducedMotion =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (!widget.active || widget.dormant) {
      _ring.stop();
      _ring.value = 0;
    } else if (reducedMotion) {
      _ring.stop();
      _ring.value = 0.35;
    } else if (!_ring.isAnimating) {
      _ring.repeat();
    }
  }

  @override
  void dispose() {
    _ring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    final bool reducedMotion =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return SizedBox.square(
      dimension: 52,
      child: Stack(
        alignment: const Alignment(0, -0.22),
        children: <Widget>[
          if (widget.active)
            Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _CallRingPainter(
                    ring: _ring,
                    color: widget.color,
                    dormant: widget.dormant,
                    reducedMotion: reducedMotion,
                    alphaScale: dark ? 1.0 : 0.78,
                  ),
                ),
              ),
            ),
          widget.child,
        ],
      ),
    );
  }
}

class _CallRingPainter extends CustomPainter {
  _CallRingPainter({
    required this.ring,
    required this.color,
    required this.dormant,
    required this.reducedMotion,
    required this.alphaScale,
  }) : super(repaint: ring);

  final Animation<double> ring;
  final Color color;
  final bool dormant;
  final bool reducedMotion;
  final double alphaScale;
  final Paint _wave = Paint()..style = PaintingStyle.stroke;

  /// Double-pulse "ring-ring" wave starts within the 1.8 s cycle.
  static const List<double> _waves = <double>[0.0, 0.22];
  static const double _waveLength = 0.54;

  @override
  void paint(Canvas canvas, Size size) {
    // Centered on the waking pilot flame's visual body inside the 52×52 box
    // (the flame anchors to the bottom of its 38px glyph box).
    final Offset center = Offset(size.width * 0.5, size.height * 0.59);
    const double baseRadius = 10.0;
    const double maxExpand = 11.5;

    if (dormant || reducedMotion) {
      _wave
        ..strokeWidth = 1.4
        ..color = color.withValues(
          alpha: (dormant ? 0.30 : 0.45) * alphaScale,
        );
      canvas.drawCircle(center, baseRadius + maxExpand * 0.55, _wave);
      return;
    }

    final double t = ring.value;
    for (final double start in _waves) {
      final double spread = (t - start) / _waveLength;
      if (spread < 0 || spread >= 1) continue;
      final double eased = Curves.easeOut.transform(spread);
      _wave
        ..strokeWidth = 1.6 * (1 - spread) + 0.5
        ..color = color.withValues(alpha: 0.72 * (1 - spread) * alphaScale);
      canvas.drawCircle(center, baseRadius + maxExpand * eased, _wave);
    }
  }

  @override
  bool shouldRepaint(_CallRingPainter oldDelegate) =>
      oldDelegate.ring != ring ||
      oldDelegate.color != color ||
      oldDelegate.dormant != dormant ||
      oldDelegate.reducedMotion != reducedMotion ||
      oldDelegate.alphaScale != alphaScale;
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
        final bool isRinging = call.phase == BuddyVoiceCallPhase.ringing;
        final String stripText = switch (call.phase) {
          BuddyVoiceCallPhase.ringing => 'Ringing ${call.buddyName}…',
          BuddyVoiceCallPhase.connecting => 'Connecting to ${call.buddyName}…',
          BuddyVoiceCallPhase.reconnecting =>
            'Reconnecting to ${call.buddyName}…',
          BuddyVoiceCallPhase.ending => 'Ending call with ${call.buddyName}…',
          BuddyVoiceCallPhase.connected =>
            'On call with ${call.buddyName}${call.muted ? ' · Muted' : ''}',
        };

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
                    status: isRinging ||
                            call.phase == BuddyVoiceCallPhase.connecting
                        ? BuddyStatus.waking
                        : BuddyStatus.onCall,
                    size: 18,
                    dormant: dormant,
                    color: buddyColor,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      stripText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (!isRinging)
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
                    tooltip: isRinging ? 'Cancel call' : 'End call',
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
