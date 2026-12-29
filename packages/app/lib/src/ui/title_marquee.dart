import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OverflowBoxFit;

/// Smooth horizontal marquee for single-line titles that overflow their slot
/// (such as the top-bar session name on narrow screens).
///
/// When [text] fits within the available width—or when reduced motion is
/// active—renders [builder] plainly with zero tickers, timers, or masks.
/// Otherwise it rests at the start, glides smoothly to reveal the tail, rests
/// briefly, and eases back to the start.
class TitleMarquee extends StatefulWidget {
  const TitleMarquee({
    super.key,
    required this.text,
    required this.builder,
    this.style,
    this.startPause = const Duration(seconds: 2),
    this.endPause = const Duration(milliseconds: 1400),
    this.returnDuration = const Duration(milliseconds: 550),
    this.pixelsPerSecond = 32,
    this.fadeWidth = 14,
  });

  /// Target text used to measure whether the title overflows its slot.
  final String text;

  /// Builds the inner title widget. `overflowing` is true only while the
  /// marquee is actively laying out unbounded horizontal width.
  final Widget Function(BuildContext context, bool overflowing) builder;

  final TextStyle? style;
  final Duration startPause;
  final Duration endPause;
  final Duration returnDuration;
  final double pixelsPerSecond;
  final double fadeWidth;

  @override
  State<TitleMarquee> createState() => _TitleMarqueeState();
}

enum _MarqueePhase { idle, scrollingForward, restingEnd, returning }

class _TitleMarqueeState extends State<TitleMarquee>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this)
    ..addStatusListener(_onAnimationStatus);

  Timer? _pauseTimer;
  _MarqueePhase _phase = _MarqueePhase.idle;
  double _overflow = 0;
  bool _reduceMotion = false;
  String _measuredText = '';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool nextReduce =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (nextReduce != _reduceMotion) {
      _reduceMotion = nextReduce;
      if (_reduceMotion) {
        _stopAndReset();
      } else if (_overflow > 1) {
        _scheduleStart();
      }
    }
  }

  @override
  void didUpdateWidget(TitleMarquee oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text != oldWidget.text) {
      _stopAndReset();
    }
  }

  @override
  void dispose() {
    _pauseTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _stopAndReset() {
    _pauseTimer?.cancel();
    _pauseTimer = null;
    _phase = _MarqueePhase.idle;
    _controller.stop();
    if (_controller.value != 0) _controller.value = 0;
  }

  void _scheduleStart() {
    if (_reduceMotion || _overflow <= 1 || !mounted) return;
    _pauseTimer?.cancel();
    _phase = _MarqueePhase.idle;
    _pauseTimer = Timer(widget.startPause, _beginForwardScroll);
  }

  void _beginForwardScroll() {
    if (!mounted || _reduceMotion || _overflow <= 1) return;
    final int ms = ((_overflow / math.max(1, widget.pixelsPerSecond)) * 1000)
        .round()
        .clamp(1200, 12000);
    _phase = _MarqueePhase.scrollingForward;
    _controller.duration = Duration(milliseconds: ms);
    _controller.forward(from: 0);
  }

  void _onAnimationStatus(AnimationStatus status) {
    if (!mounted || _reduceMotion || _overflow <= 1) return;
    if (_phase == _MarqueePhase.scrollingForward &&
        status == AnimationStatus.completed) {
      _phase = _MarqueePhase.restingEnd;
      _pauseTimer?.cancel();
      _pauseTimer = Timer(widget.endPause, () {
        if (!mounted || _reduceMotion || _overflow <= 1) return;
        _phase = _MarqueePhase.returning;
        _controller.animateTo(
          0,
          duration: widget.returnDuration,
          curve: Curves.easeInOut,
        );
      });
    } else if (_phase == _MarqueePhase.returning &&
        status == AnimationStatus.dismissed) {
      _scheduleStart();
    }
  }

  void _syncOverflow(double nextOverflow, String text) {
    final bool changed =
        (nextOverflow - _overflow).abs() > 1.0 || text != _measuredText;
    if (!changed) return;
    _overflow = nextOverflow;
    _measuredText = text;
    if (_reduceMotion || _overflow <= 1) {
      _stopAndReset();
    } else if (_phase == _MarqueePhase.idle && _pauseTimer == null) {
      _scheduleStart();
    } else if (text != widget.text) {
      _stopAndReset();
      _scheduleStart();
    }
  }

  double _measureTextWidth(BuildContext context, TextStyle effectiveStyle) {
    final TextPainter painter = TextPainter(
      text: TextSpan(text: widget.text, style: effectiveStyle),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(minWidth: 0, maxWidth: double.infinity);
    final double width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final TextStyle effectiveStyle = DefaultTextStyle.of(
      context,
    ).style.merge(widget.style);
    final bool isRtl = Directionality.of(context) == TextDirection.rtl;

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double available = constraints.maxWidth;
        final double textWidth = available.isFinite
            ? _measureTextWidth(context, effectiveStyle)
            : 0;
        final double overflow = available.isFinite
            ? math.max(0.0, textWidth - available + 4.0)
            : 0.0;
        _syncOverflow(overflow, widget.text);

        if (_reduceMotion || overflow <= 1.0) {
          return widget.builder(context, false);
        }

        final double fadeFraction = (widget.fadeWidth / math.max(1, available))
            .clamp(0.02, 0.2);

        return ClipRect(
          child: RepaintBoundary(
            child: AnimatedBuilder(
              animation: _controller,
              child: widget.builder(context, true),
              builder: (BuildContext context, Widget? child) {
                final double offset = _controller.value * _overflow;
                final double fadeRamp = math.max(1.0, widget.fadeWidth);
                final double startAlpha =
                    1.0 - (offset / fadeRamp).clamp(0.0, 1.0);
                final double endAlpha =
                    1.0 - ((_overflow - offset) / fadeRamp).clamp(0.0, 1.0);
                final double leftAlpha = isRtl ? endAlpha : startAlpha;
                final double rightAlpha = isRtl ? startAlpha : endAlpha;

                return ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (Rect bounds) => LinearGradient(
                    colors: <Color>[
                      Color.fromRGBO(255, 255, 255, leftAlpha),
                      Colors.white,
                      Colors.white,
                      Color.fromRGBO(255, 255, 255, rightAlpha),
                    ],
                    stops: <double>[
                      0.0,
                      fadeFraction,
                      1.0 - fadeFraction,
                      1.0,
                    ],
                  ).createShader(bounds),
                  child: OverflowBox(
                    alignment: AlignmentDirectional.centerStart,
                    minWidth: 0,
                    maxWidth: double.infinity,
                    fit: OverflowBoxFit.deferToChild,
                    child: Transform.translate(
                      offset: Offset(isRtl ? offset : -offset, 0),
                      child: child,
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}
