// 新对话 for a Claude Desktop computer: the same landing page a DSH host
// shows (greeting, workspace chip, the suggestion cards, the tip line), with
// its composer starting a task on the computer instead of opening a DSH
// conversation.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../remote/claude/claude_remote_client.dart';
import '../../state/claude_live_state.dart';
import '../../state/hosts_state.dart';
import '../../state/sessions_state.dart' show currentSessionProvider;
import '../../state/settings_state.dart';
import '../chat/composer.dart';
import '../chat/empty_state.dart';
import '../chat/widgets/attachments.dart' show AttachButton;
import '../common/app_sheet.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'claude_session_controls.dart';

class ClaudeNewChatView extends ConsumerStatefulWidget {
  const ClaudeNewChatView({super.key, required this.host, required this.client, this.waking = false});

  final HostRef host;
  final ClaudeRemoteClient client;

  /// Nothing on this computer has run yet: the subtitle says so instead of
  /// offering a workspace.
  final bool waking;

  @override
  ConsumerState<ClaudeNewChatView> createState() => _ClaudeNewChatViewState();
}

class _ClaudeNewChatViewState extends ConsumerState<ClaudeNewChatView> {
  final _input = TextEditingController();
  final _focus = FocusNode();
  final _composerGroup = Object();
  ClaudeRemoteCatalog _catalog = const ClaudeRemoteCatalog(models: [], preferred: '', window: 0);
  String _model = '';
  String _permission = 'default';

  /// Where the new task runs; empty lets the bridge use the home directory.
  String _cwd = '';
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadCatalog());
  }

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog() async {
    try {
      final catalog = await widget.client.models();
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        if (_model.isEmpty) _model = catalog.preferred;
      });
    } catch (_) {
      // A computer that cannot list models still starts a task on its default.
    }
  }

  Future<void> _start() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final id = await widget.client.create(
        text: text,
        cwd: _cwd,
        model: _model,
        permission: _permission,
      );
      if (!mounted) return;
      if (id.isEmpty) throw ClaudeRemoteException('no-session');
      _input.clear();
      ref.read(currentSessionProvider.notifier).select(id);
      await ref.read(claudeLiveProvider(widget.host.id).notifier).refresh();
    } on ClaudeRemoteException catch (error) {
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.showSnackBar(SnackBar(content: Text(_errorFor(error.code))));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('没能启动任务，请重试')));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  static String _errorFor(String code) => switch (code) {
    'claude-missing' => '这台电脑上找不到 Claude Code 命令行，无法启动任务。',
    'wake-failed' => '这台电脑启动任务失败，请检查 Claude Desktop 的登录状态。',
    'empty' => '先写点什么再发送。',
    _ => '没能启动任务，请重试。',
  };

  void _useSuggestion(ChatSuggestion suggestion) {
    _input.text = suggestion.prompt;
    _input.selection = TextSelection.collapsed(offset: _input.text.length);
    _focus.requestFocus();
  }

  /// 新对话's workspace chip: the folders this computer's tasks already run in,
  /// plus 未分组 for one started in the home directory.
  Future<void> _pickWorkspace() async {
    final live = ref.read(claudeLiveProvider(widget.host.id)).value;
    final folders = <String>{
      for (final session in live?.sessions ?? const <ClaudeRemoteSession>[])
        if (session.cwd.trim().isNotEmpty) session.cwd.trim(),
    }.toList()..sort();
    final picked = await showAppSheet<String>(
      context,
      builder: (sheet) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetHeader('选择工作区'),
            if (folders.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 16),
                child: Text(
                  '这台电脑还没有跑过任务，新任务会从用户主目录开始。',
                  style: Theme.of(sheet).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(sheet).colorScheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              SheetGroup(
                children: [
                  for (final folder in folders)
                    ListTile(
                      leading: const Icon(AppIcons.folderOpen),
                      title: Text(folder, maxLines: 1, overflow: TextOverflow.ellipsis),
                      selected: folder == _cwd,
                      onTap: () => Navigator.pop(sheet, folder),
                    ),
                ],
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (picked != null && mounted) setState(() => _cwd = picked);
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final suggestions = settings.chatSuggestions ? defaultSuggestions : const <ChatSuggestion>[];
    return AppBackdrop(
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 12, 4),
              child: Row(
                children: [
                  IconButton(onPressed: () => Scaffold.maybeOf(context)?.openDrawer(), icon: const Icon(AppIcons.menu)),
                  Expanded(
                    child: Text(
                      '新对话',
                      style: Theme.of(context).textTheme.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ClaudeModelChip(
                    model: _model,
                    catalog: _catalog,
                    grouped: true,
                    onSelected: (model) => setState(() => _model = model),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Align(
                alignment: const Alignment(0, -0.25),
                child: SingleChildScrollView(
                  child: ChatEmptyState(
                    connected: true,
                    suggestions: suggestions,
                    tips: defaultTips(),
                    onSuggestion: _useSuggestion,
                    // The folder this computer works in is the workspace the
                    // task starts in; the chip names it and opens 新对话's own
                    // picker, which is the drawer's list of workspaces.
                    workspace: widget.waking ? null : (widget.host.name ?? 'Claude Desktop'),
                    onWorkspace: _pickWorkspace,
                    options: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ClaudePermissionPill(
                          mode: _permission,
                          onSelected: (mode) => setState(() => _permission = mode),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            SafeArea(
              top: false,
              minimum: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: AppSpace.floatingWidth),
                    child: Composer(
                      controller: _input,
                      focusNode: _focus,
                      groupId: _composerGroup,
                      maxLines: Composer.linesFor(context),
                      hardwareEnterSends: settings.hardwareEnterSends,
                      sendSound: false,
                      connected: true,
                      running: false,
                      sessionReady: true,
                      busy: _sending,
                      onSend: () => unawaited(_start()),
                      onStop: () {},
                      placeholder: '给 Claude 发消息…（在这台电脑上新建任务）',
                      leading: TextFieldTapRegion(
                        groupId: _composerGroup,
                        child: AttachButton(onPressed: () {}),
                      ),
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
