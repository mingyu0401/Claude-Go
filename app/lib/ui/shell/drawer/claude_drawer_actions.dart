// The drawer's filing of a Claude computer's tasks: pin, archive, rename and
// delete are the bridge's (Claude Code keeps none of them itself), so they are
// issued here and the live list picks the change up from the bridge.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../remote/claude/claude_remote_client.dart';
import '../../../state/claude_live_state.dart';
import '../../../state/hosts_state.dart';
import '../../common/app_sheet.dart';
import '../../common/brief_notice.dart';
import '../../common/sheet_title_bar.dart';
import '../../remote/claude_session_controls.dart' show ClaudeActionTile;
import '../../theme/app_icons.dart';
import '../../workspace/text_prompt.dart';

/// The live client of the active Claude computer, or null when the drawer is
/// not on one (or it has not connected yet).
ClaudeRemoteClient? claudeDrawerClient(WidgetRef ref) {
  final host = ref.read(activeHostProvider);
  if (host.kind != HostKind.claude) return null;
  return ref.read(claudeLiveProvider(host.id)).value?.client;
}

ClaudeRemoteSession? claudeDrawerSession(WidgetRef ref, String id) {
  final host = ref.read(activeHostProvider);
  if (host.kind != HostKind.claude) return null;
  return ref.read(claudeLiveProvider(host.id)).value?.byId(id);
}

List<ClaudeRemoteSession> claudeDrawerSessions(WidgetRef ref) {
  final host = ref.read(activeHostProvider);
  if (host.kind != HostKind.claude) return const [];
  return ref.read(claudeLiveProvider(host.id)).value?.sessions ?? const [];
}

Future<void> refreshClaudeDrawer(WidgetRef ref) async {
  final host = ref.read(activeHostProvider);
  if (host.kind != HostKind.claude) return;
  await ref.read(claudeLiveProvider(host.id).notifier).refresh();
}

