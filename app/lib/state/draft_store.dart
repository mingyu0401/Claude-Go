import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../clipboard/binary_text.dart';
import 'attachments.dart';

/// Where persisted draft attachments live; tests override it.
final draftAttachmentDirectoryProvider = Provider<Future<Directory> Function()>((ref) => getApplicationSupportDirectory);

/// What is in the composer of one conversation and not sent yet.
class ChatDraft {
  const ChatDraft({this.text = '', this.attachments = const [], required this.updatedAt});

  final String text;
  final List<DraftAttachment> attachments;
  final DateTime updatedAt;
}

class DraftState {
  const DraftState({this.drafts = const {}, this.loaded = false});

  /// By session id; `new` is the new-chat screen.
  final Map<String, ChatDraft> drafts;

  /// The saved drafts are in (they arrive a moment after launch).
  final bool loaded;
}

/// Composer drafts per conversation: text, pictures and files of the latest
/// 30 survive leaving the app; attachments are written next to preferences and
/// restored when the app starts again.
class DraftStore extends Notifier<DraftState> {
  static const preferenceKey = 'chat_drafts_v1';
  static const limit = 30;

  Timer? _write;
  final _forgotten = <String>{};
  Future<void>? _restored;
  // Null once preferences were read; until then, keep even cleared edits.
  Set<String>? _editedBeforeRestore = {};
  AppLifecycleListener? _lifecycle;
  // Attachments already written (or restored) per draft key, and the write
  // queue so overlapping flushes do not race over the same files.
  final _onDisk = <String, List<DraftAttachment>>{};
  Future<void>? _flushing;

  @override
  DraftState build() {
    ref.onDispose(() {
      _write?.cancel();
      _lifecycle?.dispose();
    });
    try {
      _lifecycle = AppLifecycleListener(
        onPause: () => unawaited(flush()),
        onDetach: () => unawaited(flush()),
      );
    } catch (_) {
      // No widgets binding (plain container tests): the debounce still writes.
    }
    _restored = _restore();
    return const DraftState();
  }

  static String _slotId(String key) => base64Url.encode(utf8.encode(key)).replaceAll('=', '');

