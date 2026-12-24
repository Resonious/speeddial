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
/// - `error`: steady red flame with a worried face (no ticker)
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
    final SpeedDialColors colors = Theme.of(context).speedDialColors;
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
    return SizedBox.square(
      dimension: size,
      child: Center(
        child: Flame(
          size: size,
          intensity: intensity,
          face: face,
          glow: glow,
          steady: !working,
          dormant: dormant || status == BuddyStatus.paused,
          color: status == BuddyStatus.error && !dormant ? colors.error : color,
        ),
      ),
    );
  }
}
