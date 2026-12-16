// Pictures a Claude task's messages carry. The transcript only refers to them
// (a path on the computer, or a URL), so the phone reads the bytes through the
// bridge and draws the image — never the path as text. Tapping one opens the
// same full-screen viewer the chat's own pictures use (pinch, pan, save,
// share); long-press opens save/share directly.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../media/gallery.dart' show imageProviderBytes;
import '../../remote/claude/claude_remote_client.dart';
import '../../state/artifact_files.dart' show ArtifactError;
import '../chat/render/markdown_image.dart' show LoadedImage, RasterImage, WorkspaceImageReader;
import '../chat/widgets/attachments.dart' show openAttachmentGallery;
import '../chat/widgets/image_actions.dart' show showImageActions;
import '../chat/widgets/image_gallery.dart' show ViewerImage;
import '../common/pressable.dart';
import '../theme/theme.dart';

/// Bytes already read this run, by (computer, session, path): a message list
/// rebuilds often and a picture does not change.
final _cache = <String, Future<Uint8List?>>{};

Future<Uint8List?> claudeImageBytes(ClaudeRemoteClient client, String sessionId, String path) {
  final key = '${client.hostInfo['id'] ?? ''}|$sessionId|$path';
  return _cache.putIfAbsent(key, () => client.media(sessionId, path));
}

/// Reads a picture a Claude transcript's Markdown refers to (a workspace file
/// on the computer) through the bridge, so replies render their images without
/// a DSH connection.
class ClaudeRemoteImageReader implements WorkspaceImageReader {
  const ClaudeRemoteImageReader(this.client, this.sessionId);

  final ClaudeRemoteClient client;
  final String sessionId;

  @override
  Future<LoadedImage> read(String sessionId, String path) async {
    final bytes = await client.media(this.sessionId, path);
    if (bytes == null || bytes.isEmpty) throw const ArtifactError('workspace-file/not-found');
    return RasterImage(MemoryImage(bytes));
  }
}

/// The images of one message, right-aligned above its bubble like the chat's
/// own sent pictures: one large at its own aspect, several as a grid. A tap
/// opens them full screen.
class ClaudeMessageImages extends StatelessWidget {
  const ClaudeMessageImages({
    super.key,
    required this.client,
    required this.sessionId,
    required this.images,
  });

  final ClaudeRemoteClient client;
  final String sessionId;
  final List<ClaudeRemoteImage> images;

  @override
  Widget build(BuildContext context) {
    if (images.isEmpty) return const SizedBox.shrink();
    final single = images.length == 1;
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: 4,
      runSpacing: 4,
      children: [
        for (var i = 0; i < images.length; i++)
          _ClaudeImage(
            client: client,
            sessionId: sessionId,
            image: images[i],
            size: single ? null : const Size.square(88),
            heroTag: ('claude-image', sessionId, images[i].path, images[i].url),
            gallery: images,
            index: i,
          ),
      ],
    );
  }
}

const _singleMax = 208.0;

class _ClaudeImage extends StatefulWidget {
  const _ClaudeImage({
    required this.client,
    required this.sessionId,
    required this.image,
    required this.heroTag,
    required this.gallery,
    required this.index,
    this.size,
  });

  final ClaudeRemoteClient client;
  final String sessionId;
  final ClaudeRemoteImage image;
  final Object heroTag;
  final List<ClaudeRemoteImage> gallery;
  final int index;
  final Size? size;

  @override
  State<_ClaudeImage> createState() => _ClaudeImageState();
}

class _ClaudeImageState extends State<_ClaudeImage> {
  late Future<Uint8List?> _bytes = _load();

  Future<Uint8List?> _load() {
    final image = widget.image;
    if (image.path.isEmpty) return Future.value(null);
    return claudeImageBytes(widget.client, widget.sessionId, image.path);
  }

  @override
  void didUpdateWidget(_ClaudeImage old) {
    super.didUpdateWidget(old);
    if (old.image.path != widget.image.path || old.sessionId != widget.sessionId) _bytes = _load();
  }

  /// The full-resolution picture for the viewer: the bytes read through the
  /// bridge, or the URL the transcript already pointed at.
  Future<ImageProvider> _full() async {
    final image = widget.image;
    if (image.path.isEmpty && image.url.isNotEmpty) return NetworkImage(image.url);
    final bytes = await claudeImageBytes(widget.client, widget.sessionId, image.path);
    if (bytes == null || bytes.isEmpty) throw StateError('image-missing');
    return MemoryImage(bytes);
  }

  void _open() {
    final images = [
      for (var i = 0; i < widget.gallery.length; i++)
        ViewerImage.lazy(
          name: _name(widget.gallery[i]),
          load: () async {
            final image = widget.gallery[i];
            if (image.path.isEmpty && image.url.isNotEmpty) return NetworkImage(image.url);
            final bytes = await claudeImageBytes(widget.client, widget.sessionId, image.path);
            if (bytes == null || bytes.isEmpty) throw StateError('image-missing');
            return MemoryImage(bytes);
          },
          heroTag: i == widget.index ? widget.heroTag : null,
        ),
    ];
    unawaited(openAttachmentGallery(context, images, initialPage: widget.index));
  }

  static String _name(ClaudeRemoteImage image) {
    final path = image.path;
    if (path.isEmpty) return '';
    final name = path.split(RegExp(r'[\\/]')).last;
    return name;
  }

  Future<void> _menu() async {
    final ImageProvider image;
    try {
      image = await _full();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    await showImageActions(
      context,
      image: image,
      load: () => imageProviderBytes(image),
      name: _name(widget.image).isEmpty ? null : _name(widget.image),
    );
  }

  @override
  Widget build(BuildContext context) {
    final placeholder = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.06);
    final size = widget.size;
    Widget box(Widget child) => size == null
        ? ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: _singleMax, maxHeight: _singleMax, minWidth: 48, minHeight: 48),
            child: child,
          )
        : SizedBox.fromSize(size: size, child: child);
    final radius = BorderRadius.circular(AppShape.md);
    Widget tappable(Widget picture) => Semantics(
      image: true,
      label: '图片',
      child: Pressable(
        behavior: HitTestBehavior.translucent,
        child: GestureDetector(
          onTap: _open,
          onLongPress: () => unawaited(_menu()),
          child: ClipRRect(borderRadius: radius, child: box(picture)),
        ),
      ),
    );
    if (widget.image.path.isEmpty && widget.image.url.isNotEmpty) {
      return Hero(
        tag: widget.heroTag,
        child: tappable(Image.network(widget.image.url, fit: size == null ? BoxFit.contain : BoxFit.cover)),
      );
    }
    return FutureBuilder<Uint8List?>(
      future: _bytes,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null || bytes.isEmpty) {
          return ClipRRect(
            borderRadius: radius,
            child: box(
              ColoredBox(
                color: placeholder,
                child: const Center(child: Icon(Icons.image_outlined, size: 22)),
              ),
            ),
          );
        }
        final image = MemoryImage(bytes);
        return Hero(
          tag: widget.heroTag,
          child: tappable(
            Image(image: image, fit: size == null ? BoxFit.contain : BoxFit.cover, gaplessPlayback: true),
          ),
        );
      },
    );
  }
}
