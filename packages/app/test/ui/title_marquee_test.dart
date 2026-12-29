import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/title_marquee.dart';

void main() {
  testWidgets('short title stays still with no ticker or ShaderMask', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: SizedBox(
            width: 300,
            child: TitleMarquee(
              text: 'Short title',
              builder: (BuildContext context, bool overflowing) => Text(
                'Short title',
                maxLines: 1,
                softWrap: false,
                overflow: overflowing
                    ? TextOverflow.visible
                    : TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 3));
    expect(find.byType(ShaderMask), findsNothing);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('overflowing title rests, glides forward, rests, and returns', (
    WidgetTester tester,
  ) async {
    const String longTitle =
        'I want to add a browser feature to SpeedDial with smooth mobile marquee';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: SizedBox(
            width: 120,
            child: TitleMarquee(
              text: longTitle,
              startPause: const Duration(milliseconds: 500),
              endPause: const Duration(milliseconds: 300),
              returnDuration: const Duration(milliseconds: 200),
              builder: (BuildContext context, bool overflowing) => Text(
                longTitle,
                maxLines: 1,
                softWrap: false,
                overflow: overflowing
                    ? TextOverflow.visible
                    : TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      ),
    );

    // During initial pause: still, no active animation ticker.
    expect(tester.hasRunningAnimations, isFalse);
    final double startX = tester.getTopLeft(find.text(longTitle)).dx;

    // After startPause, the marquee glides left (negative x translation).
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.hasRunningAnimations, isTrue);
    final double midX = tester.getTopLeft(find.text(longTitle)).dx;
    expect(midX, lessThan(startX));

    // Complete forward scroll, rest at end, then return to start.
    await tester.pumpAndSettle();
    final double endX = tester.getTopLeft(find.text(longTitle)).dx;
    expect(endX, lessThan(midX));
    expect(tester.hasRunningAnimations, isFalse);

    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    final double returnedX = tester.getTopLeft(find.text(longTitle)).dx;
    expect(returnedX, closeTo(startX, 0.5));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('changing overflowing title resets scroll position cleanly', (
    WidgetTester tester,
  ) async {
    const String first =
        'First very long session title that overflows the narrow mobile bar';
    const String second =
        'Second very long session title that also overflows the narrow mobile bar';
    String current = first;
    late StateSetter setLocalState;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (BuildContext context, StateSetter setState) {
              setLocalState = setState;
              return SizedBox(
                width: 120,
                child: TitleMarquee(
                  text: current,
                  startPause: const Duration(milliseconds: 200),
                  builder: (BuildContext context, bool overflowing) => Text(
                    current,
                    maxLines: 1,
                    softWrap: false,
                    overflow: overflowing
                        ? TextOverflow.visible
                        : TextOverflow.ellipsis,
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );

    final double startX = tester.getTopLeft(find.text(first)).dx;
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.getTopLeft(find.text(first)).dx, lessThan(startX));

    setLocalState(() => current = second);
    await tester.pump();
    expect(tester.getTopLeft(find.text(second)).dx, closeTo(startX, 0.5));
    expect(tester.hasRunningAnimations, isFalse);

    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.getTopLeft(find.text(second)).dx, lessThan(startX));
  });

  testWidgets('overflowing title holds still under reduced motion', (
    WidgetTester tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(
      tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
    );

    const String longTitle =
        'A very long session title that definitely overflows a narrow mobile top bar';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: SizedBox(
            width: 100,
            child: TitleMarquee(
              text: longTitle,
              startPause: const Duration(milliseconds: 100),
              builder: (BuildContext context, bool overflowing) => Text(
                longTitle,
                maxLines: 1,
                softWrap: false,
                overflow: overflowing
                    ? TextOverflow.visible
                    : TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(ShaderMask), findsNothing);
    expect(tester.hasRunningAnimations, isFalse);
  });
}
