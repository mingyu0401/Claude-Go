// One turn's work, the way Claude Desktop shows it: a titled, timed summary
// row that opens into the steps it took (each tool call in the person's own
// words, from the tool's `description` or a verb + file name), and each step
// opens into what it ran and returned.

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../chat/chat_rows.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

const _claudeAccent = Color(0xFFD97757);

class ClaudeTurnProcess extends StatefulWidget {
  const ClaudeTurnProcess({super.key, required this.row});

  final TurnProcessRow row;

  @override
  State<ClaudeTurnProcess> createState() => _ClaudeTurnProcessState();
}

class _ClaudeTurnProcessState extends State<ClaudeTurnProcess> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final entries = _entries(widget.row);
    final title = _processTitle(widget.row, entries);
    final duration = widget.row.trace.duration;
    final labelStyle = theme.textTheme.bodyMedium?.copyWith(fontSize: 14, color: theme.colorScheme.onSurface);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          button: true,
          expanded: _open,
          label: duration == null ? title : '$title ${_durationText(duration)}',
          excludeSemantics: true,
          onTap: () => setState(() => _open = !_open),
          child: InkWell(
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 11, 14, 11),
              child: Row(
                children: [
                  const _ProcessDots(),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: labelStyle),
                  ),
                  if (duration != null) ...[
                    const SizedBox(width: 8),
                    Text(
                      _durationText(duration),
                      style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ],
                  const SizedBox(width: 2),
                  AnimatedRotation(
                    turns: _open ? 0.25 : 0,
                    duration: const Duration(milliseconds: 160),
                    child: Icon(AppIcons.disclosure, size: 16, color: dsh.textTertiary),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_open)
          Padding(
            padding: const EdgeInsets.only(left: 38, right: 14, bottom: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final entry in entries) _ClaudeStepRow(key: ValueKey(entry.key), entry: entry),
              ],
            ),
          ),
      ],
    );
  }
}

class _ProcessDots extends StatelessWidget {
  const _ProcessDots();

  @override
  Widget build(BuildContext context) {
    Widget dot() => Container(
      width: 5,
      height: 5,
      decoration: const BoxDecoration(color: _claudeAccent, shape: BoxShape.circle),
    );
    return SizedBox(
      width: 11,
      height: 11,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [dot(), dot()]),
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [dot(), dot()]),
        ],
      ),
    );
  }
}

class _ClaudeStepRow extends StatefulWidget {
  const _ClaudeStepRow({super.key, required this.entry});

  final _ProcessEntry entry;

  @override
  State<_ClaudeStepRow> createState() => _ClaudeStepRowState();
}

class _ClaudeStepRowState extends State<_ClaudeStepRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final entry = widget.entry;
    final failed = entry.failed;
    final titleColor = failed ? dsh.danger : theme.colorScheme.onSurfaceVariant;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          button: entry.detail.isNotEmpty,
          expanded: _open,
          label: entry.title,
          excludeSemantics: true,
          onTap: entry.detail.isEmpty ? null : () => setState(() => _open = !_open),
          child: InkWell(
            onTap: entry.detail.isEmpty ? null : () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 9),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      entry.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(fontSize: 13.5, color: titleColor),
                    ),
                  ),
                  if (entry.detail.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    AnimatedRotation(
                      turns: _open ? 0.25 : 0,
                      duration: const Duration(milliseconds: 140),
                      child: Icon(AppIcons.disclosure, size: 14, color: dsh.textTertiary),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (_open && entry.detail.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(10),
              ),
              child: SelectableText(
                entry.detail,
                style: AppType.mono(size: 12, color: theme.colorScheme.onSurfaceVariant, height: 1.4),
              ),
            ),
          ),
      ],
    );
  }
}

class _ProcessEntry {
  const _ProcessEntry({
    required this.key,
    required this.title,
    required this.detail,
    this.failed = false,
  });

  final String key;
  final String title;
  final String detail;
  final bool failed;
}

Iterable<ToolChatItem> _toolsIn(TurnProcessRow row) sync* {
  for (final child in row.rows) {
    switch (child) {
      case ToolCallRow(:final item):
        yield item;
      case ToolGroupRow(:final tools):
        yield* tools;
      default:
        break;
    }
  }
}

bool _isInternalTool(ToolChatItem item) => item.name.startsWith('mcp__ccd_');

