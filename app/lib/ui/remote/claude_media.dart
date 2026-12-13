// Pictures a Claude task's messages carry. The transcript only refers to them
// (a path on the computer, or a URL), so the phone reads the bytes through the
// bridge and draws the image — never the path as text.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../remote/claude/claude_remote_client.dart';
import '../common/pressable.dart';
import '../theme/theme.dart';

/// Bytes already read this run, by (computer, session, path): a message list
/// rebuilds often and a picture does not change.
final _cache = <String, Future<Uint8List?>>{};

Future<Uint8List?> claudeImageBytes(ClaudeRemoteClient client, String sessionId, String path) {
  final key = '${client.hostInfo['id'] ?? ''}|$sessionId|$path';
  return _cache.putIfAbsent(key, () => client.media(sessionId, path));
}

/// The images of one message, right-aligned above its bubble like the chat's
/// own sent pictures: one large at its own aspect, several as a grid.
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
        for (final image in images)
          _ClaudeImage(
            client: client,
            sessionId: sessionId,
            image: image,
            size: single ? null : const Size.square(88),
          ),
      ],
    );
  }
}

const _singleMax = 208.0;

class _ClaudeImage extends StatefulWidget {
  const _ClaudeImage({required this.client, required this.sessionId, required this.image, this.size});

  final ClaudeRemoteClient client;
  final String sessionId;
  final ClaudeRemoteImage image;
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
    if (widget.image.path.isEmpty && widget.image.url.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(AppShape.md),
        child: box(Image.network(widget.image.url, fit: size == null ? BoxFit.contain : BoxFit.cover)),
      );
    }
    return FutureBuilder<Uint8List?>(
      future: _bytes,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null || bytes.isEmpty) {
          return ClipRRect(
            borderRadius: BorderRadius.circular(AppShape.md),
            child: box(
              ColoredBox(
                color: placeholder,
                child: const Center(child: Icon(Icons.image_outlined, size: 22)),
              ),
            ),
          );
        }
        final image = MemoryImage(bytes);
        return Semantics(
          image: true,
          label: '图片',
          child: Pressable(
            behavior: HitTestBehavior.translucent,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppShape.md),
              child: box(Image(image: image, fit: size == null ? BoxFit.contain : BoxFit.cover, gaplessPlayback: true)),
            ),
          ),
        );
      },
    );
  }
}
