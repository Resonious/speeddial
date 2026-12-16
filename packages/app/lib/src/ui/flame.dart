import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../theme.dart';
import 'flame_face.dart';

export 'flame_face.dart' show FlameFace;

/// How hard a [Flame] burns.
enum FlameIntensity {
  /// A full, licking flame: the agent is working.
  blaze,

  /// A small, warm flame: lit and ready, but not working.
  ember,

  /// A low blue pilot light: the turn is paused on the user.
  pilot,
}

/// SpeedDial's "the oven is on" glyph: a hand-painted flame flickering
/// through a seamless loop while an agent turn is in progress.
///
/// Only repaints itself (never rebuilds) behind a [RepaintBoundary].
/// Changing [intensity] turns the flame up or down smoothly. Holds one still
/// frame when the platform asks for reduced motion, or when [dormant].
class Flame extends StatefulWidget {
  const Flame({
    super.key,
    this.size = 16,
    this.intensity = FlameIntensity.blaze,
    this.phase = 0,
    this.glow = false,
    this.dormant = false,
    this.steady = false,
    this.face,
    this.color,
  });

  /// Height of the glyph; it is three quarters as wide.
  final double size;

  final FlameIntensity intensity;

  /// Offset into the flicker loop, in loops, so neighbouring flames do not
  /// flicker in lockstep.
  final double phase;

  /// Casts warm light around the flame and sends up the odd ember. Meant for
  /// larger flames; both spill outside the glyph's box.
  final bool glow;

  /// Grey and still: what the flame stands for cannot be vouched for right
  /// now (its daemon is out of reach). Fades in and out of grey.
  final bool dormant;

  /// Lit but still: holds one frame with no ticker, for a flame that only
  /// says something is on rather than working. Intensity changes still ease.
  final bool steady;

  /// Gives the flame a face (see [FlameFace]); it blinks and talks only
  /// while the flame flickers.
  final FlameFace? face;

  /// Burns this colour instead of the theme's ember, e.g. the error red.
  final Color? color;

  @override
  State<Flame> createState() => _FlameState();
}