  Future<Directory?> _attachmentsRoot() async {
    try {
      if (!ref.mounted) return null;
      final base = await ref.read(draftAttachmentDirectoryProvider)();
      final dir = Directory('${base.path}${Platform.pathSeparator}draft_attachments');
      await dir.create(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }

  Future<void> _restore() async {
    final restored = <String, ChatDraft>{};
    final restoredFiles = <String, List<DraftAttachment>>{};
    var readable = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      readable = true;
      final raw = prefs.getString(preferenceKey);
      if (raw != null) {
        final parsed = (jsonDecode(raw) as Map).entries.toList();
        final needsFiles = parsed.any((entry) {
          final files = entry.value is Map ? entry.value['a'] : null;
          return files is List && files.isNotEmpty;
        });
        final root = needsFiles ? await _attachmentsRoot() : null;
        for (final MapEntry(:key, :value) in parsed) {
          // A picture pasted as its bytes (#1684) is no one's draft, and put
          // back in the composer it costs the launch: keep what was typed.
          final id = key as String;
          var text = value['t'] as String? ?? '';
          if (looksLikeBytes(text)) text = typedBeforeBytes(text);
          final attachments = <DraftAttachment>[];
          final files = value['a'];
          if (root != null && files is List) {
            final slot = value['d'] is String ? value['d'] as String : _slotId(id);
            for (final file in files) {
              if (file is! Map) continue;
              final name = file['n'];
              final stored = file['p'];
              if (name is! String || stored is! String) continue;
              try {
                final bytes = await File('${root.path}${Platform.pathSeparator}$slot${Platform.pathSeparator}$stored').readAsBytes();
                if (bytes.isEmpty) continue;
                final media = file['m'];
                attachments.add(DraftAttachment(name: name, bytes: bytes, mediaType: media is String ? media : null));
              } catch (_) {
                // A file gone from disk leaves the rest of the draft intact.
              }
            }
          }
          if (text.isEmpty && attachments.isEmpty) continue;
          restored[id] = ChatDraft(
            text: text,
            attachments: List.unmodifiable(attachments),
            updatedAt: DateTime.fromMillisecondsSinceEpoch(value['at'] as int),
          );
          if (attachments.isNotEmpty) restoredFiles[id] = List.of(attachments);
        }
      }
    } catch (_) {
      // No preferences backend (tests) or an unreadable value: start empty.
    }
    if (!ref.mounted) return;
    if (readable) {
      _editedBeforeRestore?.forEach(restored.remove);
      _editedBeforeRestore = null;
    } else {
      _restored = null;
    }
    // Anything typed before the load finished wins.
    final drafts = _latest({...restored, ...state.drafts}..removeWhere((key, _) => _forgotten.contains(key)));
    for (final MapEntry(:key, :value) in restoredFiles.entries) {
      if (listEquals(drafts[key]?.attachments, value)) _onDisk[key] = value;
    }
    state = DraftState(drafts: drafts, loaded: true);
  }

  Map<String, ChatDraft> _latest(Map<String, ChatDraft> drafts) {
    final entries = drafts.entries.toList()..sort((a, b) => b.value.updatedAt.compareTo(a.value.updatedAt));
    return Map.unmodifiable(Map.fromEntries(entries.take(limit)));
  }

  /// Empty text and no attachments drops the slot.
  void save(String key, String text, List<DraftAttachment> attachments) {
    if (_forgotten.contains(key)) return;
    final current = state.drafts[key];
    if ((current?.text ?? '') == text && listEquals(current?.attachments ?? const [], attachments)) {
      return;
    }
    _editedBeforeRestore?.add(key);
    final next = {...state.drafts};
    if (text.isEmpty && attachments.isEmpty) {
      next.remove(key);
    } else {
      next[key] = ChatDraft(text: text, attachments: List.unmodifiable(attachments), updatedAt: DateTime.now());
    }
    state = DraftState(drafts: _latest(next), loaded: state.loaded);
    _write?.cancel();
    _write = Timer(const Duration(milliseconds: 400), () => unawaited(flush()));
  }

  void clear(String key) => save(key, '', const []);

  /// A deleted session cannot regain a draft through a late preferences load
  /// or the outgoing chat screen's save-on-selection/dispose callback.
  void forget(String key) {
    _forgotten.add(key);
    state = DraftState(drafts: Map.unmodifiable({...state.drafts}..remove(key)), loaded: state.loaded);
    _write?.cancel();
    _write = Timer(const Duration(milliseconds: 400), () => unawaited(flush()));
  }

  Future<void> _deleteSlot(Directory? root, String slot) async {
    if (root == null) return;
    try {
      final dir = Directory('${root.path}${Platform.pathSeparator}$slot');
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// Writes the drafts now (also done 400 ms after the last change).
  Future<void> flush() async {
    _write?.cancel();
    _write = null;
    final previous = _flushing;
    final done = Completer<void>();
    _flushing = done.future;
    try {
      if (previous != null) await previous;
      await _flushNow();
    } finally {
      if (!done.isCompleted) done.complete();
    }
  }

  Future<void> _flushNow() async {
    // Writing before the saved drafts are in would drop them.
    await _restored;
    if (_restored == null) {
      if (!ref.mounted) return;
      state = DraftState(drafts: state.drafts, loaded: false);
      _restored = _restore();
    }
    await _restored;
    if (!ref.mounted || _editedBeforeRestore != null) return;
    final needsDisk = _onDisk.isNotEmpty || state.drafts.values.any((draft) => draft.attachments.isNotEmpty);
    final root = needsDisk ? await _attachmentsRoot() : null;
    final active = <String>{};
    final manifest = <String, dynamic>{};
    for (final MapEntry(:key, :value) in state.drafts.entries) {
      if (value.text.isEmpty && value.attachments.isEmpty) continue;
      final slot = _slotId(key);
      var files = const <Map<String, String>>[];
      if (value.attachments.isNotEmpty) {
        active.add(slot);
        final written = _onDisk[key];
        if (root != null && (written == null || !listEquals(written, value.attachments))) {
          try {
            final dir = Directory('${root.path}${Platform.pathSeparator}$slot');
            await dir.create(recursive: true);
            final keep = <String>{};
            final list = <Map<String, String>>[];
            for (var i = 0; i < value.attachments.length; i++) {
              final attachment = value.attachments[i];
              final file = '$i.bin';
              keep.add(file);
              await File('${dir.path}${Platform.pathSeparator}$file').writeAsBytes(attachment.bytes, flush: true);
              list.add({
                'n': attachment.name,
                if (attachment.mediaType != null) 'm': attachment.mediaType!,
                'p': file,
              });
            }
            await for (final entry in dir.list()) {
              if (entry is File && !keep.contains(entry.uri.pathSegments.last)) {
                try {
                  await entry.delete();
                } catch (_) {}
              }
            }
            _onDisk[key] = List.of(value.attachments);
            files = list;
          } catch (_) {
            // Disk full or unwritable: the text still survives.
            _onDisk.remove(key);
            files = const [];
          }
        } else if (value.attachments.isNotEmpty) {
          files = [
            for (var i = 0; i < value.attachments.length; i++)
              {
                'n': value.attachments[i].name,
                if (value.attachments[i].mediaType != null) 'm': value.attachments[i].mediaType!,
                'p': '$i.bin',
              },
          ];
        }
      } else {
        _onDisk.remove(key);
        await _deleteSlot(root, slot);
      }
      manifest[key] = {
        't': value.text,
        'at': value.updatedAt.millisecondsSinceEpoch,
        if (files.isNotEmpty) 'd': slot,
        if (files.isNotEmpty) 'a': files,
      };
    }
    // Drafts dropped by clearing, deleting or the 30-draft cap release their files.
    for (final key in [..._onDisk.keys]) {
      if (manifest.containsKey(key)) continue;
      _onDisk.remove(key);
      await _deleteSlot(root, _slotId(key));
    }
    final json = jsonEncode(manifest);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(preferenceKey, json);
    } catch (_) {}
  }
}

final draftStoreProvider = NotifierProvider<DraftStore, DraftState>(DraftStore.new);
