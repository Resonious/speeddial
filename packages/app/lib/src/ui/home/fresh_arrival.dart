import 'package:flutter/material.dart';

/// Brings a new card in fresh from the oven: it eases open and fades up into
/// its slot (the cards below move down rather than jump), then a warm ember
/// halo around it cools away. About a second, once, on first build only.
///
/// [fresh] is read once: rebuilding never replays it, and a card that was
/// not fresh stays plain. Reduced motion shows the card at once, no halo.
class FreshArrival extends StatefulWidget {
  const FreshArrival({
    super.key,
    required this.fresh,
    required this.child,
    this.borderRadius = BorderRadius.zero,
  });

  final bool fresh;
  final Widget child;

  /// The child's outline, so the halo hugs it.
  final BorderRadius borderRadius;

  static const Duration duration = Duration(milliseconds: 1100);

  @override
  State<FreshArrival> createState() => _FreshArrivalState();
}

class _FreshArrivalState extends State<FreshArrival>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  Animation<double>? _rise;
  bool _decided = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_decided) return;
    _decided = true;
    final bool still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (!widget.fresh || still) return;
    final AnimationController controller = AnimationController(
      vsync: this,
      duration: FreshArrival.duration,
    )..forward();
    _controller = controller;
    _rise = CurvedAnimation(
      parent: controller,
      curve: const Interval(0, 0.3, curve: Curves.easeOutCubic),
    );
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AnimationController? controller = _controller;
    final Animation<double>? rise = _rise;
    if (controller == null || rise == null) return widget.child;
    final ThemeData theme = Theme.of(context);
    // The halo sits outside the size transition, whose clip would cut off
    // a glow that spills past the card.
    return CustomPaint(
      painter: _HaloPainter(
        progress: controller,
        color: theme.colorScheme.primary,
        // Glows read fainter on a light canvas (DESIGN.md palette).
        strength: theme.brightness == Brightness.dark ? 0.55 : 0.32,
        borderRadius: widget.borderRadius,
      ),
      child: SizeTransition(
        sizeFactor: rise,
        alignment: Alignment.topCenter,
        child: FadeTransition(opacity: rise, child: widget.child),
      ),
    );
  }
}

/// A soft ember glow just outside the child that cools to nothing. Drawn
/// behind the (opaque) child, so it never washes the text.
class _HaloPainter extends CustomPainter {
  _HaloPainter({
    required this.progress,
    required this.color,
    required this.strength,
    required this.borderRadius,
  }) : super(repaint: progress);

  final Animation<double> progress;
  final Color color;
  final double strength;
  final BorderRadius borderRadius;

  final Paint _paint = Paint()
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 9);

  @override
  void paint(Canvas canvas, Size size) {
    final double t = progress.value;
    // Flares once the card has all but faded in (so the glow never shows
    // through it), then cools over the rest of the run.
    final double heat = t < 0.2
        ? 0
        : t < 0.35
        ? Curves.easeOut.transform((t - 0.2) / 0.15)
        : 1 - Curves.easeOutCubic.transform((t - 0.35) / 0.65);
    if (heat <= 0.001) return;
    _paint.color = color.withValues(alpha: strength * heat);
    canvas.drawRRect(
      borderRadius.toRRect(Offset.zero & size).inflate(2),
      _paint,
    );
  }

  @override
  bool shouldRepaint(_HaloPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.color != color ||
      oldDelegate.strength != strength ||
      oldDelegate.borderRadius != borderRadius;
}
