import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/chat/mermaid/mermaid_diagram.dart';
import 'package:speeddial_app/src/ui/chat/message_view.dart';
import 'package:speeddial_app/src/ui/chat/message_highlighter.dart';

void main() {
  for (final double width in <double>[390, 1440]) {
    for (final double scale in <double>[1, 1.5]) {
      testWidgets('wrapped code list items do not overlap ($width, $scale)', (
        WidgetTester tester,
      ) async {
        tester.view.physicalSize = Size(width, 1400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final List<String> paths = <String>[
          for (final String day in <String>['06', '05', '02'])
            '~/.codex/sessions/2026/10/$day/rollout-2026-10-${day}T08-04-09-019a0f90-c9eb-77b1-8c75-123456789abc.jsonl',
        ];
        await tester.pumpWidget(
          MaterialApp(
            theme: buildSpeedDialLightTheme(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: Scaffold(
              body: SingleChildScrollView(
                child: SelectionArea(
                  child: AgentMessageView(
                    text:
                        "What's left:\n\n- **The Codex logs:** The most recent ones:\n"
                        '${paths.map((path) => "  - `$path`").join("\n")}\n'
                        '- **The branch** still exists.\n\nAfter the list.',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        for (int index = 0; index < paths.length; index++) {
          final Rect code = tester.getRect(find.text(paths[index]));
          final Rect next = index + 1 < paths.length
              ? tester.getRect(find.text(paths[index + 1]))
              : tester.getRect(
                  find.byWidgetPredicate(
                    (widget) =>
                        widget is RichText &&
                        widget.text.toPlainText().startsWith('The branch'),
                  ),
                );
          expect(
            code.bottom,
            lessThanOrEqualTo(next.top),
            reason: 'Wrapped path must not paint over the next list item',
          );
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final double width in <double>[390, 720, 1440]) {
    for (final bool dark in <bool>[false, true]) {
      testWidgets('table cells stay contained ($width, dark: $dark)', (
        WidgetTester tester,
      ) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          MaterialApp(
            theme: dark ? buildSpeedDialTheme() : buildSpeedDialLightTheme(),
            home: const Scaffold(
              body: SelectionArea(
                child: AgentMessageView(
                  text:
                      '| # | Live Merchant Name | Company Name | `live_merchant.uuid` | Captured (2w) | Size Tier |\n'
                      '| --: | :-- | :-- | :-- | --: | :-- |\n'
                      '| 1 | Steam (Korea) | Steam (Korea) | `6kray9w0s2cj2wjcc66737` | 780,706 | Enterprise |\n'
                      '| 2 | Weverse Shop JAPAN(V.2) | ＷＥＶＥＲＳＥ ＪＡＰＡＮ株式会社 | `0g4f7rlnbdv0i7ri4mmg4iaa` | 134,771 | Enterprise |\n'
                      '| 3 | TikTok (2) | PIPO (SG) PTE. LTD. | `7taib0ci288nzfnf32txx1mku` | 38,798 | Large |',
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final Finder table = find.byType(Table);
        final Finder cells = find.descendant(
          of: table,
          matching: find.byType(TableCell),
        );
        for (final Element cell in cells.evaluate()) {
          final Rect bounds = tester.getRect(
            find.byElementPredicate((e) => e == cell),
          );
          final Finder paragraphs = find.descendant(
            of: find.byElementPredicate((e) => e == cell),
            matching: find.byType(RichText),
          );
          for (final Element paragraph in paragraphs.evaluate()) {
            final Rect textBounds = tester.getRect(
              find.byElementPredicate((e) => e == paragraph),
            );
            expect(bounds.inflate(0.1).contains(textBounds.topLeft), isTrue);
            expect(
              bounds.inflate(0.1).contains(textBounds.bottomRight),
              isTrue,
            );
          }
        }
        // A rank column should not consume as much room as an identifier.
        expect(
          tester.getSize(cells.at(0)).width,
          lessThan(tester.getSize(cells.at(3)).width / 2),
        );
        final Finder scrollable = find.descendant(
          of: find.byType(AgentMessageView),
          matching: find.byType(Scrollable),
        );
        final ScrollPosition position = tester
            .state<ScrollableState>(scrollable)
            .position;
        if (width < 1000) {
          expect(position.maxScrollExtent, greaterThan(0));
          await tester.drag(
            find.byType(SingleChildScrollView),
            const Offset(-300, 0),
          );
          await tester.pumpAndSettle();
          expect(position.pixels, greaterThan(0));
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final bool quoted in <bool>[true, false]) {
    for (final bool dark in <bool>[true, false]) {
      testWidgets(
        'inline code paints selection (quoted: $quoted, ${dark ? 'dark' : 'light'})',
        (tester) async {
          SelectedContent? selected;
          await tester.pumpWidget(
            MaterialApp(
              theme: dark ? buildSpeedDialTheme() : buildSpeedDialLightTheme(),
              home: Scaffold(
                body: SelectionArea(
                  onSelectionChanged: (value) => selected = value,
                  child: RepaintBoundary(
                    key: Key('inline-selection'),
                    child: AgentMessageView(
                      text: quoted
                          ? '> Before the identifier.\n>\n> `alpha beta gamma`\n>\n> After the identifier.'
                          : 'Before the identifier.\n\n`alpha beta gamma`\n\nAfter the identifier.',
                      streaming: true,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          final Finder code = find.text('alpha beta gamma');
          final RenderRepaintBoundary boundary = tester.renderObject(
            find.byKey(const Key('inline-selection')),
          );
          Future<Uint8List> pixels() async {
            final ui.Image image = await boundary.toImage();
            final ByteData data = (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            image.dispose();
            return data.buffer.asUint8List();
          }

          final Uint8List before = (await tester.runAsync(pixels))!;
          final Offset start = tester.getTopLeft(code) + const Offset(1, 8);
          final TestGesture gesture = await tester.startGesture(
            start,
            kind: PointerDeviceKind.mouse,
          );
          await gesture.moveTo(tester.getTopRight(code) + const Offset(-1, 8));
          await tester.pump();
          await gesture.up();
          await tester.pump();
          expect(selected?.plainText, contains('alpha beta'));
          final Uint8List after = (await tester.runAsync(pixels))!;
          final Rect rect = tester
              .getRect(code)
              .shift(
                -tester.getTopLeft(find.byKey(const Key('inline-selection'))),
              );
          int changed = 0;
          for (int y = rect.top.ceil(); y < rect.bottom.floor(); y++) {
            for (int x = rect.left.ceil(); x < rect.right.floor(); x++) {
              final int pixel = (y * boundary.size.width.toInt() + x) * 4;
              if ((before[pixel] - after[pixel]).abs() > 15 ||
                  (before[pixel + 1] - after[pixel + 1]).abs() > 15 ||
                  (before[pixel + 2] - after[pixel + 2]).abs() > 15) {
                changed++;
              }
            }
          }
          expect(changed, greaterThan(200));
        },
      );
    }
  }

  for (final double width in <double>[390, 1440]) {
    for (final bool quoted in <bool>[false, true]) {
      testWidgets('inline code flows into prose ($width, quoted: $quoted)', (
        WidgetTester tester,
      ) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: SelectionArea(
                child: AgentMessageView(
                  text:
                      '${quoted ? '> ' : ''}Pull `main`, rebuild with the '
                      'existing secrets, and reinstall on the phone. '
                      'Check the build and device setup.',
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final RenderParagraph paragraph = tester.renderObject(
          find.byWidgetPredicate(
            (Widget widget) =>
                widget is RichText &&
                widget.text.toPlainText().startsWith('Pull '),
          ),
        );
        final String text = paragraph.text.toPlainText();
        // The comma and subsequent words must share the code's line when
        // there is room, even when the rest of the sentence needs to wrap.
        expect(text, contains(', rebuild'));
        final int comma = text.indexOf(',');
        final Rect commaRect = paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: comma, extentOffset: comma + 1),
            )
            .single
            .toRect()
            .shift(paragraph.localToGlobal(Offset.zero));
        final Rect codeRect = tester.getRect(find.text('main'));
        expect(commaRect.center.dy, closeTo(codeRect.center.dy, 4));
        expect(commaRect.left, closeTo(codeRect.right, 1));
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final double width in <double>[390, 1440]) {
    for (final bool quoted in <bool>[false, true]) {
      testWidgets('links flow into prose ($width, quoted: $quoted)', (
        WidgetTester tester,
      ) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildSpeedDialTheme(),
            home: Scaffold(
              body: SelectionArea(
                child: AgentMessageView(
                  text:
                      '${quoted ? '> ' : ''}Schema design tailored to those '
                      'queries ([documentation](https://example.com/docs)). '
                      'For this incident, deploy this fix first.',
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final RenderParagraph paragraph = tester.renderObject(
          find.byWidgetPredicate(
            (Widget widget) =>
                widget is RichText &&
                widget.text.toPlainText().startsWith('Schema '),
          ),
        );
        final String text = paragraph.text.toPlainText();
        expect(text, contains('(documentation). For this incident'));
        Rect boxAt(int offset) => paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: offset, extentOffset: offset + 1),
            )
            .single
            .toRect();
        final int open = text.indexOf('(');
        final int link = text.indexOf('documentation');
        final int close = text.indexOf(')');
        // Parentheses hug the link on its line instead of being split off.
        expect(boxAt(open).center.dy, closeTo(boxAt(link).center.dy, 1));
        expect(boxAt(close).center.dy, closeTo(boxAt(link).center.dy, 1));
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('block copy preserves paragraphs, links and code indentation', (
    tester,
  ) async {
    final List<String> copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add(
            (call.arguments as Map<Object?, Object?>)['text']! as String,
          );
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: const Scaffold(
          body: SelectionArea(
            child: AgentMessageView(
              streaming: true,
              text: '> A **bold** [link](https://example.com).\n>\n> Sender: `person@example.com`  \n> Subject: Hello\n>\n> 3. First task\n> 4. Second task\n>\n> ```\n> first\n>   second\n> ```',
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Copy quote'));
    await tester.pump();
    expect(
      copied.single,
      'A bold link.\n\nSender: person@example.com\nSubject: Hello\n\n3. First task\n4. Second task\n\nfirst\n  second',
    );
    expect(find.text('Copied'), findsOneWidget);
    await tester.tap(find.text('Copy code'));
    await tester.pump();
    expect(copied.last, 'first\n  second');
    expect(find.text('Copied'), findsNWidgets(2));
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Copied'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('highlighted code follows theme changes in both directions', (
    WidgetTester tester,
  ) async {
    const String code = 'void main() { final value = 42; }';
    final Map<Brightness, TextSpan> expected = <Brightness, TextSpan>{};
    await tester.runAsync(() async {
      for (final Brightness brightness in Brightness.values) {
        expected[brightness] = (await MessageHighlighter.instance.highlight(
          <String, String>{code: 'dart'},
          brightness: brightness,
          background:
              (brightness == Brightness.light
                      ? buildSpeedDialLightTheme()
                      : buildSpeedDialTheme())
                  .speedDialColors
                  .codeBackground,
        ))[code]!;
      }
    });
    final ThemeData light = buildSpeedDialLightTheme();
    final ThemeData dark = buildSpeedDialTheme();
    for (final Brightness brightness in <Brightness>[
      Brightness.light,
      Brightness.dark,
      Brightness.light,
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: light,
          darkTheme: dark,
          themeMode: brightness == Brightness.light
              ? ThemeMode.light
              : ThemeMode.dark,
          home: const Scaffold(
            body: AgentMessageView(text: '```dart\n$code\n```'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(AgentMessageView.settleDelay);
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      });
      await tester.pumpAndSettle();
      final RichText rendered = tester.widget<RichText>(
        find.byWidgetPredicate(
          (Widget widget) =>
              widget is RichText && widget.text.toPlainText() == code,
        ),
      );
      expect(
        (rendered.text as TextSpan).children!.single,
        same(expected[brightness]),
      );
    }
  });

  testWidgets('message colors settle after animated theme changes', (
    WidgetTester tester,
  ) async {
    final ThemeData light = buildSpeedDialLightTheme();
    final ThemeData dark = buildSpeedDialTheme();
    Future<void> show(ThemeMode mode) => tester.pumpWidget(
      MaterialApp(
        theme: light,
        darkTheme: dark,
        themeMode: mode,
        home: const Scaffold(
          body: AgentMessageView(
            text: 'Readable answer\n\n- List item\n\n```\nplain code\n```',
            streaming: true,
          ),
        ),
      ),
    );

    await show(ThemeMode.light);
    for (final ThemeMode mode in [ThemeMode.dark, ThemeMode.light]) {
      await show(mode);
      // Render intermediate colors after brightness has already switched.
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();
      final ThemeData theme = mode == ThemeMode.dark ? dark : light;
      final MarkdownStyleSheet styles = tester
          .widget<MarkdownBody>(find.byType(MarkdownBody))
          .styleSheet!;
      expect(styles.p?.color, theme.colorScheme.onSurface);
      expect(styles.listBullet?.color, theme.colorScheme.onSurface);
      final Color background =
          (styles.codeblockDecoration! as BoxDecoration).color!;
      expect(background, theme.speedDialColors.codeBackground);
      final double foregroundLuminance = styles.code!.color!.computeLuminance();
      final double backgroundLuminance = background.computeLuminance();
      final double contrast = foregroundLuminance > backgroundLuminance
          ? (foregroundLuminance + 0.05) / (backgroundLuminance + 0.05)
          : (backgroundLuminance + 0.05) / (foregroundLuminance + 0.05);
      expect(contrast, greaterThanOrEqualTo(4.5));
    }
  });

  testWidgets('code block selection has a visible highlight', (
    WidgetTester tester,
  ) async {
    SelectedContent? selected;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: SelectionArea(
            onSelectionChanged: (SelectedContent? value) => selected = value,
            child: const RepaintBoundary(
              key: Key('code-selection'),
              child: AgentMessageView(text: '```\nalpha beta gamma\n```'),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();

    final Finder code = find.textContaining('alpha beta', findRichText: true);
    final Finder boundaryFinder = find.byKey(const Key('code-selection'));
    final RenderRepaintBoundary boundary = tester.renderObject(boundaryFinder);
    final Rect codeRect = tester
        .getRect(code.first)
        .shift(-tester.getTopLeft(boundaryFinder));
    Future<Uint8List> pixels() async {
      final ui.Image image = await boundary.toImage();
      final ByteData data = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      image.dispose();
      return data.buffer.asUint8List();
    }

    final Uint8List before = (await tester.runAsync(pixels))!;
    final Offset start = tester.getTopLeft(code.first) + const Offset(4, 10);
    final TestGesture gesture = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await gesture.moveTo(start + const Offset(90, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    expect(selected?.plainText, contains('alpha'));

    final Uint8List after = (await tester.runAsync(pixels))!;
    final int width = boundary.size.width.toInt();
    int changedTextPixels = 0;
    for (int y = codeRect.top.ceil(); y < codeRect.bottom.floor(); y++) {
      for (int x = codeRect.left.ceil(); x < codeRect.right.floor(); x++) {
        final int red = (y * width + x) * 4;
        if (before[red + 2] <= 150) continue;
        // Largest per-channel shift, so the check holds for any accent hue.
        int delta = 0;
        for (int channel = 0; channel < 3; channel++) {
          final int d = (after[red + channel] - before[red + channel]).abs();
          if (d > delta) delta = d;
        }
        if (delta > 20) changedTextPixels++;
      }
    }
    // A selection painted only behind the glyphs leaves these pixels unchanged.
    expect(changedTextPixels, greaterThan(100));
  });

  testWidgets(
    'streaming batches Markdown updates and completion flushes immediately',
    (tester) async {
      Future<void> show(String text, {bool streaming = true}) =>
          tester.pumpWidget(
            MaterialApp(
              theme: buildSpeedDialTheme(),
              home: Scaffold(
                body: AgentMessageView(text: text, streaming: streaming),
              ),
            ),
          );
      String rendered() =>
          tester.widget<MarkdownBody>(find.byType(MarkdownBody)).data;
      await show('a');
      await show('ab');
      expect(rendered(), 'a');
      await tester.pump(const Duration(milliseconds: 50));
      await show('abc');
      expect(rendered(), 'a');
      await tester.pump(const Duration(milliseconds: 50));
      expect(rendered(), 'abc');
      await show('replacement');
      expect(rendered(), 'replacement');
      await show('abcd');
      await show('final **answer**', streaming: false);
      expect(rendered(), 'final **answer**');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'streaming pauses do not trigger highlighting or remount Markdown',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: const Scaffold(
            body: AgentMessageView(
              text: '```dart\nvoid main() {}\n```',
              streaming: true,
            ),
          ),
        ),
      );
      final Element body = tester.element(find.byType(MarkdownBody));
      await tester.pump(const Duration(seconds: 2));
      expect(
        identical(body, tester.element(find.byType(MarkdownBody))),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('drag selection crosses inline code and list items', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const String message =
        r'Start of message with `ops-${environment_prefix}@${base_domain}` '
        'and **bold text** plus [link text](https://example.com) that wraps '
        'across multiple lines.\n\n'
        '> Quoted instructions.\n>\n> ```dart\n> void main() {}\n> ```\n\n'
        'What I verified:\n\n'
        '- First item in the list spans multiple lines of text.\n'
        '- Second item in the list spans multiple lines of text.\n\n'
        'End of message after the list.';
    final List<MethodCall> clipboardCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        clipboardCalls.add(call);
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: const Scaffold(
          body: SelectionArea(
            child: RepaintBoundary(
              key: Key('cross-selection'),
              child: AgentMessageView(text: message),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();

    final Finder boundaryFinder = find.byKey(const Key('cross-selection'));
    final RenderRepaintBoundary boundary = tester.renderObject(boundaryFinder);
    Future<Uint8List> pixels() async {
      final ui.Image image = await boundary.toImage();
      final ByteData data = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      image.dispose();
      return data.buffer.asUint8List();
    }

    final Rect codeRect = tester
        .getRect(find.textContaining('void main()', findRichText: true).first)
        .shift(-tester.getTopLeft(boundaryFinder));
    final Uint8List before = (await tester.runAsync(pixels))!;

    final Offset start =
        tester.getTopLeft(
          find.textContaining('Start of message', findRichText: true).first,
        ) +
        const Offset(3, 12);
    final Offset end =
        tester.getTopLeft(
          find.textContaining('End of message', findRichText: true).first,
        ) +
        const Offset(170, 12);
    final TestGesture gesture = await tester.startGesture(start);
    await tester.pump(const Duration(milliseconds: 600));
    for (int step = 1; step <= 12; step++) {
      await gesture.moveTo(Offset.lerp(start, end, step / 12)!);
      await tester.pump(const Duration(milliseconds: 20));
    }
    await gesture.up();
    await tester.pump();

    final Uint8List after = (await tester.runAsync(pixels))!;
    final int width = boundary.size.width.toInt();
    int changedTextPixels = 0;
    for (int y = codeRect.top.ceil(); y < codeRect.bottom.floor(); y++) {
      for (int x = codeRect.left.ceil(); x < codeRect.right.floor(); x++) {
        final int red = (y * width + x) * 4;
        if (before[red + 2] <= 150) continue;
        // Largest per-channel shift, so the check holds for any accent hue.
        int delta = 0;
        for (int channel = 0; channel < 3; channel++) {
          final int d = (after[red + channel] - before[red + channel]).abs();
          if (d > delta) delta = d;
        }
        if (delta > 20) changedTextPixels++;
      }
    }
    expect(changedTextPixels, greaterThan(100));

    final BuildContext context = tester.element(
      find.textContaining('Start of message', findRichText: true).first,
    );
    Actions.invoke(context, CopySelectionTextIntent.copy);
    final Iterable<MethodCall> writes = clipboardCalls.where(
      (MethodCall call) => call.method == 'Clipboard.setData',
    );
    expect(writes, hasLength(1));
    final String copied =
        (writes.single.arguments! as Map<Object?, Object?>)['text']! as String;
    expect(copied, contains(r'ops-${environment_prefix}@${base_domain}'));
    expect(copied, contains('bold text'));
    expect(copied, contains('link text'));
    expect(copied, contains('void main() {}'));
    expect(copied, contains('Quoted instructions.'));
    expect(copied, isNot(contains('Copy quote')));
    expect(copied, isNot(contains('Copy code')));
    expect(copied, contains('First item in the list'));
    expect(copied, contains('Second item in the list'));
    expect(copied, contains('End of message'));
  });

  testWidgets('selection handle over a list marker reaches item text', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const String message =
        'Start of message with `inline code` and more text that wraps across '
        'multiple lines.\n\n'
        'What I verified:\n\n'
        '- First item in the list spans multiple lines of text.\n'
        '- Second item in the list spans multiple lines of text.\n\n'
        'End of message after the list.';
    final List<MethodCall> clipboardCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        clipboardCalls.add(call);
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: const Scaffold(
          body: SelectionArea(child: AgentMessageView(text: message)),
        ),
      ),
    );
    await tester.pump();
    final Offset start =
        tester.getTopLeft(
          find.textContaining('Start of message', findRichText: true).first,
        ) +
        const Offset(5, 12);
    await tester.longPressAt(start);
    await tester.pump();
    // A handle dragged straight down through the marker gutter used to stop
    // on a bullet and omit the first item's text from the selection.
    final Offset end = tester.getCenter(find.text('•').last);
    final Finder handles = find.byWidgetPredicate(
      (Widget widget) =>
          widget.runtimeType.toString() == '_SelectionHandleOverlay',
    );
    expect(handles, findsNWidgets(2));
    final Finder endHandle = find.descendant(
      of: handles.last,
      matching: find.byType(RawGestureDetector),
    );
    await tester.drag(endHandle.first, end - tester.getCenter(endHandle.first));
    await tester.pump();
    final BuildContext context = tester.element(
      find.textContaining('Start of message', findRichText: true).first,
    );
    Actions.invoke(context, CopySelectionTextIntent.copy);
    final Iterable<MethodCall> writes = clipboardCalls.where(
      (MethodCall call) => call.method == 'Clipboard.setData',
    );
    expect(writes, hasLength(1));
    final String copied =
        (writes.single.arguments! as Map<Object?, Object?>)['text']! as String;
    expect(copied, contains('inline code'));
    expect(copied, contains('•'));
    expect(copied, contains('First item in the list'));
  });

  testWidgets('agent markdown links open externally', (
    WidgetTester tester,
  ) async {
    Uri? opened;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: SelectionArea(
            child: AgentMessageView(
              text: '[Open the link](https://example.com/docs)',
              launchExternal: (Uri uri) async {
                opened = uri;
                return true;
              },
            ),
          ),
        ),
      ),
    );

    final Finder link = find.text('Open the link', findRichText: true);
    expect(link, findsOneWidget);

    await tester.tap(link);
    await tester.pump();

    expect(opened, Uri.parse('https://example.com/docs'));
  });

  testWidgets('agent markdown link context menu copies its URL', (
    WidgetTester tester,
  ) async {
    final List<MethodCall> clipboardCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        clipboardCalls.add(call);
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: const Scaffold(
          body: SelectionArea(
            child: AgentMessageView(
              text: '[Copy this link](https://example.com/a?b=c#section)',
            ),
          ),
        ),
      ),
    );

    await tester.tap(
      find.text('Copy this link'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Copy URL'), findsOneWidget);

    await tester.tap(find.text('Copy URL'));
    await tester.pumpAndSettle();

    final MethodCall write = clipboardCalls.singleWhere(
      (MethodCall call) => call.method == 'Clipboard.setData',
    );
    expect(
      (write.arguments! as Map<Object?, Object?>)['text'],
      'https://example.com/a?b=c#section',
    );
    expect(find.text('URL copied'), findsOneWidget);
  });

  testWidgets('agent markdown reports an external launch failure', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AgentMessageView(
            text: '[Broken link](https://example.invalid)',
            launchExternal: (Uri uri) async => false,
          ),
        ),
      ),
    );

    await tester.tap(find.text('Broken link'));
    await tester.pumpAndSettle();

    expect(
      find.text('Could not open URL. Right-click it to copy the URL.'),
      findsOneWidget,
    );
  });

  test('local file href parsing supports agent link formats', () {
    expect(localFilePathFromHref('lib/main.dart'), 'lib/main.dart');
    expect(
      localFilePathFromHref('/work/project/lib/main.dart:42:7'),
      '/work/project/lib/main.dart',
    );
    expect(
      localFilePathFromHref('file:///work/project/my%20report.pdf#L4'),
      '/work/project/my report.pdf',
    );
    expect(
      localFilePathFromHref(r'C:\work\project\main.dart:12'),
      r'C:\work\project\main.dart',
    );
    expect(localFilePathFromHref('https://example.com/file.txt'), isNull);
    expect(localFilePathFromHref('mailto:person@example.com'), isNull);
    expect(localFilePathFromHref('#section'), isNull);
  });

  testWidgets('agent markdown local links request a session file', (
    WidgetTester tester,
  ) async {
    String? openedPath;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: SelectionArea(
            child: AgentMessageView(
              text: '[Open result](/work/project/result.pdf:12)',
              openLocalFile: (String path) async {
                openedPath = path;
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open result', findRichText: true));
    await tester.pump();

    expect(openedPath, '/work/project/result.pdf');
  });

  group('mermaid', () {
    const String diagram =
        'flowchart LR\n  A["MySQL<br/>tables"] --> B["ClickPipes"] --> C';

    Future<void> show(
      WidgetTester tester,
      String text, {
      bool streaming = false,
    }) => tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AgentMessageView(text: text, streaming: streaming),
        ),
      ),
    );

    Finder painted() => find.byWidgetPredicate(
      (Widget w) => w is CustomPaint && w.painter is MermaidPainter,
    );

    testWidgets('renders a mermaid fence and toggles to its source', (
      WidgetTester tester,
    ) async {
      await show(tester, 'Plan:\n\n```mermaid\n$diagram\n```\n');
      expect(painted(), findsOneWidget);
      expect(
        find.textContaining('ClickPipes', findRichText: true),
        findsNothing,
      );

      await tester.tap(find.byTooltip('Show source'));
      await tester.pump();
      expect(painted(), findsNothing);
      expect(
        find.textContaining('ClickPipes', findRichText: true),
        findsOneWidget,
      );

      // A highlight batch remounts the markdown; the choice persists.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(painted(), findsNothing);

      await tester.tap(find.byTooltip('Show diagram'));
      await tester.pump();
      expect(painted(), findsOneWidget);
    });

    testWidgets('untagged flowchart fences render too', (
      WidgetTester tester,
    ) async {
      await show(tester, '```\n$diagram\n```');
      expect(painted(), findsOneWidget);
    });

    testWidgets('unsupported diagrams stay plain code', (
      WidgetTester tester,
    ) async {
      await show(tester, '```mermaid\nsequenceDiagram\n  A->>B: hi\n```');
      expect(painted(), findsNothing);
      expect(find.textContaining('A->>B', findRichText: true), findsOneWidget);
    });

    testWidgets('a still-streaming fence waits for its closing marker', (
      WidgetTester tester,
    ) async {
      await show(tester, '```mermaid\n$diagram', streaming: true);
      expect(painted(), findsNothing);

      await show(tester, '```mermaid\n$diagram\n```\nMore', streaming: true);
      await tester.pump(AgentMessageView.streamRenderInterval);
      expect(painted(), findsOneWidget);
    });

    testWidgets('expand opens a full-screen viewer', (
      WidgetTester tester,
    ) async {
      await show(tester, '```mermaid\n$diagram\n```');
      await tester.tap(find.byTooltip('Expand diagram'));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(painted(), findsNWidgets(2));

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsNothing);
    });

    testWidgets('wide diagrams fit narrow screens', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final StringBuffer wide = StringBuffer('flowchart LR\n');
      for (int i = 0; i < 10; i++) {
        wide.writeln('  n$i["Step number $i"] --> n${i + 1}');
      }
      await show(tester, '```mermaid\n$wide```');
      expect(painted(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('typewriter', () {
    const String reply =
        'First line of the reply.\n\n'
        'A second paragraph follows it.\n\n'
        'Then a third.\n\n'
        'And a fourth to finish.';
    final Finder typewriter = find.byKey(const Key('typewriter'));
    final Finder body = find.byType(MarkdownBody);
    double typed(WidgetTester tester) => tester.getSize(typewriter).height;
    double whole(WidgetTester tester) => tester.getSize(body).height;

    Widget view(String text, {required bool writing}) => MaterialApp(
      theme: buildSpeedDialTheme(),
      home: Scaffold(
        body: AgentMessageView(text: text, streaming: true, writing: writing),
      ),
    );

    Future<void> frames(WidgetTester tester, int count) async {
      for (int i = 0; i < count; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    testWidgets('a message first seen being written types itself out', (
      WidgetTester tester,
    ) async {
      // However it arrived — here all at once — it shows a line at a time
      // behind the ember.
      await tester.pumpWidget(view(reply, writing: true));
      await frames(tester, 3);
      expect(typed(tester), greaterThan(0));
      expect(typed(tester), lessThan(whole(tester)));
      expect(typewriter, paints..circle());

      await frames(tester, 90);
      expect(typed(tester), whole(tester));
      // Caught up while still writing: the ember waits at the end.
      expect(typewriter, paints..circle());

      await tester.pumpWidget(view(reply, writing: false));
      // Its pop and smoke take a second.
      await frames(tester, 80);
      expect(typewriter, isNot(paints..circle()));
      expect(typed(tester), whole(tester));
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('the ember pops once the message is done', (
      WidgetTester tester,
    ) async {
      int sparks() {
        int count = 0;
        expect(
          typewriter,
          paints..everything((Symbol method, List<dynamic> arguments) {
            if (method == #drawLine) count++;
            return true;
          }),
        );
        return count;
      }

      await tester.pumpWidget(view(reply, writing: true));
      await frames(tester, 90);
      // Lingering at the end while it may go on: a spark now and then.
      expect(sparks(), lessThan(6));
      expect(typewriter, isNot(paints..path()));

      await tester.pumpWidget(view(reply, writing: false));
      await frames(tester, 4);
      // It bursts into sparks…
      expect(sparks(), greaterThanOrEqualTo(12));
      await frames(tester, 12);
      // …then smoke curls up from where it was…
      expect(typewriter, paints..path());
      // …and clears.
      await frames(tester, 60);
      expect(typewriter, isNot(paints..circle()));
      expect(typewriter, isNot(paints..path()));
      expect(sparks(), 0);
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('freshly typed text glows behind the ember, then cools', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(view(reply, writing: true));
      await frames(tester, 3);
      // Laid over the text, so no code block's own background can hide it.
      expect(
        typewriter,
        paints
          ..paragraph()
          ..rrect(),
      );

      await frames(tester, 90);
      // Typed out a while ago: cold, while the ember waits on.
      expect(typed(tester), whole(tester));
      expect(typewriter, isNot(paints..rrect()));
      expect(typewriter, paints..circle());
    });

    testWidgets('text landing in bulk sweeps in heat, not a spray of sparks', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(800, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      int sparks() {
        int count = 0;
        expect(
          typewriter,
          paints..everything((Symbol method, List<dynamic> arguments) {
            if (method == #drawLine) count++;
            return true;
          }),
        );
        return count;
      }

      await tester.pumpWidget(
        view(List<String>.filled(8, reply).join('\n\n'), writing: true),
      );
      await frames(tester, 20);
      expect(typed(tester), lessThan(whole(tester)));
      expect(typewriter, paints..rrect());
      // A spark every few characters would be a spray of some twenty.
      expect(sparks(), lessThan(12));
    });

    testWidgets('text arriving later types on from where it was', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(view('First line of the reply.', writing: true));
      await frames(tester, 30);
      final double first = whole(tester);
      expect(typed(tester), first);

      await tester.pumpWidget(view(reply, writing: true));
      await tester.pump(AgentMessageView.streamRenderInterval);
      await frames(tester, 2);
      expect(typed(tester), greaterThanOrEqualTo(first));
      expect(typed(tester), lessThan(whole(tester)));
      await frames(tester, 90);
      expect(typed(tester), whole(tester));

      await tester.pumpWidget(view(reply, writing: false));
      await frames(tester, 60);
    });

    testWidgets('a message first seen finished shows whole', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(view(reply, writing: false));
      expect(typed(tester), whole(tester));
      expect(typewriter, isNot(paints..circle()));
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('a message completed before its first paint keeps its height', (
      WidgetTester tester,
    ) async {
      final ThemeData theme = buildSpeedDialTheme();
      final ValueNotifier<bool> visible = ValueNotifier<bool>(false);
      addTearDown(visible.dispose);
      Widget host({required bool writing}) => MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ValueListenableBuilder<bool>(
                valueListenable: visible,
                builder: (BuildContext context, bool shown, Widget? child) =>
                    Opacity(opacity: shown ? 1 : 0, child: child),
                child: AgentMessageView(text: reply, writing: writing),
              ),
              const Text('Next tool call'),
            ],
          ),
        ),
      );

      // Cached timeline rows can lay out and finish before being painted.
      await tester.pumpWidget(host(writing: true));
      await tester.pumpWidget(host(writing: false));
      await frames(tester, 90);
      expect(typed(tester), whole(tester));
      visible.value = true;
      await tester.pump();
      expect(typed(tester), whole(tester));
      expect(
        tester.getTopLeft(find.text('Next tool call')).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(body).dy),
      );
    });

    testWidgets('a parent laying it out at two widths settles on one', (
      WidgetTester tester,
    ) async {
      // Like the message row choosing between inline and stacked actions:
      // the typed height at one width must not steer the other's layout.
      const String text =
          'Waiting for the re-run of session engine test dart task to complete.';
      final List<double> widths = <double>[];
      final List<double> heights = <double>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: _TwoWidths(
                wide: 560,
                narrow: 440,
                // Two lines fit under it wide; three narrow do not.
                column: 74,
                onLayout: (Size size) {
                  widths.add(size.width);
                  heights.add(size.height);
                },
                child: const AgentMessageView(
                  text: text,
                  streaming: true,
                  writing: true,
                ),
              ),
            ),
          ),
        ),
      );
      await frames(tester, 90);
      widths.clear();
      heights.clear();
      // Caught up, the ember waits at the end: frames keep coming, and the
      // layout they lay out must hold still.
      await frames(tester, 10);
      expect(widths.toSet(), hasLength(lessThanOrEqualTo(1)));
      expect(heights.toSet(), hasLength(lessThanOrEqualTo(1)));
      // Three lines narrow outgrow the actions, so the wide layout wins,
      // with all of the text inside it.
      expect(tester.getSize(find.byType(AgentMessageView)).width, 560);
      expect(typed(tester), whole(tester));
    });

    testWidgets('reduced motion shows the message whole', (
      WidgetTester tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pumpWidget(view(reply, writing: true));
      await tester.pump();
      expect(typed(tester), whole(tester));
      expect(typewriter, isNot(paints..circle()));
      expect(typewriter, isNot(paints..rrect()));
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('scrolling a typed message away and back does not retype it', (
      WidgetTester tester,
    ) async {
      final PageStorageBucket bucket = PageStorageBucket();
      Widget host({required bool shown}) => MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: PageStorage(
            bucket: bucket,
            child: shown
                ? const KeyedSubtree(
                    key: PageStorageKey<String>('reply'),
                    child: AgentMessageView(
                      text: reply,
                      streaming: true,
                      writing: true,
                    ),
                  )
                : const SizedBox(),
          ),
        ),
      );
      await tester.pumpWidget(host(shown: true));
      await frames(tester, 90);
      await tester.pumpWidget(host(shown: false));
      await tester.pumpWidget(host(shown: true));
      expect(typed(tester), whole(tester));
      await frames(tester, 2);
      expect(typed(tester), whole(tester));
    });
  });
}

/// Chooses a width for its child the way the message row places its
/// actions: wide (actions stacked beside it) unless that leaves the child
/// shorter than [column], then narrow (actions in a row) unless that makes
/// it as tall as [column] after all.
class _TwoWidths extends SingleChildRenderObjectWidget {
  const _TwoWidths({
    required this.wide,
    required this.narrow,
    required this.column,
    required this.onLayout,
    required super.child,
  });

  final double wide;
  final double narrow;
  final double column;
  final void Function(Size size) onLayout;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderTwoWidths(wide, narrow, column, onLayout);
}

class _RenderTwoWidths extends RenderProxyBox {
  _RenderTwoWidths(this.wide, this.narrow, this.column, this.onLayout);

  final double wide;
  final double narrow;
  final double column;
  final void Function(Size size) onLayout;

  @override
  void performLayout() {
    final RenderBox child = this.child!;
    child.layout(BoxConstraints(maxWidth: wide), parentUsesSize: true);
    if (child.size.height < column) {
      child.layout(BoxConstraints(maxWidth: narrow), parentUsesSize: true);
      if (child.size.height >= column) {
        child.layout(BoxConstraints(maxWidth: wide), parentUsesSize: true);
      }
    }
    size = constraints.constrain(child.size);
    onLayout(child.size);
  }
}
