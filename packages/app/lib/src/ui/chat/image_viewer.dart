import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../files/downloaded_file_saver.dart';

/// Builds a Markdown `![alt](uri)` image widget, rendering SVG URLs and
/// `data:image/svg+xml` URIs through `flutter_svg` and raster images through
/// Flutter's [Image] codecs.
Widget buildMarkdownImage(Uri uri, String? title, String? alt) {
  final String? label = alt ?? title;
  Widget emptyError(BuildContext context, Object error, StackTrace? stack) =>
      const SizedBox.shrink();

  if (uri.scheme == 'data') {
    final UriData? data = uri.data;
    if (data == null) return const SizedBox.shrink();
    if (isSvgMimeType(data.mimeType)) {
      String? svg;
      try {
        svg = data.contentAsString();
      } on FormatException {
        try {
          svg = utf8.decode(data.contentAsBytes(), allowMalformed: true);
        } on FormatException {
          return const SizedBox.shrink();
        }
      }
      final String markup = svg;
      return Builder(
        builder: (BuildContext context) => ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 480),
          child: SvgPicture.string(
            markup,
            fit: BoxFit.contain,
            semanticsLabel: label,
            theme: SvgTheme(
              currentColor: Theme.of(context).colorScheme.onSurface,
            ),
            errorBuilder: emptyError,
          ),
        ),
      );
    }
    if (isImageMimeType(data.mimeType)) {
      final Uint8List bytes;
      try {
        bytes = data.contentAsBytes();
      } on FormatException {
        return const SizedBox.shrink();
      }
      return Image.memory(
        bytes,
        semanticLabel: label,
        gaplessPlayback: true,
        errorBuilder: emptyError,
      );
    }
    if (data.mimeType.toLowerCase().startsWith('text/')) {
      try {
        return Text(data.contentAsString());
      } on FormatException {
        return const SizedBox.shrink();
      }
    }
    return const SizedBox.shrink();
  }

  if (uri.scheme == 'http' || uri.scheme == 'https') {
    if (uri.path.toLowerCase().endsWith('.svg')) {
      return Builder(
        builder: (BuildContext context) => ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 480),
          child: SvgPicture.network(
            uri.toString(),
            fit: BoxFit.contain,
            semanticsLabel: label,
            theme: SvgTheme(
              currentColor: Theme.of(context).colorScheme.onSurface,
            ),
            errorBuilder: emptyError,
          ),
        ),
      );
    }
    return Image.network(
      uri.toString(),
      semanticLabel: label,
      errorBuilder: emptyError,
    );
  }

  if (uri.scheme == 'resource') {
    if (uri.path.toLowerCase().endsWith('.svg')) {
      return Builder(
        builder: (BuildContext context) => ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 480),
          child: SvgPicture.asset(
            uri.path,
            fit: BoxFit.contain,
            semanticsLabel: label,
            theme: SvgTheme(
              currentColor: Theme.of(context).colorScheme.onSurface,
            ),
            errorBuilder: emptyError,
          ),
        ),
      );
    }
    return Image.asset(
      uri.path,
      semanticLabel: label,
      errorBuilder: emptyError,
    );
  }

  return const SizedBox.shrink();
}

/// Renders decoded raster or SVG image bytes.
///
/// Callers should retain a stable [Uint8List] reference across rebuilds so
/// Flutter's image cache and `flutter_svg`'s `SvgBytesLoader` cache stay warm.
class RenderedImage extends StatelessWidget {
  const RenderedImage({
    super.key,
    required this.bytes,
    required this.mimeType,
    this.width,
    this.height,
    this.fit = BoxFit.contain,
    this.semanticsLabel,
    this.errorBuilder,
    this.svgImageBuilder,
  });

  final Uint8List bytes;
  final String mimeType;
  final double? width;
  final double? height;
  final BoxFit fit;
  final String? semanticsLabel;
  final ImageErrorWidgetBuilder? errorBuilder;
  final SvgImageWidgetBuilder? svgImageBuilder;

  @override
  Widget build(BuildContext context) {
    if (isSvgMimeType(mimeType)) {
      return SvgPicture.memory(
        bytes,
        width: width,
        height: height,
        fit: fit,
        semanticsLabel: semanticsLabel,
        theme: SvgTheme(currentColor: Theme.of(context).colorScheme.onSurface),
        imageBuilder: svgImageBuilder,
        errorBuilder: errorBuilder == null
            ? null
            : (BuildContext context, Object error, StackTrace stackTrace) =>
                  errorBuilder!(context, error, stackTrace),
      );
    }
    return Image.memory(
      bytes,
      width: width,
      height: height,
      fit: fit,
      gaplessPlayback: true,
      semanticLabel: semanticsLabel,
      errorBuilder: errorBuilder,
    );
  }
}

