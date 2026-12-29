import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../theme.dart';
import '../flame.dart';

/// Buddy as a little flame character, for the left rail, header and the
/// empty chat. Its size and face follow the Buddy's status:
///
/// - `running`: full flickering blaze, chattering away
/// - `checking`: low blue pilot light, eyes glancing about
/// - `waking`: low blue pilot light, eyes heavy with sleep
/// - `idle`: small warm steady flame with a content smile (no ticker)
/// - `paused`: grey and asleep (no ticker)
/// - `error`: steady flame in the Buddy's own color with a worried face and a
///   red `!` error badge tucked in the corner (no ticker)
/// - [dormant]: grey, still and asleep while the daemon is unreachable
///
/// Always one [Flame] in a square box, so a status change eases the flame
/// between sizes and colours instead of swapping widgets or moving layout.
class BuddyStatusGlyph extends StatelessWidget {
  const BuddyStatusGlyph({
    super.key,
    required this.status,
    this.size = 16,
    this.dormant = false,
    this.glow = false,
    this.color,
  });

  final BuddyStatus status;
  final double size;
  final bool dormant;

  /// Warm light around the flame; for the larger, empty-chat Buddy.
  final bool glow;

  /// Optional Buddy-configured flame color (`null` uses the theme's ember).
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final SpeedDialColors colors = theme.speedDialColors;
    final (FlameIntensity intensity, FlameFace face) = switch (status) {
      _ when dormant => (FlameIntensity.ember, FlameFace.asleep),
      BuddyStatus.running => (FlameIntensity.blaze, FlameFace.talking),
      BuddyStatus.onCall => (FlameIntensity.blaze, FlameFace.talking),
      BuddyStatus.checking => (FlameIntensity.pilot, FlameFace.peeking),
      BuddyStatus.waking => (FlameIntensity.pilot, FlameFace.drowsy),
      BuddyStatus.idle => (FlameIntensity.ember, FlameFace.content),
      BuddyStatus.paused => (FlameIntensity.ember, FlameFace.asleep),
      BuddyStatus.error => (FlameIntensity.ember, FlameFace.upset),
    };
    final bool working =
        status == BuddyStatus.running ||
        status == BuddyStatus.onCall ||
        status == BuddyStatus.checking ||
        status == BuddyStatus.waking;
    final bool showErrorBadge = status == BuddyStatus.error && !dormant;
    final Color? materialColor = showErrorBadge
        ? Material.maybeOf(context)?.color
        : null;
    final Color cutout = materialColor == null
        ? scheme.surface
        : Color.alphaBlend(materialColor, scheme.surface);
    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          Positioned.fill(
            child: Center(
              child: Flame(
                size: size,
                intensity: intensity,
                face: face,
                glow: glow,
                steady: !working,
                dormant: dormant || status == BuddyStatus.paused,
                color: color,
              ),
            ),
          ),
          if (showErrorBadge)
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  key: const Key('buddy-error-badge'),
                  painter: _BuddyErrorBadgePainter(
                    badgeColor: colors.error,
                    cutoutColor: cutout,
                    markColor: const Color(0xFFFFFFFF),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Crisp red `!` error badge painted at the bottom-right corner of
/// [BuddyStatusGlyph] so Buddy keeps its configured sprite color when an
/// error occurs.
class _BuddyErrorBadgePainter extends CustomPainter {
  _BuddyErrorBadgePainter({
    required this.badgeColor,
    required this.cutoutColor,
    required this.markColor,
  });

  final Color badgeColor;
  final Color cutoutColor;
  final Color markColor;

  final Paint _fill = Paint()..isAntiAlias = true;
  final Paint _stroke = Paint()
    ..isAntiAlias = true
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;

  @override
  void paint(Canvas canvas, Size size) {
    final double dim = size.shortestSide;
    // Proportional with a legibility floor: ~7.6 px diameter at 18 px rail
    // size (leaves Buddy's colored body and eyes readable), ~13 px at 32 px
    // Home card size, ~19 px at 64 px empty-chat size.
    final double radius = (dim * 0.21).clamp(3.8, 9.5);
    final double ring = (dim * 0.06).clamp(1.0, 2.0);
    final Offset center = Offset(
      size.width - radius * 0.78,
      size.height - radius * 0.78,
    );

    _fill.color = cutoutColor;
    canvas.drawCircle(center, radius + ring, _fill);

    _fill.color = badgeColor;
    canvas.drawCircle(center, radius, _fill);

    final double strokeWidth = (radius * 0.34).clamp(1.3, 2.8);
    _stroke
      ..color = markColor
      ..strokeWidth = strokeWidth;
    canvas.drawLine(
      Offset(center.dx, center.dy - radius * 0.44),
      Offset(center.dx, center.dy + radius * 0.05),
      _stroke,
    );

    _fill.color = markColor;
    canvas.drawCircle(
      Offset(center.dx, center.dy + radius * 0.44),
      (radius * 0.19).clamp(0.75, 1.65),
      _fill,
    );
  }

  @override
  bool shouldRepaint(_BuddyErrorBadgePainter oldDelegate) =>
      oldDelegate.badgeColor != badgeColor ||
      oldDelegate.cutoutColor != cutoutColor ||
      oldDelegate.markColor != markColor;
}
