// One turn's work, the way Claude Desktop shows it: the plan the turn is
// working through (each step's own state), then a titled, timed summary row
// that opens into the steps it took — each in the person's own words, from the
// tool's `description` or a verb plus the file / command it touched — and each
// step opens into what it ran and returned. The turn still running keeps its
// clock ticking.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../chat/chat_rows.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

const _claudeAccent = Color(0xFFD97757);

class ClaudeTurnProcess extends StatefulWidget {
  const ClaudeTurnProcess({super.key, required this.row, this.live = false});

  final TurnProcessRow row;

  /// The turn is still running on the computer.
  final bool live;

  @override
  State<ClaudeTurnProcess> createState() => _ClaudeTurnProcessState();
}

class _ClaudeTurnProcessState extends State<ClaudeTurnProcess> {
  late bool _open = widget.live;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(ClaudeTurnProcess old) {
    super.didUpdateWidget(old);
    if (widget.live && !old.live) _open = true;
    _syncTicker();
  }

  void _syncTicker() {
    if (widget.live && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!widget.live) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Duration get _duration =>
      widget.live ? DateTime.now().difference(widget.row.trace.start) : (widget.row.trace.duration ?? Duration.zero);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final entries = _entries(widget.row);
    final plan = _plan(widget.row);
    final title = _processTitle(widget.row, entries, plan);
    final duration = _duration;
    final labelStyle = theme.textTheme.bodyMedium?.copyWith(fontSize: 14, color: theme.colorScheme.onSurface);
    final showDuration = widget.live || widget.row.trace.duration != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (plan.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 14, 2),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: theme.colorScheme.onSurface.withValues(alpha: 0.10)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < plan.length; i++)
                    _PlanRow(key: ValueKey('plan-${widget.row.key}-$i'), item: plan[i]),
                ],
              ),
            ),
          ),
        Semantics(
          button: true,
          expanded: _open,
          label: showDuration ? '$title ${_durationText(duration)}' : title,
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
                  if (showDuration) ...[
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

/// One step of the turn's plan, with its state: done (a tick), being worked on
/// (a dotted ring), or still to come (an empty circle).
class _PlanRow extends StatelessWidget {
  const _PlanRow({super.key, required this.item});

  final _PlanItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final done = item.status == 'completed';
    final active = item.status == 'in_progress';
    final color = done
        ? dsh.textTertiary
        : active
        ? theme.colorScheme.onSurface
        : dsh.textTertiary;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: _PlanMark(done: done, active: active),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              item.content,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontSize: 13.5,
                color: color,
                decoration: done ? TextDecoration.lineThrough : null,
                decorationColor: dsh.textTertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PlanMark extends StatelessWidget {
  const _PlanMark({required this.done, required this.active});

  final bool done;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    if (done) {
      return Icon(AppIcons.done, size: 16, color: dsh.textTertiary);
    }
    if (active) {
      return SizedBox.square(
        dimension: 16,
        child: CustomPaint(painter: _DottedRingPainter(color: theme.colorScheme.onSurfaceVariant)),
      );
    }
    return Container(
      width: 15,
      height: 15,
      margin: const EdgeInsets.only(top: 0.5),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: dsh.textTertiary.withValues(alpha: 0.7), width: 1.4),
      ),
    );
  }
}

class _DottedRingPainter extends CustomPainter {
  const _DottedRingPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final rect = (Offset.zero & size).deflate(1.2);
    const dots = 10;
    for (var i = 0; i < dots; i++) {
      final start = i * (6.2832 / dots);
      canvas.drawArc(rect, start, 0.22, false, paint);
    }
  }

  @override
  bool shouldRepaint(_DottedRingPainter old) => old.color != color;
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
    final base = theme.textTheme.bodyMedium?.copyWith(fontSize: 13.5, color: titleColor);
    final mono = AppType.mono(size: 12.5, color: titleColor);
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
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: entry.title),
                          if (entry.target.isNotEmpty) TextSpan(text: ' ${entry.target}', style: mono),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: base,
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
    this.target = '',
    required this.detail,
    this.failed = false,
  });

  final String key;

  /// The verb ("读取", "编辑") or the words a call named itself with.
  final String title;

  /// The file, command or query it touched, drawn in the mono face.
  final String target;
  final String detail;
  final bool failed;
}

class _PlanItem {
  const _PlanItem(this.content, this.status);

  final String content;
  final String status; // pending | in_progress | completed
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

bool _isInternalTool(ToolChatItem item) =>
    item.name.startsWith('mcp__ccd_') || item.name == 'ToolSearch' || item.name.startsWith('mcp__magpie-memory__');

bool _isPlanTool(ToolChatItem item) => item.name == 'TodoWrite' || item.name == 'todo_write';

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
      if (_isInternalTool(item) || _isPlanTool(item)) continue;
      final step = claudeStepTitle(item);
      entries.add(_ProcessEntry(
        key: item.key,
        title: step.verb,
        target: step.target,
        detail: _stepDetail(item),
        failed: item.status == ToolStatus.failed,
      ));
    }
  }
  return entries;
}