/// 长按一条 Claude 任务: the same sheet the chat's conversations have, with the
/// actions the computer can carry out. [onSelect] starts multi-select, which
/// the drawer owns.
Future<void> showClaudeTaskActions(
  BuildContext context,
  WidgetRef ref,
  String sessionId,
  String title, {
  required ValueChanged<String> onSelect,
  required ValueChanged<String> onMoveToFolder,
}) async {
  final session = claudeDrawerSession(ref, sessionId);
  if (session == null) return;
  final action = await showAppSheet<String>(
    context,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.8),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(title),
              SheetGroup(
                margin: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
                children: [
                  ClaudeActionTile(
                    icon: session.pinned ? AppIcons.pinActive : AppIcons.pin,
                    title: session.pinned ? '取消置顶' : '置顶',
                    onTap: () => Navigator.pop(sheet, 'pin'),
                  ),
                  ClaudeActionTile(
                    icon: AppIcons.rename,
                    title: '重命名',
                    onTap: () => Navigator.pop(sheet, 'rename'),
                  ),
                  ClaudeActionTile(
                    icon: AppIcons.moveToFolder,
                    title: '移到文件夹',
                    onTap: () => Navigator.pop(sheet, 'folder'),
                  ),
                  ClaudeActionTile(
                    icon: AppIcons.share,
                    title: '分享',
                    subtitle: '把这段对话复制成文本',
                    onTap: () => Navigator.pop(sheet, 'share'),
                  ),
                  ClaudeActionTile(
                    icon: AppIcons.multiSelect,
                    title: '多选',
                    onTap: () => Navigator.pop(sheet, 'select'),
                  ),
                  ClaudeActionTile(
                    icon: AppIcons.archive,
                    title: session.archived ? '取消归档' : '归档',
                    subtitle: session.archived ? null : '在电脑上停止这一轮，收进归档',
                    onTap: () => Navigator.pop(sheet, session.archived ? 'unarchive' : 'archive'),
                  ),
                  ClaudeActionTile(
                    icon: AppIcons.delete,
                    title: '永久删除',
                    subtitle: '删掉电脑上的这份对话记录，无法撤销',
                    danger: true,
                    onTap: () => Navigator.pop(sheet, 'delete'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    ),
  );
  if (!context.mounted || action == null) return;
  switch (action) {
    case 'pin':
      await setClaudePinned(context, ref, [sessionId], pinned: !session.pinned);
    case 'rename':
      final next = await showTextPrompt(
        context,
        title: '重命名对话',
        initial: session.title,
        hint: '对话标题',
        maxLength: 80,
      );
      if (next == null || next.trim().isEmpty || next.trim() == session.title) return;
      final client = claudeDrawerClient(ref);
      if (client == null) return;
      final title = next.trim();
      if (!context.mounted) return;
      await _guard(context, () => client.rename(sessionId, title), '重命名失败');
      await refreshClaudeDrawer(ref);
    case 'select':
      onSelect(sessionId);
    case 'folder':
      onMoveToFolder(sessionId);
    case 'share':
      await shareClaudeTask(context, ref, session);
    case 'archive' || 'unarchive':
      await setClaudeArchived(context, ref, [sessionId], archived: action == 'archive');
    case 'delete':
      await deleteClaudeTasks(context, ref, [sessionId]);
  }
}

/// 分享: the task's conversation as text on the clipboard (a Claude task has no
/// hosted share page; the words are what a person wants to paste).
Future<void> shareClaudeTask(BuildContext context, WidgetRef ref, ClaudeRemoteSession session) async {
  final client = claudeDrawerClient(ref);
  if (client == null) return;
  try {
    final result = await client.sessionMessages(session.id, limit: 1000);
    final buffer = StringBuffer()
      ..writeln(session.title.isEmpty ? session.id : session.title)
      ..writeln();
    for (final message in result.messages) {
      switch (message.role) {
        case 'user':
          buffer.writeln('我：${message.text}');
        case 'assistant':
          buffer.writeln('Claude：${message.text}');
        case 'tool':
          buffer.writeln('[${message.tool}]');
        case 'system':
          buffer.writeln('（${message.text}）');
      }
      buffer.writeln();
    }
    await Clipboard.setData(ClipboardData(text: buffer.toString().trim()));
    if (context.mounted) showBriefNotice(context, '对话已复制');
  } catch (_) {
    if (context.mounted) showBriefNotice(context, '复制失败，请重试');
  }
}

Future<void> setClaudePinned(
  BuildContext context,
  WidgetRef ref,
  Iterable<String> ids, {
  required bool pinned,
}) async {
  final client = claudeDrawerClient(ref);
  if (client == null) return;
  for (final id in ids) {
    await _guard(context, () => client.pin(id, pinned: pinned), pinned ? '置顶失败' : '取消置顶失败');
  }
  await refreshClaudeDrawer(ref);
}

Future<void> setClaudeArchived(
  BuildContext context,
  WidgetRef ref,
  Iterable<String> ids, {
  required bool archived,
}) async {
  final client = claudeDrawerClient(ref);
  if (client == null) return;
  for (final id in ids) {
    await _guard(context, () => client.archive(id, archived: archived), archived ? '归档失败' : '取消归档失败');
  }
  await refreshClaudeDrawer(ref);
}

/// 多选 · 置顶 on a Claude computer: pins the chosen tasks, or unpins them when
/// every one is pinned already.
Future<void> pinClaudeSelection(BuildContext context, WidgetRef ref, List<String> ids) async {
  if (ids.isEmpty) return;
  final sessions = claudeDrawerSessions(ref);
  final allPinned = ids.every((id) => sessions.any((s) => s.id == id && s.pinned));
  await setClaudePinned(context, ref, ids, pinned: !allPinned);
}

/// Deletes the tasks' transcripts on the computer, after a confirmation that
/// says so plainly (there is no undo).
Future<void> deleteClaudeTasks(BuildContext context, WidgetRef ref, List<String> ids) async {
  if (ids.isEmpty) return;
  final client = claudeDrawerClient(ref);
  if (client == null) return;
  final ok = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(ids.length == 1 ? '永久删除这条对话？' : '永久删除这 ${ids.length} 条对话？'),
      content: const Text('会删掉电脑上的对话记录，无法撤销。正在运行的任务不能删除，先停止它。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
        TextButton(
          onPressed: () => Navigator.pop(dialog, true),
          child: Text('永久删除', style: TextStyle(color: Theme.of(dialog).colorScheme.error)),
        ),
      ],
    ),
  );
  if (ok != true) return;
  var failed = 0;
  for (final id in ids) {
    try {
      await client.delete(id);
    } catch (_) {
      failed++;
    }
  }
  await refreshClaudeDrawer(ref);
  if (!context.mounted) return;
  showBriefNotice(context, failed == 0 ? '已删除' : '有 $failed 条没有删掉（可能正在运行）');
}

Future<void> _guard(BuildContext context, Future<void> Function() run, String failure) async {
  try {
    await run();
  } catch (_) {
    if (context.mounted) showBriefNotice(context, failure);
  }
}
