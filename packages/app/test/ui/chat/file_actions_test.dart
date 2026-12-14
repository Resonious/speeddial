import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speeddial_app/src/api/fake_daemon.dart';
import 'package:speeddial_app/src/files/downloaded_file_saver.dart';
import 'package:speeddial_app/src/scope.dart';
import 'package:speeddial_app/src/state/file_transfer_store.dart';
import 'package:speeddial_app/src/theme.dart';
import 'package:speeddial_app/src/ui/chat/html_viewer.dart';
import 'package:speeddial_app/src/ui/chat/timeline.dart';
import 'package:speeddial_app/src/ui/shell.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

class _SavePicker extends FilePicker {
  String? destination;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async => destination;
}

class _DownloadFake extends FakeDaemonClient {
  final Completer<FileDownloadChunk> download = Completer<FileDownloadChunk>();
  int downloads = 0;

  @override
  Future<FileDownloadChunk> downloadFileChunk(
    String sessionId,
    String path, {
    required int offset,
    String? revision,
  }) {
    downloads++;
    return download.future;
  }

  void complete({
    String name = 'archive.zip',
    int size = 3,
    String data = 'AAf/',
  }) => download.complete(
    FileDownloadChunk(
      name: name,
      size: size,
      data: data,
      offset: 0,
      revision: '1',
    ),
  );
}