/// The turn's plan, from its last plan update (`update_plan` on this computer,
/// or Claude Code's own TodoWrite): each step and where it stands.
List<_PlanItem> _plan(TurnProcessRow row) {
  List<_PlanItem>? latest;
  void consider(ToolChatItem item) {
    final args = _decodeArguments(item.arguments);
    if (args == null) return;
    final raw = args['items'] ?? args['todos'];
    if (raw is! List) return;
    final items = <_PlanItem>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final content = entry['content'] ?? entry['activeForm'];
      if (content is! String || content.trim().isEmpty) continue;
      final status = entry['status'];
      items.add(_PlanItem(content.trim(), status is String ? status : 'pending'));
    }
    if (items.isNotEmpty) latest = items;
  }

  for (final item in _toolsIn(row)) {
    if (_isPlanTool(item)) consider(item);
  }
  for (final item in _toolsIn(row)) {
    if (item.name == 'mcp__ccd_turn__update_plan') consider(item);
  }
  return latest ?? const [];
}

String _processTitle(TurnProcessRow row, List<_ProcessEntry> entries, List<_PlanItem> plan) {
  // The last step that named itself in words (`description` on a terminal
  // call) is what the desktop puts in its header; otherwise the last step.
  String? described;
  for (final item in _toolsIn(row)) {
    if (_isInternalTool(item) || _isPlanTool(item)) continue;
    final description = _decodeArguments(item.arguments)?['description'];
    if (description is String && description.trim().isNotEmpty) described = description.trim();
  }
  if (described != null && described.isNotEmpty) return described;
  if (entries.isNotEmpty) {
    final last = entries.last;
    return last.target.isEmpty ? last.title : '${last.title} ${last.target}';
  }
  if (plan.isNotEmpty) return '制定计划';
  return '处理过程';
}

/// A step's title, in the words the desktop shows: the call's own description
/// when it has one, else a verb and the file / command / query it touched.
({String verb, String target}) claudeStepTitle(ToolChatItem item) {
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
      return (verb: '读取', target: name);
    case 'Write' || 'write':
      final name = basename('file_path');
      return (verb: '写入', target: name);
    case 'Edit' || 'edit' || 'str_replace_editor' || 'MultiEdit':
      final name = basename('file_path');
      final changes = _editChanges(args);
      return (verb: '已编辑', target: changes.isEmpty ? name : '$name $changes');
    case 'Bash' || 'bash' || 'PowerShell' || 'powershell':
      final description = text('description');
      if (description.isNotEmpty) return (verb: description, target: '');
      final command = text('command');
      return (verb: command.isEmpty ? item.name : command.split('\n').first, target: '');
    case 'Glob' || 'glob':
      return (verb: '查找', target: text('pattern'));
    case 'Grep' || 'grep':
      return (verb: '搜索', target: text('pattern'));
    case 'WebSearch' || 'web_search':
      return (verb: '搜索', target: text('query'));
    case 'WebFetch' || 'web_fetch':
      return (verb: '打开', target: text('url'));
    case 'SendUserFile' || 'send_user_file':
      final caption = text('caption');
      return (verb: caption.isEmpty ? '发送文件' : caption, target: '');
    case 'TodoWrite' || 'todo_write':
      return (verb: '更新待办', target: '');
    case 'Agent' || 'Task':
      final description = text('description');
      return (verb: description.isEmpty ? '子任务' : description, target: '');
  }
  final description = text('description');
  if (description.isNotEmpty) return (verb: description, target: '');
  final map = args;
  if (map != null) {
    for (final value in map.values) {
      if (value is String && value.trim().isNotEmpty) return (verb: value.trim().split('\n').first, target: '');
    }
  }
  return (verb: item.name, target: '');
}

/// The desktop's "+a -d" after an edit: lines added and removed, over the
/// edit's strings or a MultiEdit's list of them.
String _editChanges(Map<String, Object?>? args) {
  if (args == null) return '';
  var added = 0;
  var removed = 0;
  void count(Object? oldValue, Object? newValue) {
    final before = oldValue is String && oldValue.isNotEmpty ? oldValue.split('\n') : const <String>[];
    final after = newValue is String && newValue.isNotEmpty ? newValue.split('\n') : const <String>[];
    final common = _commonLines(before, after);
    added += after.length - common;
    removed += before.length - common;
  }

  count(args['old_string'], args['new_string']);
  final edits = args['edits'];
  if (edits is List) {
    for (final edit in edits) {
      if (edit is Map) count(edit['old_string'], edit['new_string']);
    }
  }
  return [
    if (added > 0) '+$added',
    if (removed > 0) '-$removed',
  ].join(' ');
}

/// The lines two texts share in order (longest common subsequence).
int _commonLines(List<String> before, List<String> after) {
  var previous = List<int>.filled(after.length + 1, 0);
  for (var i = before.length - 1; i >= 0; i--) {
    final current = List<int>.filled(after.length + 1, 0);
    for (var j = after.length - 1; j >= 0; j--) {
      current[j] = before[i] == after[j]
          ? previous[j + 1] + 1
          : (previous[j] > current[j + 1] ? previous[j] : current[j + 1]);
    }
    previous = current;
  }
  return previous[0];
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
