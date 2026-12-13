// The native home's conversation area while a Claude Desktop computer is the
// active host: the task picked in the drawer (or the one the computer is
// running) fills the page exactly as a DSH conversation would.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../remote/claude/claude_remote_client.dart';
import '../../state/claude_live_state.dart';
import '../../state/hosts_state.dart';
import '../../state/sessions_state.dart' show currentSessionProvider;
import '../common/empty_view.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'claude_new_chat_view.dart';
import 'claude_session_page.dart';

class ClaudeChatView extends ConsumerStatefulWidget {
  const ClaudeChatView({super.key, required this.host, required this.onOpenDrawer});

  final HostRef host;
  final VoidCallback onOpenDrawer;

  @override
  ConsumerState<ClaudeChatView> createState() => _ClaudeChatViewState();
}

class _ClaudeChatViewState extends ConsumerState<ClaudeChatView> {
  /// The computer's running task (or newest) was opened once already. A
  /// person who went back to 新对话 stays there.
  bool _pickedInitial = false;

  @override
  Widget build(BuildContext context) {
    final live = ref.watch(claudeLiveProvider(widget.host.id));
    final currentId = ref.watch(currentSessionProvider);
    final name = widget.host.name ?? 'Claude Desktop';
    return live.when(
      loading: () => _Frame(
        name: name,
        onMenu: widget.onOpenDrawer,
        child: const Center(child: CircularProgressIndicator()),
      ),
      error: (error, _) => _Frame(
        name: name,
        onMenu: widget.onOpenDrawer,
        onRefresh: () => ref.invalidate(claudeLiveProvider(widget.host.id)),
        child: EmptyView(
          icon: AppIcons.disconnected,
          title: '没有连上 $name',
          message: _message(error),
          actionLabel: '重试',
          onAction: () => ref.invalidate(claudeLiveProvider(widget.host.id)),
        ),
      ),
      data: (value) {
        final session = value.byId(currentId);
        if (session == null) {
          final fallback = value.sessions.isEmpty ? null : value.sessions.first;
          if (!_pickedInitial && currentId == null && value.initialId != null) {
            _pickedInitial = true;
            _selectAfterFrame(value.initialId!);
          } else if (currentId != null && fallback != null) {
            _selectAfterFrame(fallback.id);
          }
          return _Frame(
            name: name,
            onMenu: widget.onOpenDrawer,
            onRefresh: () => unawaited(ref.read(claudeLiveProvider(widget.host.id).notifier).refresh()),
            child: currentId == null || fallback == null
                ? ClaudeNewChatView(host: widget.host, client: value.client, waking: value.sessions.isEmpty)
                : const Center(child: CircularProgressIndicator()),
          );
        }
        return ClaudeSessionPage(
          key: ValueKey('claude-${session.id}-${identityHashCode(value.client)}'),
          host: value.host,
          client: value.client,
          session: session,
          embedded: true,
          onMenu: widget.onOpenDrawer,
        );
      },
    );
  }

  void _selectAfterFrame(String id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(currentSessionProvider.notifier).select(id);
    });
  }

  static String _message(Object error) => switch (error) {
    ClaudeRemoteException(code: 'host-missing') => '这台电脑的配对记录已被移除。',
    ClaudeRemoteException(code: 'unauthorized') => '这台电脑已经不再信任此手机，请重新配对。',
    ClaudeRemoteException(code: 'unreachable') => '连不上这台电脑。请确认电脑开机、Claude Desktop 正在运行，且手机与电脑在同一局域网。',
    _ => '连接中断，请重试。',
  };
}

class _Frame extends StatelessWidget {
  const _Frame({required this.name, required this.onMenu, required this.child, this.onRefresh});

  final String name;
  final VoidCallback onMenu;
  final VoidCallback? onRefresh;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppBackdrop(
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 12, 4),
              child: Row(
                children: [
                  IconButton(onPressed: onMenu, icon: const Icon(AppIcons.menu)),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('Claude Desktop', style: theme.textTheme.titleMedium, maxLines: 1, overflow: TextOverflow.ellipsis),
                        Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                        ),
                      ],
                    ),
                  ),
                  if (onRefresh != null) IconButton(onPressed: onRefresh, icon: const Icon(AppIcons.refresh)),
                ],
              ),
            ),
            Expanded(child: child),
          ],
        ),
      ),
    );
  }
}
