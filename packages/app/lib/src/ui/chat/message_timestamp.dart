import 'package:flutter/material.dart';

/// Formats [timestamp] with day and time (including seconds) for a message row,
/// in the device's local timezone and 12/24-hour preference:
/// - Same calendar year as [now]: `<weekday, month day>, <time>`
///   (e.g. `Mon, Dec 14, 2:05:32 PM` or `Mon, Dec 14, 14:05:32`).
/// - Different year: `<weekday, month day>, <year>, <time>`
///   (e.g. `Thu, Nov 20, 2025, 6:45:12 PM`).
String formatMessageTimestamp(
  BuildContext context,
  DateTime timestamp, {
  DateTime? now,
}) {
  final DateTime local = timestamp.toLocal();
  final DateTime reference = (now ?? DateTime.now()).toLocal();
  final MaterialLocalizations localizations = MaterialLocalizations.of(context);
  final String date = localizations.formatMediumDate(local);
  final String time = _formatTimeWithSeconds(
    local,
    localizations,
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  if (local.year == reference.year) return '$date, $time';
  return '$date, ${local.year}, $time';
}

/// Formats [timestamp]'s time-of-day (including seconds) in the device's local
/// timezone and 12/24-hour preference (e.g. `2:05:32 PM` or `14:05:32`).
String formatMessageTime(BuildContext context, DateTime timestamp) {
  final DateTime local = timestamp.toLocal();
  final MaterialLocalizations localizations = MaterialLocalizations.of(context);
  return _formatTimeWithSeconds(
    local,
    localizations,
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
}

/// Formats [timestamp] with its full localized date and time (including
/// seconds) for tooltips.
String formatFullMessageTimestamp(BuildContext context, DateTime timestamp) {
  final DateTime local = timestamp.toLocal();
  final MaterialLocalizations localizations = MaterialLocalizations.of(context);
  final String date = localizations.formatFullDate(local);
  final String time = _formatTimeWithSeconds(
    local,
    localizations,
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  return '$date at $time';
}

String _formatTimeWithSeconds(
  DateTime local,
  MaterialLocalizations localizations, {
  required bool alwaysUse24HourFormat,
}) {
  final String minute = _twoDigits(local.minute);
  final String second = _twoDigits(local.second);
  if (alwaysUse24HourFormat) {
    return '${_twoDigits(local.hour)}:$minute:$second';
  }
  final int hour12 = local.hour % 12 == 0 ? 12 : local.hour % 12;
  final String period = local.hour < 12
      ? localizations.anteMeridiemAbbreviation
      : localizations.postMeridiemAbbreviation;
  return '$hour12:$minute:$second $period';
}

String _twoDigits(int value) => value < 10 ? '0$value' : '$value';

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