class _FlameState extends State<Flame> with TickerProviderStateMixin {
  late final AnimationController _flicker = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3200),
  );
  late final AnimationController _heat = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 450),
    value: _heatFor(widget.intensity),
  );
  late final Animation<double> _heatCurve = CurvedAnimation(
    parent: _heat,
    curve: Curves.easeInOut,
  );

  /// 1 for the blue of a pilot light.
  late final AnimationController _chill = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 450),
    value: _chillFor(widget.intensity),
  );
  late final Animation<double> _chillCurve = CurvedAnimation(
    parent: _chill,
    curve: Curves.easeInOut,
  );

  /// 1 when fully grey.
  late final AnimationController _dormancy = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 350),
    value: widget.dormant ? 1 : 0,
  );

  /// 0 -> 1 when easing between flame colors.
  late final AnimationController _tint = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 280),
    value: 1,
  );
  late final Animation<double> _tintCurve = CurvedAnimation(
    parent: _tint,
    curve: Curves.easeOut,
  );

  _FlameColors? _fromColors;
  _FlameColors? _targetColors;
  bool _still = false;

  static double _heatFor(FlameIntensity intensity) => switch (intensity) {
    FlameIntensity.blaze => 1,
    FlameIntensity.ember => 0.5,
    FlameIntensity.pilot => 0,
  };

  static double _chillFor(FlameIntensity intensity) =>
      intensity == FlameIntensity.pilot ? 1 : 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (_still && _tint.isAnimating) {
      _fromColors = null;
      _tint.value = 1;
    }
    _syncFlicker();
  }

  @override
  void didUpdateWidget(Flame oldWidget) {
    super.didUpdateWidget(oldWidget);
    _still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (widget.intensity != oldWidget.intensity) {
      final double heat = _heatFor(widget.intensity);
      final double chill = _chillFor(widget.intensity);
      if (_still) {
        _heat.value = heat;
        _chill.value = chill;
      } else {
        _heat.animateTo(heat);
        _chill.animateTo(chill);
      }
    }
    if (widget.dormant != oldWidget.dormant) {
      final double target = widget.dormant ? 1 : 0;
      if (_still) {
        _dormancy.value = target;
      } else {
        _dormancy.animateTo(target);
      }
      _syncFlicker();
    } else if (widget.steady != oldWidget.steady) {
      _syncFlicker();
    }
    if (widget.color != oldWidget.color) {
      if (_still) {
        _fromColors = null;
        _tint.value = 1;
      } else {
        final _FlameColors? from = _fromColors;
        final _FlameColors? to = _targetColors;
        if (from != null && to != null) {
          _fromColors = _FlameColors.lerp(from, to, _tintCurve.value);
        }
        _tint.forward(from: 0);
      }
    }
  }

  bool get _live => !_still && !widget.steady && !widget.dormant;

  void _syncFlicker() {
    if (_still || widget.steady) {
      // Setting the value also stops a running loop.
      _flicker.value = 0.2;
    } else if (widget.dormant) {
      _flicker.stop();
    } else if (!_flicker.isAnimating) {
      _flicker.repeat();
    }
  }

  @override
  void dispose() {
    _flicker.dispose();
    _heat.dispose();
    _chill.dispose();
    _dormancy.dispose();
    _tint.dispose();
    super.dispose();
  }

  static _FlameColors _resolveColors(ThemeData theme, Color? color) {
    final SpeedDialColors colors = theme.speedDialColors;
    if (color == null) {
      final Color root = colors.flameRoot;
      return _FlameColors(
        body: theme.colorScheme.primary,
        root: root,
        tip: colors.flameTip,
        core: colors.flameCore,
        ink: Color.lerp(root, const Color(0xFF000000), 0.75)!,
        faceLight: colors.flameCore,
      );
    }
    final bool dark = theme.brightness == Brightness.dark;
    final HSLColor hsl = HSLColor.fromColor(color);
    // Keep custom picks luminous on dark Graphite and legible on light Paper.
    final double bodyL = dark
        ? hsl.lightness.clamp(0.44, 0.72)
        : hsl.lightness.clamp(0.36, 0.56);
    final Color body = hsl.withLightness(bodyL).toColor();
    final Color root = hsl
        .withLightness((bodyL - 0.13).clamp(0.16, 0.48))
        .withSaturation((hsl.saturation * 1.08).clamp(0.0, 1.0))
        .toColor();
    final Color tip = Color.lerp(
      body,
      const Color(0xFFFFFFFF),
      dark ? 0.34 : 0.24,
    )!;
    final Color core = Color.lerp(
      body,
      const Color(0xFFFFFFFF),
      dark ? 0.80 : 0.68,
    )!;
    return _FlameColors(
      body: body,
      root: root,
      tip: tip,
      core: core,
      ink: Color.lerp(root, const Color(0xFF000000), 0.75)!,
      faceLight: core,
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final SpeedDialColors colors = theme.speedDialColors;
    final _FlameColors next = _resolveColors(theme, widget.color);
    if (_fromColors == null || _tint.value >= 1) {
      _fromColors = next;
    }
    _targetColors = next;
    return RepaintBoundary(
      child: CustomPaint(
        size: Size(widget.size * 0.75, widget.size),
        painter: _FlamePainter(
          flicker: _flicker,
          heat: _heatCurve,
          chill: _chillCurve,
          dormancy: _dormancy,
          tint: _tintCurve,
          phase: widget.phase,
          glow: widget.glow,
          glowStrength: theme.brightness == Brightness.dark ? 1 : 0.45,
          fromColors: _fromColors!,
          toColors: next,
          face: widget.face,
          live: _live,
          // A grey core darkens toward the ink on light themes, so a grey
          // face is drawn toward the canvas instead.
          ashInk: Color.lerp(colors.idle, theme.colorScheme.surface, 0.8)!,
          pilot: colors.running,
          // Greys on either side of the idle grey: toward the canvas at the
          // root, toward the ink in the core.
          ash: colors.idle,
          soot: Color.lerp(colors.idle, theme.colorScheme.surface, 0.35)!,
          cinder: Color.lerp(colors.idle, theme.colorScheme.onSurface, 0.45)!,
        ),
      ),
    );
  }
}

@immutable
class _FlameColors {
  const _FlameColors({
    required this.body,
    required this.root,
    required this.tip,
    required this.core,
    required this.ink,
    required this.faceLight,
  });

