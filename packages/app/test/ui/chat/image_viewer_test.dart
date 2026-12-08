import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/chat/composer.dart';
import 'package:speeddial_app/src/ui/chat/image_viewer.dart';
import 'package:speeddial_app/src/ui/chat/message_view.dart';
import 'package:speeddial_app/src/ui/chat/timeline.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

class _ImageSavePicker extends FilePicker {
  final Completer<String?> result = Completer<String?>();
  int calls = 0;
  String? suggestedName;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) {
    calls++;
    suggestedName = fileName;
    return result.future;
  }
}

const String _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhf'
    'DwAChwGA60e6kgAAAABJRU5ErkJggg==';
const String _svgMarkup =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">'
    '<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">'
    '<stop offset="0" stop-color="#ff7a33"/>'
    '<stop offset="1" stop-color="#f59e0b"/>'
    '</linearGradient></defs>'
    '<rect width="64" height="64" rx="12" fill="url(#g)"/>'
    '<circle cx="32" cy="32" r="14" fill="currentColor"/>'
    '</svg>';
final String _svgBase64 = base64Encode(utf8.encode(_svgMarkup));
const Attachment _attachment = Attachment(
  id: 'image',
  name: 'original.png',
  mimeType: 'image/png',
  size: 70,
);
final Attachment _svgAttachment = Attachment(
  id: 'svg-image',
  name: 'diagram.svg',
  mimeType: 'image/svg+xml',
  size: utf8.encode(_svgMarkup).length,
);

