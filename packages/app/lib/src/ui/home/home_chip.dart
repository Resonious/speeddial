import 'package:flutter/material.dart';

import '../../scope.dart';
import '../../theme.dart';
import 'home_pane.dart';

/// Tiny bottom Home chip for narrow/mobile layouts, sized to sit inline inside
/// the composer's usage footer without adding vertical height.
class MobileHomeChip extends StatelessWidget {
  const MobileHomeChip({super.key});

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    final SpeedDialColors colors = context.speedDialColors;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.connections,
        data.sessions,
        data.buddies,
        data.settings,
      ]),
      builder: (BuildContext context, Widget? _) {
        final int unread = homeUnreadCount(data);
        final bool dormant = homeAllOutOfReach(data);
        final bool warm = unread > 0 && !dormant;
        final Color borderColor = warm
            ? scheme.primary.withValues(alpha: 0.45)
            : colors.border;
        final Color badgeBg = dormant
            ? scheme.surfaceContainerHighest
            : scheme.primary;
        final Color badgeFg = dormant
            ? scheme.onSurfaceVariant
            : scheme.onPrimary;
        final String badgeText = unread > 99 ? '99+' : '$unread';
        return Tooltip(
          message: unread > 0 ? 'Home ($unread unread)' : 'Home',
          child: Material(
            color: scheme.surfaceContainerHigh,
            shape: StadiumBorder(side: BorderSide(color: borderColor)),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const Key('mobile-home-chip'),
              onTap: data.selection.goHome,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(
                      Icons.home_outlined,
                      size: 12,
                      color: warm ? scheme.primary : scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      'Home',
                      style: textTheme.labelSmall?.copyWith(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w500,
                        height: 1.15,
                      ),
                    ),
                    if (unread > 0) ...<Widget>[
                      const SizedBox(width: 4),
                      Container(
                        key: const Key('mobile-home-unread-badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 0.5,
                        ),
                        decoration: BoxDecoration(
                          color: badgeBg,
                          borderRadius: const BorderRadius.all(
                            Radius.circular(999),
                          ),
                        ),
                        child: Text(
                          badgeText,
                          style: textTheme.labelSmall?.copyWith(
                            fontSize: 9.5,
                            height: 1.05,
                            color: badgeFg,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