  final Color body;
  final Color root;
  final Color tip;
  final Color core;
  final Color ink;
  final Color faceLight;

  static _FlameColors lerp(_FlameColors a, _FlameColors b, double t) =>
      _FlameColors(
        body: Color.lerp(a.body, b.body, t)!,
        root: Color.lerp(a.root, b.root, t)!,
        tip: Color.lerp(a.tip, b.tip, t)!,
        core: Color.lerp(a.core, b.core, t)!,
        ink: Color.lerp(a.ink, b.ink, t)!,
        faceLight: Color.lerp(a.faceLight, b.faceLight, t)!,
      );

  @override
  bool operator ==(Object other) =>
      other is _FlameColors &&
      other.body == body &&
      other.root == root &&
      other.tip == tip &&
      other.core == core &&
      other.ink == ink &&
      other.faceLight == faceLight;

  @override
  int get hashCode => Object.hash(body, root, tip, core, ink, faceLight);
}

/// Paints the flame as a body with a side tongue around a teardrop core,
/// each licking independently. The flicker sums integer harmonics of the
/// loop, so it reads as irregular yet wraps without a seam.
///
/// Shapes are built in a normalized space (x in -1..1 across the flame,
/// y from 0 at the base to 1 at the tip) mapped onto the glyph by the
/// canvas transform, so the cached gradients always span the flame itself.
class _FlamePainter extends CustomPainter {
  _FlamePainter({
    required this.flicker,
    required this.heat,
    required this.chill,
    required this.dormancy,
    required this.tint,
    required this.phase,
    required this.glow,
    required this.glowStrength,
    required this.fromColors,
    required this.toColors,
    required this.face,
    required this.live,
    required this.ashInk,
    required this.pilot,
    required this.ash,
    required this.soot,
    required this.cinder,
  }) : super(
         repaint: Listenable.merge(<Listenable>[
           flicker,
           heat,
           chill,
           dormancy,
           tint,
         ]),
       );

  final Animation<double> flicker;

  /// 1 for a full blaze, 0 for the pilot light; sets size and motion.
  final Animation<double> heat;

  /// 1 for the pilot light's blue; sets colour.
  final Animation<double> chill;

  /// 0 -> 1 easing from [fromColors] to [toColors].
  final Animation<double> tint;

  final FlameFace? face;

  /// Whether the flicker loop is running, so the face may blink and talk.
  final bool live;
  final Color ashInk;

  /// 1 when the flame has gone fully grey.
  final Animation<double> dormancy;
  final double phase;
  final bool glow;

  /// Cast light reads as a stain on light surfaces; keep it fainter there.
  final double glowStrength;
  final _FlameColors fromColors;
  final _FlameColors toColors;
  final Color pilot;

  /// Greys a dormant flame takes on for its body, root and core.
  final Color ash;
  final Color soot;
  final Color cinder;

  final Path _body = Path();
  final Path _core = Path();
  final Paint _fill = Paint();
  final Paint _spot = Paint();
  final FlameFacePainter _face = FlameFacePainter();

  // Gradients live in the normalized space and depend only on heat, chill,
  // dormancy and tint, so they survive the flicker (and any resize).
  double? _shadedChill;
  double? _shadedHeat;
  double? _shadedDormancy;
  double? _shadedTint;
  late _FlameColors _activeColors;
  late ui.Shader _bodyShader;
  late ui.Shader _coreShader;
  late ui.Shader _glowShader;

  static const double _tau = 2 * math.pi;

