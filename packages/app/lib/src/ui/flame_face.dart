import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// A face a [Flame] can wear, turning the glyph into a character (Buddy).
enum FlameFace {
  /// Available and content: open eyes and a small smile.
  content,

  /// Working or speaking: open eyes and a mouth that chatters with the
  /// flicker.
  talking,

  /// Quietly checking in: eyes glance from side to side.
  peeking,

  /// Coming round: heavy, half-closed lids.
  drowsy,

  /// Asleep or out of reach: closed eyes, no mouth.
  asleep,

  /// Something went wrong: worried brows and a frown.
  upset,
}

/// Paints a [FlameFace] onto a flame. Reuses its paints and path, so keep
/// one per painter.
///
/// Sizes are in [unit]s (the flame's half width in pixels), with floors so a
/// face on a rail-sized glyph still reads as two eyes.
class FlameFacePainter {
  final Paint _ink = Paint()..isAntiAlias = true;
  final Paint _stroke = Paint()
    ..isAntiAlias = true
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;
  final Paint _light = Paint()..isAntiAlias = true;
  final Paint _blush = Paint()..isAntiAlias = true;
  final Path _path = Path();

  static const double _tau = 2 * math.pi;

  /// [center] sits between the eyes. [loop] is the flicker loop position in
  /// loops; [live] is false when the flame holds still, so it never blinks
  /// or chatters. [ink] draws the features, [light] the catchlights and
  /// [blush] the cheeks; both of the latter only on larger faces.
  void paint(
    Canvas canvas,
    FlameFace face, {
    required Offset center,
    required double unit,
    required double loop,
    required bool live,
    required Color ink,
    required Color light,
    required Color blush,
  }) {
    final double a = _tau * loop;
    final bool large = unit >= 7;
    final double eyeGap = unit * 0.36;
    final double eyeW = math.max(unit * 0.2, 1.3);
    final double eyeH = math.max(unit * 0.28, 1.7);
    final double line = math.max(unit * 0.075, 0.9);
    _ink.color = ink;
    _stroke
      ..color = ink
      ..strokeWidth = line;

    // One quick blink per loop (about every three seconds, 110 ms long).
    double open = 1;
    if (live) {
      final double t = (loop % 1 - 0.62) / 0.035;
      if (t > 0 && t < 1) open = (2 * t - 1).abs();
    }
    // Peeking eyes glance left and right with the slow sway.
    final double look = face == FlameFace.peeking
        ? (live ? math.sin(a) : 0.4) * unit * 0.1
        : 0;

    if (large && face != FlameFace.asleep && face != FlameFace.upset) {
      _blush.color = blush;
      for (final double side in const <double>[-1, 1]) {
        canvas.drawOval(
          Rect.fromCenter(
            center: center + Offset(side * unit * 0.6, unit * 0.2),
            width: unit * 0.26,
            height: unit * 0.13,
          ),
          _blush,
        );
      }
    }

    for (final double side in const <double>[-1, 1]) {
      final Offset eye = center + Offset(side * eyeGap + look, 0);
      switch (face) {
        case FlameFace.asleep:
          // Closed lids curving down, like a sleeper's.
          _path
            ..reset()
            ..moveTo(eye.dx - eyeW * 0.75, eye.dy - eyeH * 0.1)
            ..quadraticBezierTo(
              eye.dx,
              eye.dy + eyeH * 0.45,
              eye.dx + eyeW * 0.75,
              eye.dy - eyeH * 0.1,
            );
          canvas.drawPath(_path, _stroke);
        case FlameFace.drowsy:
          // The lower half of an eye under a heavy, flat lid.
          final Rect r = Rect.fromCenter(
            center: eye + Offset(0, eyeH * 0.1),
            width: eyeW,
            height: eyeH,
          );
          _path
            ..reset()
            ..moveTo(r.left - line * 0.3, r.center.dy)
            ..arcTo(r, 0, math.pi, false)
            ..close();
          canvas.drawPath(_path, _ink);
          if (large) {
            canvas.drawLine(
              Offset(r.left - line * 0.4, r.center.dy),
              Offset(r.right + line * 0.4, r.center.dy),
              _stroke,
            );
          }
        case FlameFace.content:
        case FlameFace.talking:
        case FlameFace.peeking:
        case FlameFace.upset:
          final double h = math.max(eyeH * open, line);
          canvas.drawOval(
            Rect.fromCenter(center: eye, width: eyeW, height: h),
            _ink,
          );
          if (large && open > 0.6) {
            _light.color = light;
            canvas.drawCircle(
              eye + Offset(eyeW * 0.18 + look * 0.3, -h * 0.2),
              eyeW * 0.2,
              _light,
            );
          }
      }
    }

    if (face == FlameFace.upset && unit >= 5) {
      // Brows raised in the middle: worried rather than angry.
      for (final double side in const <double>[-1, 1]) {
        final double x = center.dx + side * eyeGap;
        final double y = center.dy - eyeH * 0.95;
        canvas.drawLine(
          Offset(x - side * eyeW * 0.6, y - eyeH * 0.25),
          Offset(x + side * eyeW * 0.6, y + eyeH * 0.05),
          _stroke,
        );
      }
    }

    // Mouths are left off where they would only blur into the eyes.
    if (unit < 4.5) return;
    final Offset mouth = center + Offset(look * 0.5, unit * 0.27);
    final double mw = unit * 0.24;
    switch (face) {
      case FlameFace.content:
        _path
          ..reset()
          ..moveTo(mouth.dx - mw / 2, mouth.dy - unit * 0.03)
          ..quadraticBezierTo(
            mouth.dx,
            mouth.dy + unit * 0.11,
            mouth.dx + mw / 2,
            mouth.dy - unit * 0.03,
          );
        canvas.drawPath(_path, _stroke);
      case FlameFace.talking:
        // Flat top, round bottom, opening and closing about three times a
        // second while live; held half open when still.
        final double chatter = live
            ? 0.5 + 0.5 * math.sin(9 * a + 0.6) * math.sin(4 * a + 1.9).abs()
            : 0.6;
        final double depth = unit * ui.lerpDouble(0.06, 0.2, chatter)!;
        final Rect r = Rect.fromLTWH(
          mouth.dx - mw / 2,
          mouth.dy - unit * 0.05 - depth,
          mw,
          depth * 2,
        );
        _path
          ..reset()
          ..moveTo(r.left, r.center.dy)
          ..arcTo(r, math.pi, -math.pi, false)
          ..close();
        canvas.drawPath(_path, _ink);
      case FlameFace.peeking:
        canvas.drawOval(
          Rect.fromCenter(
            center: mouth + Offset(0, unit * 0.02),
            width: unit * 0.11,
            height: unit * 0.13,
          ),
          _ink,
        );
      case FlameFace.upset:
        _path
          ..reset()
          ..moveTo(mouth.dx - mw / 2, mouth.dy + unit * 0.07)
          ..quadraticBezierTo(
            mouth.dx,
            mouth.dy - unit * 0.07,
            mouth.dx + mw / 2,
            mouth.dy + unit * 0.07,
          );
        canvas.drawPath(_path, _stroke);
      case FlameFace.drowsy:
      case FlameFace.asleep:
        break;
    }
  }
}
