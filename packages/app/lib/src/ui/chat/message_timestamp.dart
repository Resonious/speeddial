import 'package:flutter/material.dart';

/// Formats [timestamp] compactly for a message row, in the device's local
/// timezone and 12/24-hour preference:
/// - Same calendar day as [now]: time only (e.g. `2:05 PM` or `14:05`).
/// - Previous calendar day: `Yesterday, <time>`.
/// - Same calendar year: `<short month day>, <time>` (e.g. `Dec 10, 2:05 PM`).
/// - Different year: `<short date>, <time>` (e.g. `Dec 10, 2025, 2:05 PM`).
String formatMessageTimestamp(
  BuildContext context,
  DateTime timestamp, {
  DateTime? now,
}) {
  final DateTime local = timestamp.toLocal();
  final DateTime reference = (now ?? DateTime.now()).toLocal();
  final MaterialLocalizations localizations = MaterialLocalizations.of(context);
  final String time = localizations.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  if (_sameDay(local, reference)) return time;
  final DateTime yesterday = DateTime(
    reference.year,
    reference.month,
    reference.day - 1,
  );
  if (_sameDay(local, yesterday)) return 'Yesterday, $time';
  if (local.year == reference.year) {
    return '${localizations.formatShortMonthDay(local)}, $time';
  }
  return '${localizations.formatShortDate(local)}, $time';
}

/// Formats [timestamp] with its full localized date and time for tooltips.
String formatFullMessageTimestamp(BuildContext context, DateTime timestamp) {
  final DateTime local = timestamp.toLocal();
  final MaterialLocalizations localizations = MaterialLocalizations.of(context);
  final String date = localizations.formatFullDate(local);
  final String time = localizations.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  return '$date at $time';
}

bool _sameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

const List<FontFeature> _tabularFigures = <FontFeature>[
  FontFeature.tabularFigures(),
];

/// Subtle, non-selectable timestamp caption rendered beneath a message bubble.
class MessageTimestamp extends StatelessWidget {
  const MessageTimestamp({
    super.key,
    required this.timestamp,
    this.alignRight = false,
    this.now,
    this.padding = const EdgeInsets.fromLTRB(12, 0, 12, 4),
    this.style,
  });

  final DateTime timestamp;
  final bool alignRight;
  final DateTime? now;
  final EdgeInsetsGeometry padding;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextStyle? effectiveStyle =
        style ??
        theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.78),
          fontSize: 11,
          fontFeatures: _tabularFigures,
        );
    return SelectionContainer.disabled(
      child: Padding(
        padding: padding,
        child: Align(
          alignment: alignRight ? Alignment.centerRight : Alignment.centerLeft,
          child: Tooltip(
            message: formatFullMessageTimestamp(context, timestamp),
            child: Text(
              formatMessageTimestamp(context, timestamp, now: now),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: effectiveStyle,
            ),
          ),
        ),
      ),
    );
  }
}
