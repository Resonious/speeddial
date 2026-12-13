import 'package:flutter/material.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../theme.dart';
import '../flame.dart';

/// Compact oven-themed status mark for a Buddy in the left rail and header.
///
/// - `running`: full flickering blaze (`FlameIntensity.blaze`)
/// - `checking` / `waking`: gentle blue pilot light (`FlameIntensity.pilot`)
/// - `idle`: warm steady ember ring (still, no ticker)
/// - `paused`: cool muted ring (still, no ticker)
/// - `error`: red dot (still, no ticker)
/// - [dormant]: grey and still when the daemon is unreachable
class BuddyStatusGlyph extends StatelessWidget {
  const BuddyStatusGlyph({
    super.key,
    required this.status,
    this.size = 16,
    this.dormant = false,
  });

  final BuddyStatus status;
  final double size;
  final bool dormant;

  @override
  Widget build(BuildContext context) {
    final SpeedDialColors colors = Theme.of(context).speedDialColors;
    final ColorScheme scheme = Theme.of(context).colorScheme;

    if (status == BuddyStatus.running) {
      return Flame(
        size: size,
        intensity: FlameIntensity.blaze,
        dormant: dormant,
      );
    }
    if (status == BuddyStatus.checking || status == BuddyStatus.waking) {
      return Flame(
        size: size,
        intensity: FlameIntensity.pilot,
        dormant: dormant,
      );
    }
    if (status == BuddyStatus.error && !dormant) {
      return SizedBox(
        width: size,
        height: size,
        child: Center(
          child: Container(
            width: size * 0.56,
            height: size * 0.56,
            decoration: BoxDecoration(
              color: colors.error,
              shape: BoxShape.circle,
            ),
          ),
        ),
      );
    }

    final Color ringColor = dormant || status == BuddyStatus.paused
        ? scheme.outline
        : scheme.primary;
    return SizedBox(
      width: size,
      height: size,
      child: Center(
        child: Container(
          width: size * 0.62,
          height: size * 0.62,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: ringColor, width: 1.8),
          ),
        ),
      ),
    );
  }
}
