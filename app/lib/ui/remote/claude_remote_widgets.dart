import 'package:flutter/material.dart';

import '../../remote/claude/claude_remote_client.dart';
import '../common/status_chip.dart';

String claudeRemoteStatusLabel(ClaudeRemoteSession session) {
  if (!session.live) return '未运行';
  if (session.status == 'working') return session.currentTool.isEmpty ? '运行中' : '正在用 ${session.currentTool}';
  return '空闲';
}

StatusTone claudeRemoteStatusTone(ClaudeRemoteSession session) {
  if (!session.live) return StatusTone.idle;
  return session.status == 'working' ? StatusTone.busy : StatusTone.ok;
}

String claudeRemoteAgo(int millis) {
  if (millis <= 0) return '';
  final at = DateTime.fromMillisecondsSinceEpoch(millis);
  final delta = DateTime.now().difference(at);
  if (delta.inMinutes < 1) return '刚刚';
  if (delta.inHours < 1) return '${delta.inMinutes} 分钟前';
  if (delta.inDays < 1) return '${delta.inHours} 小时前';
  if (delta.inDays < 30) return '${delta.inDays} 天前';
  return '${at.year}-${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')}';
}

/// The in-session status pill, shared by the list and the conversation header.
class ClaudeSessionStatus extends StatelessWidget {
  const ClaudeSessionStatus({super.key, required this.session});

  final ClaudeRemoteSession session;

  @override
  Widget build(BuildContext context) {
    return StatusChip(tone: claudeRemoteStatusTone(session), label: claudeRemoteStatusLabel(session));
  }
}
