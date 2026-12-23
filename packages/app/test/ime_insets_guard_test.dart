import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/ui/ime_insets_guard.dart';

void main() {
  testWidgets(
    'clears stale bottom inset on Android once settled with no text focus',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      addTearDown(tester.view.reset);

      int clearCalls = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        ImeInsetsGuard.defaultChannel,
        (MethodCall call) async {
          if (call.method == 'clearStaleIme') {
            clearCalls += 1;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          ImeInsetsGuard.defaultChannel,
          null,
        ),
      );

      final FocusNode focusNode = FocusNode();
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(
        MaterialApp(
          builder: (BuildContext context, Widget? child) =>
              ImeInsetsGuard(child: child!),
          home: Scaffold(
            body: Column(
              children: <Widget>[
                TextField(focusNode: focusNode),
                const SelectableText('Read-only text'),
              ],
            ),
          ),
        ),
      );

      // While an editable TextField has focus, a non-zero keyboard inset is valid.
      focusNode.requestFocus();
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await tester.pump(const Duration(seconds: 1));
      expect(clearCalls, 0);

      // Unfocusing while the keyboard animates down smoothly must NOT trigger
      // recovery if the inset keeps changing and settles to zero.
      focusNode.unfocus();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      tester.view.viewInsets = const FakeViewPadding(bottom: 160);
      await tester.pump(const Duration(milliseconds: 200));
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump(const Duration(seconds: 1));
      expect(clearCalls, 0);

      // If a phantom keyboard inset remains stuck with no text field focused,
      // the guard requests native IME recovery once after the settle delay.
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await tester.pump(const Duration(milliseconds: 400));
      expect(clearCalls, 0);
      await tester.pump(const Duration(milliseconds: 200));
      expect(clearCalls, 1);

      // Does not spam repeated calls while the same inset stays unchanged.
      await tester.pump(const Duration(seconds: 2));
      expect(clearCalls, 1);

      // Returning from background retries recovery if the inset is still stuck.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 600));
      expect(clearCalls, 2);

      // Once native clears the inset to zero, a later stale episode recovers again.
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump(const Duration(milliseconds: 600));
      expect(clearCalls, 3);

      // Focusing read-only SelectableText does not block stale IME recovery.
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump();
      await tester.tap(find.text('Read-only text'));
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump(const Duration(milliseconds: 600));
      expect(clearCalls, 4);
    },
  );

  testWidgets('does nothing on non-Android platforms', (
    WidgetTester tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    addTearDown(tester.view.reset);

    int clearCalls = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      ImeInsetsGuard.defaultChannel,
      (MethodCall call) async {
        clearCalls += 1;
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        ImeInsetsGuard.defaultChannel,
        null,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) =>
            ImeInsetsGuard(child: child!),
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );

    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump(const Duration(seconds: 1));
    expect(clearCalls, 0);
  });
}