List<_ProcessEntry> _entries(TurnProcessRow row) {
  final entries = <_ProcessEntry>[];
  for (final child in row.rows) {
    if (child is AssistantRow && child.item.text.trim().isNotEmpty) {
      final text = child.item.text.trim();
      entries.add(_ProcessEntry(
        key: child.key,
        title: text.split('\n').first,
        detail: text,
      ));
      continue;
    }
    final items = switch (child) {
      ToolCallRow(:final item) => [item],
      ToolGroupRow(:final tools) => tools,
      _ => const <ToolChatItem>[],
    };
    for (final item in items) {
      if (_isInternalTool(item)) continue;
      entries.add(_ProcessEntry(
        key: item.key,
        title: claudeStepTitle(item),
        detail: _stepDetail(item),
        failed: item.status == ToolStatus.failed,
      ));
    }
  }
  return entries;
}

String _processTitle(TurnProcessRow row, List<_ProcessEntry> entries) {
  // The last step that named itself in words (`description` on a terminal
  // call) is what the desktop puts in its header; otherwise the last step.
  String? described;
  for (final item in _toolsIn(row)) {
    if (_isInternalTool(item)) continue;
    final description = _decodeArguments(item.arguments)?['description'];
    if (description is String && description.trim().isNotEmpty) described = description.trim();
  }
  if (described != null && described.isNotEmpty) return described;
  if (entries.isNotEmpty) return entries.last.title;
  return '处理过程';
}

/// A step's title, in the words the desktop shows: the call's own description
/// when it has one, else a verb and the file / command / query it touched.
String claudeStepTitle(ToolChatItem item) {
  final args = _decodeArguments(item.arguments);
  String basename(String key) {
    final value = args?[key];
    if (value is! String || value.trim().isEmpty) return '';
    return value.trim().split(RegExp(r'[\\/]')).last;
  }

  String text(String key) {
    final value = args?[key];
    return value is String ? value.trim() : '';
  }

  switch (item.name) {
    case 'Read' || 'read' || 'read_image':
      final name = basename('file_path');
      return name.isEmpty ? '读取文件' : '读取 $name';
    case 'Write' || 'write':
      final name = basename('file_path');
      return name.isEmpty ? '写入文件' : '写入 $name';
    case 'Edit' || 'edit' || 'str_replace_editor' || 'MultiEdit':
      final name = basename('file_path');
      return name.isEmpty ? '编辑文件' : '编辑 $name';
    case 'Bash' || 'bash' || 'PowerShell' || 'powershell':
      final command = text('command');
      return command.isEmpty ? item.name : command.split('\n').first;
    case 'Glob' || 'glob':
      return '查找 ${text('pattern')}'.trim();
    case 'Grep' || 'grep':
      return '搜索 ${text('pattern')}'.trim();
    case 'WebSearch' || 'web_search':
      return '搜索 ${text('query')}'.trim();
    case 'WebFetch' || 'web_fetch':
      return '打开 ${text('url')}'.trim();
    case 'SendUserFile' || 'send_user_file':
      final caption = text('caption');
      return caption.isEmpty ? '发送文件' : caption;
    case 'TodoWrite' || 'todo_write':
      return '更新待办';
    case 'Agent' || 'Task':
      final description = text('description');
      return description.isEmpty ? '子任务' : description;
  }
  final description = text('description');
  if (description.isNotEmpty) return description;
  final map = args;
  if (map != null) {
    for (final value in map.values) {
      if (value is String && value.trim().isNotEmpty) return value.trim().split('\n').first;
    }
  }
  return item.name;
}

String _stepDetail(ToolChatItem item) {
  final result = item.resultText.trim();
  if (result.isNotEmpty) return _clip(result);
  final args = _decodeArguments(item.arguments);
  if (args != null) {
    final pretty = const JsonEncoder.withIndent('  ').convert(args);
    return _clip(pretty);
  }
  return _clip(item.arguments.trim());
}

String _clip(String text) {
  const limit = 6000;
  return text.length <= limit ? text : '${text.substring(0, limit)}…';
}

Map<String, Object?>? _decodeArguments(String raw) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith('{')) return null;
  try {
    final value = jsonDecode(trimmed);
    return value is Map<String, Object?> ? value : null;
  } catch (_) {
    return null;
  }
}

String _durationText(Duration duration) {
  final seconds = duration.inSeconds;
  if (seconds < 1) return '${duration.inMilliseconds}毫秒';
  if (seconds < 60) return '$seconds秒';
  final minutes = duration.inMinutes;
  if (minutes < 60) {
    final rest = seconds % 60;
    return rest == 0 ? '$minutes分钟' : '$minutes分钟$rest秒';
  }
  return '${duration.inHours}小时${minutes % 60}分钟';
}