/// All attachment sources use the same viewer and save the original image.
Future<void> showImageViewer(
  BuildContext context,
  Uint8List bytes,
  String name, {
  required String mimeType,
}) => showDialog<void>(
  context: context,
  builder: (BuildContext context) => Dialog.fullscreen(
    child: _ImageViewer(
      bytes: bytes,
      name: imageDownloadName(name, mimeType),
      mimeType: mimeType,
    ),
  ),
);

/// Keep image filenames intact; display labels need a suffix before saving.
String imageDownloadName(String name, String mimeType) {
  final String basename = name.split(RegExp(r'[/\\]')).last.trim();
  if (isImageMimeType(mimeTypeForFileName(basename))) return basename;
  final String type = mimeType.split(';').first.trim().toLowerCase();
  final String? extension = switch (type) {
    'image/png' => 'png',
    'image/jpeg' || 'image/jpg' => 'jpg',
    'image/gif' => 'gif',
    'image/webp' => 'webp',
    'image/bmp' => 'bmp',
    'image/x-icon' || 'image/vnd.microsoft.icon' => 'ico',
    'image/svg+xml' => 'svg',
    'image/tiff' => 'tiff',
    'image/avif' => 'avif',
    'image/heic' => 'heic',
    'image/heif' => 'heif',
    _ => null,
  };
  if (extension == null || basename.toLowerCase().endsWith('.$extension')) {
    return basename;
  }
  final String stem = basename.replaceFirst(RegExp(r'\.+$'), '');
  return '${stem.isEmpty ? 'image' : stem}.$extension';
}

class _ImageViewer extends StatefulWidget {
  const _ImageViewer({
    required this.bytes,
    required this.name,
    required this.mimeType,
  });

  final Uint8List bytes;
  final String name;
  final String mimeType;

  @override
  State<_ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<_ImageViewer> {
  bool _saving = false;
  String? _notice;
  bool _failed = false;
  bool _saved = false;

  Future<void> _download() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _notice = 'Saving image…';
      _failed = false;
      _saved = false;
    });
    try {
      final DownloadedFileResult result = await saveDownloadedStream(
        widget.name,
        Stream<Uint8List>.value(widget.bytes),
      );
      if (!mounted) return;
      if (result.status == DownloadedFileStatus.unsupported) {
        throw UnsupportedError(
          'Saving images is not supported on this platform',
        );
      }
      setState(() {
        _saved = result.status == DownloadedFileStatus.saved;
        _notice = switch (result.status) {
          DownloadedFileStatus.saved => 'Image saved',
          DownloadedFileStatus.browserDownload =>
            'Sent to browser · Check your downloads',
          DownloadedFileStatus.cancelled => 'Download cancelled',
          DownloadedFileStatus.unsupported => null,
        };
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _notice = 'Download failed: $error';
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _buildPreviewError(
    BuildContext context,
    Object error,
    StackTrace? stackTrace,
  ) {
    final ThemeData theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.broken_image_outlined,
              size: 40,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            Text('Unable to preview image', style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              'Use Download to save the original file.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool svg = isSvgMimeType(widget.mimeType);
    final Widget preview = RenderedImage(
      bytes: widget.bytes,
      mimeType: widget.mimeType,
      fit: BoxFit.contain,
      semanticsLabel: widget.name,
      errorBuilder: _buildPreviewError,
    );
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          IconButton(
            tooltip: _saving ? 'Saving image…' : 'Download image',
            onPressed: _saving ? null : _download,
            icon: const Icon(Icons.download_outlined),
          ),
          IconButton(
            tooltip: 'Close',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Expanded(
              child: InteractiveViewer(
                maxScale: 10,
                child: svg
                    ? Padding(
                        padding: const EdgeInsets.all(16),
                        child: SizedBox.expand(child: preview),
                      )
                    : Center(child: preview),
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: AnimatedSwitcher(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 150),
                child: _notice == null
                    ? const SizedBox.shrink()
                    : Padding(
                        key: ValueKey<String>(_notice!),
                        padding: const EdgeInsets.all(12),
                        child: Semantics(
                          liveRegion: true,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: <Widget>[
                              Icon(
                                _failed
                                    ? Icons.error_outline
                                    : _saving
                                    ? Icons.save_alt
                                    : _saved
                                    ? Icons.check
                                    : Icons.info_outline,
                                size: 18,
                                color: _failed
                                    ? theme.colorScheme.error
                                    : _saved
                                    ? theme.colorScheme.primary
                                    : null,
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  _notice!,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: _failed
                                        ? theme.colorScheme.error
                                        : null,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