void main() {
  late _ImageSavePicker picker;

  Future<void> open(
    WidgetTester tester, {
    String source = 'agent',
    Attachment attachment = _attachment,
    bool dark = true,
    bool reducedMotion = false,
    double width = 390,
  }) async {
    picker = _ImageSavePicker();
    FilePicker.platform = picker;
    tester.view.physicalSize = Size(width, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final SessionEvent event = switch (source) {
      'user' => UserMessageEvent(
        text: 'Attached image',
        attachments: <Attachment>[attachment],
        seq: 1,
      ),
      'tool' => ToolCallEvent(
        toolCall: ToolCall(
          id: 'view',
          title: 'View image',
          kind: 'read',
          status: ToolCallStatus.completed,
          content: <ToolCallContent>[ToolCallImage(attachment: attachment)],
          locations: <String>[],
        ),
        seq: 1,
      ),
      _ => ImageEvent(attachment: attachment, seq: 1),
    };
    await tester.pumpWidget(
      MaterialApp(
        theme: dark ? buildSpeedDialTheme() : buildSpeedDialLightTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: reducedMotion,
            padding: const EdgeInsets.only(top: 24, bottom: 34),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: Timeline(
            items: deriveTimelineItems(<SessionEvent>[event]),
            attachmentLoader: (String id) async => AttachmentData(
              id: id,
              name: attachment.name,
              mimeType: attachment.mimeType,
              size: base64Decode(_png).length,
              data: _png,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Image));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.byTooltip('Download image'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }

  for (final String source in <String>['user', 'agent', 'tool']) {
    testWidgets('$source image downloads its original bytes and filename', (
      WidgetTester tester,
    ) async {
      await open(tester, source: source);
      await tester.runAsync(() async {
        picker = _ImageSavePicker();
        FilePicker.platform = picker;
        final Directory directory = await Directory.systemTemp.createTemp(
          'image-download-',
        );
        try {
          final File file = File('${directory.path}/chosen.png');
          picker.result.complete(file.path);
          final IconButton button = tester.widget<IconButton>(
            find.byWidgetPredicate(
              (Widget widget) =>
                  widget is IconButton && widget.tooltip == 'Download image',
            ),
          );
          await (button.onPressed! as Future<void> Function())();
          expect(picker.suggestedName, _attachment.name);
          expect(picker.calls, 1);
          expect(await file.readAsBytes(), base64Decode(_png));
        } finally {
          await directory.delete(recursive: true);
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('Image saved'), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  for (final String source in <String>['user', 'agent', 'tool']) {
    testWidgets('$source extensionless image suggests a PNG filename', (
      WidgetTester tester,
    ) async {
      await open(
        tester,
        source: source,
        attachment: const Attachment(
          id: 'image',
          name: 'generated-image',
          mimeType: 'image/png',
          size: 70,
        ),
      );
      await tester.tap(find.byTooltip('Download image'));
      await tester.pump();
      expect(picker.suggestedName, 'generated-image.png');
      picker.result.complete(null);
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  test('image download suffixes follow the MIME type', () {
    for (final String extension in <String>[
      'png',
      'gif',
      'webp',
      'bmp',
      'avif',
      'heic',
      'heif',
    ]) {
      expect(
        imageDownloadName('image', 'image/$extension'),
        'image.$extension',
      );
    }
    expect(imageDownloadName('photo', 'image/jpeg'), 'photo.jpg');
    expect(imageDownloadName('photo.JPEG', 'image/jpeg'), 'photo.JPEG');
    expect(imageDownloadName('diagram', 'image/svg+xml'), 'diagram.svg');
    expect(imageDownloadName('scan', 'image/tiff'), 'scan.tiff');
    expect(imageDownloadName('icon', 'image/vnd.microsoft.icon'), 'icon.ico');
    expect(
      imageDownloadName('render.v2', 'Image/PNG; charset=binary'),
      'render.v2.png',
    );
    expect(imageDownloadName('/tmp/image', 'image/png'), 'image.png');
    expect(imageDownloadName('...', 'image/png'), 'image.png');
    expect(imageDownloadName('image', 'application/octet-stream'), 'image');
  });

  for (final bool dark in <bool>[true, false]) {
    for (final double width in <double>[390, 1440]) {
      testWidgets(
        'cancel and retry ($dark, $width) holds still in reduced motion',
        (WidgetTester tester) async {
          await open(tester, dark: dark, width: width, reducedMotion: true);
          await tester.tap(find.byTooltip('Download image'));
          await tester.pump();
          expect(
            tester
                .widget<IconButton>(
                  find.byWidgetPredicate(
                    (Widget widget) =>
                        widget is IconButton &&
                        widget.tooltip == 'Saving image…',
                  ),
                )
                .onPressed,
            isNull,
          );
          expect(picker.calls, 1);
          picker.result.complete(null);
          await tester.pump();
          await tester.pump();
          expect(find.text('Download cancelled'), findsOneWidget);
          expect(find.byTooltip('Download image'), findsOneWidget);
          expect(
            tester
                .widget<AnimatedSwitcher>(find.byType(AnimatedSwitcher).last)
                .duration,
            Duration.zero,
          );
          await tester.pumpAndSettle();
          expect(tester.hasRunningAnimations, isFalse);
          await tester.tap(find.byTooltip('Download image'));
          await tester.pump();
          expect(picker.calls, 2);
          expect(tester.takeException(), isNull);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.linux),
      );
    }
  }

  testWidgets('save failure is visible and allows another attempt', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.byTooltip('Download image'));
    await tester.pump();
    picker.result.completeError(StateError('Disk full'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Download failed:'), findsOneWidget);
    expect(find.textContaining('Disk full'), findsOneWidget);
    expect(find.byTooltip('Download image'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('closing during a save safely allows it to finish', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.byTooltip('Download image'));
    await tester.pump();
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    picker.result.complete(null);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(InteractiveViewer), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  for (final String source in <String>['user', 'agent', 'tool']) {
    testWidgets('$source SVG renders in timeline, opens viewer, and downloads', (
      WidgetTester tester,
    ) async {
      picker = _ImageSavePicker();
      FilePicker.platform = picker;
      final SessionEvent event = switch (source) {
        'user' => UserMessageEvent(
          text: 'Attached SVG',
          attachments: <Attachment>[_svgAttachment],
          seq: 1,
        ),
        'tool' => ToolCallEvent(
          toolCall: ToolCall(
            id: 'view',
            title: 'View SVG',
            kind: 'read',
            status: ToolCallStatus.completed,
            content: <ToolCallContent>[
              ToolCallImage(attachment: _svgAttachment),
            ],
            locations: const <String>[],
          ),
          seq: 1,
        ),
        _ => ImageEvent(attachment: _svgAttachment, seq: 1),
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: buildSpeedDialTheme(),
          home: Scaffold(
            body: Timeline(
              items: deriveTimelineItems(<SessionEvent>[event]),
              attachmentLoader: (String id) async => AttachmentData(
                id: id,
                name: _svgAttachment.name,
                mimeType: _svgAttachment.mimeType,
                size: _svgAttachment.size,
                data: _svgBase64,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsOneWidget);
      expect(find.byIcon(Icons.insert_drive_file_outlined), findsNothing);

      await tester.tap(find.byType(SvgPicture));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(InteractiveViewer),
          matching: find.byType(SvgPicture),
        ),
        findsOneWidget,
      );

      await tester.runAsync(() async {
        picker = _ImageSavePicker();
        FilePicker.platform = picker;
        final Directory directory = await Directory.systemTemp.createTemp(
          'svg-download-',
        );
        try {
          final File file = File('${directory.path}/saved.svg');
          picker.result.complete(file.path);
          final IconButton button = tester.widget<IconButton>(
            find.byWidgetPredicate(
              (Widget widget) =>
                  widget is IconButton && widget.tooltip == 'Download image',
            ),
          );
          await (button.onPressed! as Future<void> Function())();
          expect(picker.suggestedName, 'diagram.svg');
          expect(await file.readAsBytes(), utf8.encode(_svgMarkup));
        } finally {
          await directory.delete(recursive: true);
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('Image saved'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  testWidgets('malformed SVG falls back cleanly in timeline and viewer', (
    WidgetTester tester,
  ) async {
    final Uint8List brokenBytes = Uint8List.fromList(utf8.encode('<svg><broken'));
    final Attachment broken = Attachment(
      id: 'broken-svg',
      name: 'broken.svg',
      mimeType: 'image/svg+xml',
      size: brokenBytes.length,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AttachmentView(
            attachment: broken,
            loader: (String id) async => AttachmentData(
              id: id,
              name: broken.name,
              mimeType: broken.mimeType,
              size: broken.size,
              data: base64Encode(brokenBytes),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('broken.svg'), findsOneWidget);
    expect(find.byIcon(Icons.insert_drive_file_outlined), findsOneWidget);

    await tester.tap(find.text('broken.svg'));
    await tester.pumpAndSettle();
    expect(find.text('Unable to preview image'), findsOneWidget);
    expect(find.byTooltip('Download image'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('composer renders pending SVG attachment thumbnail', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: Composer(
            status: SessionStatus.idle,
            onSend: (_, _) async {},
            onStop: () async {},
            sharedAttachments: <OutgoingAttachment>[
              OutgoingAttachment(
                name: 'icon.svg',
                mimeType: 'image/svg+xml',
                data: _svgBase64,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SvgPicture), findsOneWidget);
    expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('markdown renders data:image/svg+xml in body and blockquotes', (
    WidgetTester tester,
  ) async {
    final String dataUri = 'data:image/svg+xml;base64,$_svgBase64';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildSpeedDialTheme(),
        home: Scaffold(
          body: AgentMessageView(
            text:
                'Here is an icon:\n\n![Logo]($dataUri)\n\n> ![Quoted]($dataUri)',
            streaming: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SvgPicture), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });
}