void main() {
  Future<(AppData, _DownloadFake)> pumpApp(
    WidgetTester tester, {
    bool narrow = false,
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final _DownloadFake fake = _DownloadFake();
    final AppData data = AppData()..registerClient('fake', fake);
    addTearDown(data.dispose);
    await data.sessions.refresh('fake');
    final Session session = (await fake.listSessions()).first;
    data.selection
      ..selectedDaemonId = 'fake'
      ..selectedProjectId = session.projectId
      ..selectedSessionId = session.id;
    tester.view.physicalSize = narrow
        ? const Size(390, 844)
        : const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        data: data,
        child: MaterialApp(
          theme: buildSpeedDialTheme(),
          home: const SpeedDialShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (data, fake);
  }

  Future<void> openFile(WidgetTester tester, [String path = 'archive.zip']) =>
      tester.widget<Timeline>(find.byType(Timeline)).openLocalFile!(path);

  for (final String outcome in <String>['saved', 'cancelled', 'failed']) {
    testWidgets(
      'download keeps a dismissible $outcome receipt across sessions',
      (tester) async {
        const MethodChannel channel = MethodChannel('sh.speeddial/downloads');
        int saves = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'getCacheDirectory') {
                return Directory.systemTemp.path;
              }
              saves++;
              expect(
                await File((call.arguments as Map)['path'] as String)
                    .readAsBytes(),
                <int>[0, 7, 255],
              );
              return outcome == 'saved';
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );
        final (AppData data, _DownloadFake fake) = await pumpApp(tester);
        late Future<void> pending;
        await tester.runAsync(() async {
          pending = openFile(tester);
        });
        await tester.pumpAndSettle();
        expect(find.text('Download'), findsOneWidget);
        expect(find.text('Float'), findsOneWidget);
        expect(fake.downloads, 0);
        await tester.runAsync(() => tester.tap(find.text('Download')));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Preparing download…'), findsOneWidget);
        expect(fake.downloads, 1);
        await openFile(tester);
        expect(fake.downloads, 1);
        await tester.runAsync(() async {
          if (outcome == 'failed') {
            fake.download.completeError(
              const DaemonError(-32602, 'File missing'),
            );
          } else {
            fake.complete();
          }
          await pending;
        });
        await tester.pumpAndSettle();
        final String title = switch (outcome) {
          'saved' => 'Download complete',
          'cancelled' => 'Download cancelled',
          _ => 'Download failed',
        };
        expect(saves, outcome == 'failed' ? 0 : 1);
        expect(find.text(title), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        if (outcome == 'saved') {
          expect(
            find.textContaining('Saved to your chosen location'),
            findsOneWidget,
          );
        }
        if (outcome == 'failed') {
          expect(find.text('File missing'), findsOneWidget);
        }
        data.selection.selectedSessionId = null;
        await tester.pump(const Duration(minutes: 2));
        expect(find.text(title), findsOneWidget);
        await tester.tap(find.text('Dismiss'));
        await tester.pumpAndSettle();
        expect(find.text(title), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgets('closing the action dialog does not transfer a file', (
    tester,
  ) async {
    final (_, _DownloadFake fake) = await pumpApp(tester);
    late Future<void> pending;
    await tester.runAsync(() async {
      pending = openFile(tester);
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Cancel')));
    await tester.runAsync(() => pending);
    await tester.pumpAndSettle();
    expect(fake.downloads, 0);
  });

  testWidgets('cancel during transfer leaves no floating file', (tester) async {
    final (AppData data, _DownloadFake fake) = await pumpApp(tester);
    late Future<void> pending;
    await tester.runAsync(() async {
      pending = openFile(tester);
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Float')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() => tester.tap(find.text('Cancel')));
    fake.complete();
    await tester.runAsync(() => pending);
    await tester.pumpAndSettle();
    expect(data.shares.pending, isNull);
    expect(find.text('Float cancelled'), findsOneWidget);
  });

  for (final bool narrow in <bool>[false, true]) {
    testWidgets(
      'float attaches to another session (${narrow ? 'mobile' : 'desktop'})',
      (tester) async {
        final (AppData data, _DownloadFake fake) = await pumpApp(
          tester,
          narrow: narrow,
        );
        final String source = data.selection.selectedSessionId!;
        final Session target = await data.sessions.create(
          'fake',
          projectId: data.selection.selectedProjectId!,
          providerId: 'codex',
        );
        late Future<void> pending;
        await tester.runAsync(() async {
          pending = openFile(tester);
        });
        await tester.pumpAndSettle();
        await tester.runAsync(() => tester.tap(find.text('Float')));
        await tester.pump(const Duration(milliseconds: 300));
        // Switching sessions while downloading must not cancel the float.
        data.selection.selectedSessionId = target.id;
        await tester.pump(const Duration(milliseconds: 300));
        fake.complete();
        await tester.runAsync(() => pending);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('attach-shared-file')), findsOneWidget);
        expect(base64Decode(data.shares.pending!.data!), <int>[0, 7, 255]);
        expect(
          data.shares.pending!.mimeType,
          mimeTypeForFileName('archive.zip'),
        );
        expect(data.shares.stagedFor('fake', source), isEmpty);
        await tester.tap(find.byKey(const Key('attach-shared-file')));
        await tester.pumpAndSettle();
        expect(data.shares.pending, isNull);
        expect(
          data.shares.stagedFor('fake', target.id).single.name,
          'archive.zip',
        );
        expect(find.text('archive.zip'), findsOneWidget);
      },
    );
  }

  testWidgets('oversize floats fail with an actionable explanation', (
    tester,
  ) async {
    final (AppData data, _DownloadFake fake) = await pumpApp(
      tester,
      narrow: true,
    );
    late Future<void> pending;
    await tester.runAsync(() async {
      pending = openFile(tester);
    });
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Float')));
    await tester.pump(const Duration(milliseconds: 300));
    fake.complete(size: kMaxAttachmentBytes + 1);
    await tester.runAsync(() => pending);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Choose Download to save this file.'),
      findsOneWidget,
    );
    expect(data.shares.pending, isNull);
    expect(fake.downloads, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('float cannot replace an existing shared file', (tester) async {
    final (AppData data, _) = await pumpApp(tester);
    await data.shares.receive(<String, Object?>{
      'name': 'existing.txt',
      'data': 'AA==',
    });
    late Future<void> pending;
    await tester.runAsync(() async {
      pending = openFile(tester);
    });
    await tester.pumpAndSettle();
    final ListTile float = tester.widget<ListTile>(
      find.widgetWithText(ListTile, 'Float'),
    );
    expect(float.enabled, isFalse);
    await tester.runAsync(() => tester.tap(find.text('Cancel')));
    await tester.runAsync(() => pending);
    expect(data.shares.pending!.name, 'existing.txt');
  });

  test(
    'a new transfer does not erase an undismissed download receipt',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const MethodChannel channel = MethodChannel('sh.speeddial/downloads');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getCacheDirectory') {
              return Directory.systemTemp.path;
            }
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final AppData data = AppData();
      addTearDown(data.dispose);
      final _DownloadFake fake = _DownloadFake()..complete();
      await data.fileTransfers.start(
        fake,
        'session',
        'archive.zip',
        FileAction.download,
      );
      final FileTransferNotice first = data.fileTransfers.finished.single;
      await data.fileTransfers.start(
        fake,
        'session',
        'archive.zip',
        FileAction.download,
      );
      expect(data.fileTransfers.finished.length, 2);
      data.fileTransfers.dismiss(first);
      expect(data.fileTransfers.finished.length, 1);
      expect(data.fileTransfers.finished.single.title, 'Download complete');
    },
  );

  test('an incoming share during a float keeps its payload', () async {
    final AppData data = AppData();
    addTearDown(data.dispose);
    final _DownloadFake fake = _DownloadFake();
    final Future<void> pending = data.fileTransfers.start(
      fake,
      'session',
      'archive.zip',
      FileAction.float,
    );
    await data.shares.receive(<String, Object?>{
      'name': 'incoming.txt',
      'data': 'AA==',
    });
    final Future<void> failure = expectLater(pending, throwsStateError);
    fake.complete();
    await failure;
    expect(data.shares.pending!.name, 'incoming.txt');
    expect(data.fileTransfers.lastError, contains('Attach or dismiss'));
    expect(data.fileTransfers.finished.single.error, isTrue);
  });

  testWidgets(
    'Android download receipt opens saved non-HTML file and reports errors',
    (tester) async {
      const MethodChannel channel = MethodChannel('sh.speeddial/downloads');
      const String savedUri =
          'content://com.android.externalstorage.documents/document/primary%3ADownload%2Farchive.zip';
      final List<MethodCall> openCalls = <MethodCall>[];
      bool failOpen = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getCacheDirectory') {
              return Directory.systemTemp.path;
            }
            if (call.method == 'save') return savedUri;
            if (call.method == 'open') {
              openCalls.add(call);
              if (failOpen) {
                throw PlatformException(
                  code: 'no_app',
                  message: 'No app is available to open this file',
                );
              }
              return true;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      final (_, _DownloadFake fake) = await pumpApp(tester, narrow: true);
      late Future<void> pending;
      await tester.runAsync(() async {
        pending = openFile(tester);
      });
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('Download')));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.runAsync(() async {
        fake.complete();
        await pending;
      });
      await tester.pumpAndSettle();

      expect(find.text('Download complete'), findsOneWidget);
      expect(find.text('Open'), findsOneWidget);
      expect(find.text('Dismiss'), findsOneWidget);

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(openCalls, hasLength(1));
      expect(openCalls.single.arguments, <String, Object?>{
        'uri': savedUri,
        'mimeType': 'application/zip',
      });

      failOpen = true;
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(
        find.text('No app is available to open this file'),
        findsOneWidget,
      );
      expect(find.text('Download complete'), findsOneWidget);
      // Dismiss toast timer cleanly.
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'desktop download receipt opens saved file path',
    (tester) async {
      final Directory tempDir = Directory.systemTemp.createTempSync(
        'desktop-open-test-',
      );
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final File destination = File('${tempDir.path}/archive.zip');
      final _SavePicker picker = _SavePicker()..destination = destination.path;
      FilePicker.platform = picker;

      String? openedPath;
      String? openedName;
      debugOpenDownloadedFileOverride = ({path, uri, name}) async {
        openedPath = path;
        openedName = name;
        return true;
      };
      addTearDown(() => debugOpenDownloadedFileOverride = null);

      final (_, _DownloadFake fake) = await pumpApp(tester);
      late Future<void> pending;
      await tester.runAsync(() async {
        pending = openFile(tester);
      });
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('Download')));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.runAsync(() async {
        fake.complete();
        await pending;
      });
      await tester.pumpAndSettle();

      expect(find.text('Open'), findsOneWidget);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(openedPath, destination.path);
      expect(openedName, 'archive.zip');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'Android download receipt opens saved HTML inline in WebView and externally',
    (tester) async {
      const MethodChannel channel = MethodChannel('sh.speeddial/downloads');
      const String savedUri =
          'content://com.android.externalstorage.documents/document/primary%3ADownload%2Fexpense-review-2026.html';
      final List<MethodCall> openCalls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getCacheDirectory') {
              return Directory.systemTemp.path;
            }
            if (call.method == 'save') return savedUri;
            if (call.method == 'open') {
              openCalls.add(call);
              return true;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      String? renderedUri;
      debugHtmlWebViewBuilder =
          (
            BuildContext context, {
            String? filePath,
            String? contentUri,
            VoidCallback? onLoaded,
            void Function(String message)? onError,
          }) {
            renderedUri = contentUri;
            WidgetsBinding.instance.addPostFrameCallback((_) => onLoaded?.call());
            return const Center(child: Text('Rendered Saved HTML'));
          };
      addTearDown(() => debugHtmlWebViewBuilder = null);

      final (AppData data, _DownloadFake fake) = await pumpApp(
        tester,
        narrow: true,
      );
      await tester.runAsync(() async {
        final String html = base64Encode(utf8.encode('<h1>Expenses</h1>'));
        fake.complete(
          name: 'expense-review-2026.html',
          size: 17,
          data: html,
        );
        await data.fileTransfers.start(
          fake,
          data.selection.selectedSessionId!,
          'expense-review-2026.html',
          FileAction.download,
        );
      });
      await tester.pumpAndSettle();

      expect(find.text('Download complete'), findsOneWidget);
      expect(find.text('Open'), findsOneWidget);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(renderedUri, savedUri);
      expect(find.text('Rendered Saved HTML'), findsOneWidget);
      expect(openCalls, isEmpty);
      expect(tester.hasRunningAnimations, isFalse);

      await tester.tap(find.byTooltip('Open in another app'));
      await tester.pumpAndSettle();
      expect(openCalls, hasLength(1));
      expect(openCalls.single.arguments, <String, Object?>{
        'uri': savedUri,
        'mimeType': 'text/html',
      });

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Rendered Saved HTML'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'mobile HTML link opens inline WebView directly with Download and Float',
    (tester) async {
      const MethodChannel channel = MethodChannel('sh.speeddial/downloads');
      int saves = 0;
      late Uint8List savedBytes;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getCacheDirectory') {
              return Directory.systemTemp.path;
            }
            if (call.method == 'save') {
              savedBytes = File(
                (call.arguments as Map)['path'] as String,
              ).readAsBytesSync();
              saves++;
              return 'content://downloads/expense-review-2026.html';
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      String? renderedPath;
      debugHtmlWebViewBuilder =
          (
            BuildContext context, {
            String? filePath,
            String? contentUri,
            VoidCallback? onLoaded,
            void Function(String message)? onError,
          }) {
            renderedPath = filePath;
            WidgetsBinding.instance.addPostFrameCallback((_) => onLoaded?.call());
            return const Center(child: Text('Inline Expense Report'));
          };
      addTearDown(() => debugHtmlWebViewBuilder = null);

      final (AppData data, _DownloadFake fake) = await pumpApp(
        tester,
        narrow: true,
      );
      const String htmlDoc = '<!doctype html><h1>Expense Review 2026</h1>';
      final List<int> htmlBytes = utf8.encode(htmlDoc);
      late Future<void> pending;
      await tester.runAsync(() async {
        pending = openFile(tester, 'reports/expense-review-2026.html');
      });
      await tester.pump(const Duration(milliseconds: 100));

      // Bypasses chooseFileAction on mobile and starts streaming directly.
      expect(find.text('Preparing preview…'), findsOneWidget);
      expect(find.text('Choose where to save this file on your device.'), findsNothing);
      expect(fake.downloads, 1);

      await tester.runAsync(() async {
        fake.complete(
          name: 'expense-review-2026.html',
          size: htmlBytes.length,
          data: base64Encode(htmlBytes),
        );
      });
      for (int i = 0; i < 10 && renderedPath == null; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      await tester.pumpAndSettle();

      expect(find.text('expense-review-2026.html'), findsOneWidget);
      expect(find.text('Inline Expense Report'), findsOneWidget);
      expect(renderedPath, isNotNull);
      expect(File(renderedPath!).readAsStringSync(), htmlDoc);
      expect(tester.hasRunningAnimations, isFalse);

      // Download inside viewer reuses staged file without re-downloading.
      await tester.tap(find.byTooltip('Download'));
      for (int i = 0; i < 10 && saves == 0; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      await tester.pumpAndSettle();
      expect(saves, 1);
      expect(fake.downloads, 1);
      expect(utf8.decode(savedBytes), htmlDoc);
      expect(find.text('Saved to your chosen location'), findsOneWidget);

      // Float inside viewer stages the file and closes the viewer.
      await tester.tap(find.byTooltip('Float'));
      for (int i = 0; i < 10 && data.shares.pending == null; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      await tester.pumpAndSettle();
      await tester.runAsync(() => pending);
      expect(find.text('Inline Expense Report'), findsNothing);
      expect(data.shares.pending!.name, 'expense-review-2026.html');
      expect(data.shares.pending!.mimeType, 'text/html');
      expect(
        utf8.decode(base64Decode(data.shares.pending!.data!)),
        htmlDoc,
      );
      // Staged cache file is cleaned up after closing the viewer.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      expect(File(renderedPath!).existsSync(), isFalse);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'oversize mobile HTML shows Download fallback and skips streaming preview',
    (tester) async {
      final (_, _DownloadFake fake) = await pumpApp(tester, narrow: true);
      late Future<void> pending;
      await tester.runAsync(() async {
        pending = openFile(tester, 'huge.html');
      });
      await tester.pump(const Duration(milliseconds: 100));
      fake.complete(name: 'huge.html', size: kMaxInlineHtmlBytes + 1);
      await tester.pumpAndSettle();
      expect(find.text('Unable to preview page'), findsOneWidget);
      expect(find.textContaining('too large to preview inline'), findsOneWidget);
      expect(find.text('Download'), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.runAsync(() => pending);
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'mobile HTML preview stays still under reduced motion',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        () => tester.platformDispatcher.clearAccessibilityFeaturesTestValue(),
      );

      final (_, _DownloadFake fake) = await pumpApp(tester, narrow: true);
      late Future<void> pending;
      await tester.runAsync(() async {
        pending = openFile(tester, 'expense-review-2026.html');
      });
      await tester.pumpAndSettle();
      expect(find.text('Preparing preview…'), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);

      await tester.tap(find.text('Cancel'));
      fake.complete(name: 'expense-review-2026.html');
      await tester.runAsync(() => pending);
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'desktop HTML link still shows chooseFileAction dialog',
    (tester) async {
      await pumpApp(tester);
      late Future<void> pending;
      await tester.runAsync(() async {
        pending = openFile(tester, 'expense-review-2026.html');
      });
      await tester.pumpAndSettle();
      expect(find.text('Download'), findsOneWidget);
      expect(find.text('Float'), findsOneWidget);
      await tester.runAsync(() => tester.tap(find.text('Cancel')));
      await tester.runAsync(() => pending);
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}