  @override
  void paint(Canvas canvas, Size size) {
    final double heat = this.heat.value;
    final double w = size.width;
    final double h = size.height;
    final double a = _tau * (flicker.value + phase);
    // A pilot light burns low and steady; a blaze leaps.
    final double motion = ui.lerpDouble(0.3, 1, heat)!;
    final double sway =
        motion *
        (0.55 * math.sin(2 * a) +
            0.3 * math.sin(5 * a + 1.3) +
            0.15 * math.sin(11 * a + 0.4));
    final double lick =
        motion *
        (0.5 * math.sin(3 * a + 0.7) +
            0.3 * math.sin(7 * a + 2.1) +
            0.2 * math.sin(13 * a + 4));
    final double flutter =
        motion * (0.6 * math.sin(4 * a + 2.6) + 0.4 * math.sin(9 * a + 1.1));
    final double coreSway =
        motion * (0.6 * math.sin(3 * a + 2.2) + 0.4 * math.sin(8 * a + 0.9));

    final double dormancy = this.dormancy.value;
    final double chill = this.chill.value;
    final double tint = this.tint.value;
    _shade(heat, chill, dormancy, tint);

    final double halfWidth = w * 0.5 * ui.lerpDouble(0.62, 0.94, heat)!;
    final double height = h * ui.lerpDouble(0.55, 0.97, heat)!;
    final double tipY = 0.95 + 0.05 * lick;

    if (glow && dormancy < 1) {
      canvas
        ..save()
        ..translate(w / 2, h - height * 0.42)
        ..scale(height * (0.95 + 0.07 * lick));
      _fill.shader = _glowShader;
      canvas
        ..drawCircle(Offset.zero, 1, _fill)
        ..restore();
    }

    canvas
      ..save()
      ..translate(w / 2, h * 0.99)
      ..scale(halfWidth, -height);
    _outline(
      _body,
      tipX: 0.12 + 0.2 * sway,
      tipY: tipY,
      tongueX: -0.6 + 0.1 * flutter,
      tongueY: ui.lerpDouble(0.5, 0.74, heat)! + 0.08 * flutter,
    );
    _fill.shader = _bodyShader;
    canvas.drawPath(_body, _fill);
    _teardrop(_core, tipX: 0.04 + 0.16 * coreSway, tipY: 0.6 + 0.07 * lick);
    _fill.shader = _coreShader;
    canvas
      ..drawPath(_core, _fill)
      ..restore();

    final FlameFace? face = this.face;
    if (face != null) {
      // Rides the core's sway, between its widest point and its waist.
      final double unit = halfWidth;
      _face.paint(
        canvas,
        face,
        center: Offset(
          w / 2 + halfWidth * (0.03 + 0.1 * coreSway),
          h * 0.99 - height * 0.3,
        ),
        unit: unit,
        loop: flicker.value + phase,
        live: live,
        ink: Color.lerp(_activeColors.ink, ashInk, dormancy)!,
        light: _activeColors.faceLight.withValues(alpha: 0.9 * (1 - dormancy)),
        blush: _activeColors.root.withValues(
          alpha: 0.45 * (1 - chill) * (1 - dormancy),
        ),
      );
    }

    if (glow && heat > 0.5 && dormancy < 0.5) {
      _paintEmbers(canvas, w, h, h * 0.99 - height * tipY, heat);
    }
  }

  /// Three sparks leave the tip and fade as they rise; each rises a whole
  /// number of times per loop so the loop stays seamless.
  void _paintEmbers(
    Canvas canvas,
    double w,
    double h,
    double tipY,
    double heat,
  ) {
    for (int i = 0; i < 3; i++) {
      final double rise = (flicker.value * (i + 2) + phase + i * 0.37) % 1;
      final double fade = math.sin(math.pi * rise) * (1 - rise);
      if (fade <= 0.01) continue;
      final double x =
          w / 2 +
          w * (i - 1) * 0.18 +
          w * 0.1 * math.sin(_tau * (rise * 1.5 + i * 0.3));
      final double y = tipY + h * 0.22 - rise * h * 0.62;
      _spot.color = _activeColors.tip.withValues(
        alpha: 0.9 * fade * (heat - 0.5) * 2,
      );
      canvas.drawCircle(Offset(x, y), w * 0.055 * (1 - 0.5 * rise), _spot);
    }
  }

