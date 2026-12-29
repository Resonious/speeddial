import 'dart:async';

import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../theme.dart';
import '../toast.dart';

/// In-chat card emitted when an agent or Buddy calls `browser_request_attention`.
///
/// Active requests display an amber callout with one-tap "Open Browser" and
/// "Done — Hand back" actions; resolved requests settle into a cool neutral
/// summary with no motion.
class BrowserAttentionCard extends StatelessWidget {
  const BrowserAttentionCard({
    super.key,
    required this.daemonId,
    required this.event,
    required this.onOpenBrowser,
  });

  final String daemonId;
  final BrowserAttentionEvent event;
  final void Function(String tabId) onOpenBrowser;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final SpeedDialColors sdColors = Theme.of(context).speedDialColors;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[data.browser, data.connections]),
      builder: (BuildContext context, Widget? _) {
        final bool offline = data.connections.statusOf(daemonId).outOfReach;
        final BrowserAttention? liveAttention =
            data.browser.statusFor(daemonId)?.attention;
        final bool stillActive =
            !event.resolved &&
            (liveAttention == null || liveAttention.id == event.attention.id);
        final bool isResolved =
            event.resolved ||
            (liveAttention != null && liveAttention.id != event.attention.id);

        if (isResolved) {
          final bool cancelled = event.outcome == 'cancel';
          return Container(
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: sdColors.border),
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  cancelled ? Icons.close_rounded : Icons.check_rounded,
                  size: 16,
                  color: cancelled ? scheme.onSurfaceVariant : scheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    cancelled
                        ? 'Browser handoff cancelled · ${event.attention.reason}'
                        : 'Browser handed back · ${event.attention.reason}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        final Color accent = offline
            ? scheme.onSurfaceVariant
            : sdColors.waitingPermission;
        final String? host = _displayHost(event.attention.url);

        return Container(
          key: Key('browser-attention-card-${event.attention.id}'),
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: accent.withValues(alpha: 0.55)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.public_rounded, size: 16, color: accent),
                  const SizedBox(width: 6),
                  Text(
                    'Browser needs you',
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: accent,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (host != null) ...<Widget>[
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        host,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Text(
                event.attention.reason,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  FilledButton.icon(
                    key: Key('open-browser-${event.attention.id}'),
                    onPressed: offline
                        ? null
                        : () => onOpenBrowser(event.attention.tabId),
                    icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                    label: const Text('Open Browser'),
                  ),
                  if (stillActive && event.attention.blocking)
                    OutlinedButton(
                      key: Key('resolve-browser-${event.attention.id}'),
                      onPressed: offline
                          ? null
                          : () {
                              unawaited(
                                data.browser
                                    .resolveAttention(
                                      daemonId,
                                      event.attention.id,
                                      outcome: 'done',
                                    )
                                    .catchError((Object err) {
                                      if (context.mounted) {
                                        showToast(
                                          context,
                                          'Could not hand back: $err',
                                          tone: ToastTone.error,
                                        );
                                      }
                                    }),
                              );
                            },
                      child: const Text('Done — Hand back'),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  static String? _displayHost(String? rawUrl) {
    if (rawUrl == null || rawUrl.isEmpty) return null;
    final Uri? uri = Uri.tryParse(rawUrl);
    if (uri == null || uri.host.isEmpty) return rawUrl;
    return uri.host;
  }
}