  void _shade(double heat, double chill, double dormancy, double tint) {
    if (heat == _shadedHeat &&
        chill == _shadedChill &&
        dormancy == _shadedDormancy &&
        tint == _shadedTint) {
      return;
    }
    _shadedHeat = heat;
    _shadedChill = chill;
    _shadedDormancy = dormancy;
    _shadedTint = tint;
    final _FlameColors palette = tint >= 1 || fromColors == toColors
        ? toColors
        : _FlameColors.lerp(fromColors, toColors, tint);
    _activeColors = palette;
    final Color body = palette.body;
    final Color root = palette.root;
    final Color tip = palette.tip;
    final Color core = palette.core;
    final double cool = chill;
    Color grey(Color color, Color to) => Color.lerp(color, to, dormancy)!;
    final Color pilotCore = Color.lerp(pilot, const Color(0xFFFFFFFF), 0.6)!;
    _bodyShader = ui.Gradient.linear(
      Offset.zero,
      const Offset(0, 1),
      <Color>[
        grey(Color.lerp(root, pilot, cool)!, soot),
        grey(Color.lerp(body, pilot.withValues(alpha: 0.85), cool)!, ash),
        grey(
          Color.lerp(
            Color.lerp(body, tip, 0.3),
            pilot.withValues(alpha: 0.15),
            cool,
          )!,
          ash,
        ),
      ],
      const <double>[0, 0.5, 1],
    );
    _coreShader = ui.Gradient.linear(
      Offset.zero,
      const Offset(0, 0.66),
      <Color>[
        grey(Color.lerp(core, pilotCore, cool)!, cinder),
        grey(Color.lerp(tip, pilotCore.withValues(alpha: 0.5), cool)!, ash),
      ],
    );
    final Color light = Color.lerp(body, pilot, cool)!;
    _glowShader = ui.Gradient.radial(Offset.zero, 1, <Color>[
      light.withValues(
        alpha:
            glowStrength * (0.32 * heat + 0.14 * (1 - heat)) * (1 - dormancy),
      ),
      light.withValues(alpha: 0),
    ]);
  }

  /// Flame body: a round base swelling up into a main tip at
  /// ([tipX], [tipY]), with a smaller tongue licking up on the left.
  static void _outline(
    Path path, {
    required double tipX,
    required double tipY,
    required double tongueX,
    required double tongueY,
  }) {
    path
      ..reset()
      ..moveTo(tipX, tipY)
      ..cubicTo(tipX + 0.1, tipY - 0.22, 0.86, 0.66, 0.86, 0.34)
      ..cubicTo(0.86, 0.13, 0.5, 0, 0, 0)
      ..cubicTo(-0.5, 0, -0.86, 0.13, -0.86, 0.34)
      ..cubicTo(-0.86, 0.5, tongueX - 0.1, tongueY - 0.22, tongueX, tongueY)
      ..cubicTo(
        tongueX + 0.06,
        tongueY - 0.14,
        -0.32,
        tongueY - 0.2,
        -0.2,
        tongueY - 0.16,
      )
      // Control points stay ordered left to right whichever way the tip
      // sways, so the notch never kinks.
      ..cubicTo(
        ui.lerpDouble(-0.2, tipX, 0.4)!,
        tongueY - 0.08,
        tipX - 0.03,
        tipY - 0.25,
        tipX,
        tipY,
      )
      ..close();
  }

  /// Inner core: a teardrop on the flame's base tapering to ([tipX], [tipY]).
  static void _teardrop(
    Path path, {
    required double tipX,
    required double tipY,
  }) {
    path
      ..reset()
      ..moveTo(tipX, tipY)
      ..cubicTo(tipX + 0.06, tipY - 0.14, 0.5, 0.42, 0.5, 0.25)
      ..cubicTo(0.5, 0.12, 0.28, 0.05, 0, 0.05)
      ..cubicTo(-0.28, 0.05, -0.5, 0.12, -0.5, 0.25)
      ..cubicTo(-0.5, 0.42, tipX - 0.06, tipY - 0.14, tipX, tipY)
      ..close();
  }

  @override
  bool shouldRepaint(_FlamePainter oldDelegate) =>
      oldDelegate.flicker != flicker ||
      oldDelegate.heat != heat ||
      oldDelegate.chill != chill ||
      oldDelegate.tint != tint ||
      oldDelegate.face != face ||
      oldDelegate.live != live ||
      oldDelegate.ashInk != ashInk ||
      oldDelegate.dormancy != dormancy ||
      oldDelegate.ash != ash ||
      oldDelegate.soot != soot ||
      oldDelegate.cinder != cinder ||
      oldDelegate.phase != phase ||
      oldDelegate.glow != glow ||
      oldDelegate.glowStrength != glowStrength ||
      oldDelegate.fromColors != fromColors ||
      oldDelegate.toColors != toColors ||
      oldDelegate.pilot != pilot;
}
