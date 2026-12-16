// 新对话 for a Claude Desktop computer: the same landing page a DSH host
// shows (header pill, greeting, workspace chip, the suggestion cards, the tip
// line), with its composer starting a task on the computer instead of opening
// a DSH conversation.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../remote/claude/claude_remote_client.dart';
import '../../state/claude_live_state.dart';
import '../../state/draft_store.dart';
import '../../state/hosts_state.dart';
import '../../state/sessions_state.dart' show currentSessionProvider;
import '../../state/settings_state.dart';
import '../chat/chat_header.dart';
import '../chat/composer.dart';
import '../chat/empty_state.dart';
import '../chat/widgets/attachments.dart' show AttachButton;
import '../common/app_sheet.dart';
import '../common/status_dot.dart' show StatusTone;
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
  String _effort = '';
  String _permission = 'default';

  /// Where the new task runs; empty lets the bridge use the home directory.
  String _cwd = '';
  bool _sending = false;

  /// A model picked by hand stays through workspace switches.
  bool _modelPicked = false;

  String get _draftKey => 'claude-new:${widget.host.id}';

  void _saveDraft() => ref.read(draftStoreProvider.notifier).save(_draftKey, _input.text, const []);

  void _showDraft(ChatDraft? draft) {
    final text = draft?.text ?? '';
    _input.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }

  @override
  void initState() {
    super.initState();
    _showDraft(ref.read(draftStoreProvider).drafts[_draftKey]);
    _input.addListener(_saveDraft);
    ref.listenManual(draftStoreProvider.select((s) => s.loaded), (_, loaded) {
      if (loaded && mounted && _input.text.isEmpty) {
        setState(() => _showDraft(ref.read(draftStoreProvider).drafts[_draftKey]));
      }
    });
    _cwd = ref.read(claudeNewChatCwdProvider) ?? '';
    if (_cwd.isEmpty) _cwd = _recentWorkspace();
    final defaults = _workspaceDefaults(_cwd);
    _model = defaults.model;
    _effort = defaults.effort;
    unawaited(_loadCatalog());
  }

  @override
  void dispose() {
    _input.removeListener(_saveDraft);
    unawaited(ref.read(draftStoreProvider.notifier).flush());
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  List<ClaudeRemoteSession> get _sessions =>
      ref.read(claudeLiveProvider(widget.host.id)).value?.sessions ?? const <ClaudeRemoteSession>[];

  /// The workspace of the task used most recently, when none was named.
  String _recentWorkspace() {
    for (final session in _sessions) {
      if (session.cwd.trim().isNotEmpty) return session.cwd.trim();
    }
    return '';
  }

  String _catalogId(String model) {
    if (model.isEmpty || _catalog.modelById(model) != null) return model;
    final base = model.replaceFirst(RegExp(r'\[1m\]$'), '');
    return _catalog.modelById(base) != null ? base : model;
  }

  /// What a new task in [cwd] starts with: that workspace's most recent task's
  /// model and effort (the computer's default when it has none).
  ({String model, String effort}) _workspaceDefaults(String cwd) {
    for (final session in _sessions) {
      if (cwd.isNotEmpty && session.cwd.trim() != cwd) continue;
      if (session.model.trim().isEmpty) continue;
      return (model: _catalogId(session.model), effort: session.effort);
    }
    final preferred = _catalog.preferred;
    final effort = _catalog.effort;
    return (model: _catalogId(preferred), effort: effort);
  }

  void _applyWorkspaceDefaults() {
    final defaults = _workspaceDefaults(_cwd);
    _model = defaults.model;
    _effort = defaults.effort;
  }

  Future<void> _loadCatalog() async {
    try {
      final catalog = await widget.client.models();
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        if (!_modelPicked) _applyWorkspaceDefaults();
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
        effort: _effort,
        permission: _permission,
      );
      if (!mounted) return;
      if (id.isEmpty) throw ClaudeRemoteException('no-session');
      _input.clear();
      _saveDraft();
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

  static String _folderName(String path) {
    final trimmed = path.replaceFirst(RegExp(r'[\\/]+$'), '');
    final parts = trimmed.split(RegExp(r'[\\/]')).where((part) => part.isNotEmpty).toList();
    return parts.isEmpty ? path : parts.last;
  }

  static bool _sameFolder(String a, String b) =>
      a.replaceAll('/', '\\').toLowerCase() == b.replaceAll('/', '\\').toLowerCase();

  /// 新对话's workspace chip: the folders this computer's tasks already run in,
  /// plus the current pick. Starts in the workspace 新对话 came from.
  Future<void> _pickWorkspace() async {
    final folders = <String>{
      if (_cwd.trim().isNotEmpty) _cwd.trim(),
      for (final session in _sessions)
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
                      selected: _sameFolder(folder, _cwd),
                      onTap: () => Navigator.pop(sheet, folder),
                    ),
                ],
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    ref.read(claudeNewChatCwdProvider.notifier).set(picked);
    setState(() {
      _cwd = picked;
      if (!_modelPicked) _applyWorkspaceDefaults();
    });
  }

  void _pickModel(String model, String effort) {
    setState(() {
      _model = model;
      _effort = effort;
      _modelPicked = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final suggestions = settings.chatSuggestions ? defaultSuggestions : const <ChatSuggestion>[];
    final workspace = widget.waking
        ? null
        : (_cwd.trim().isEmpty ? (widget.host.name ?? 'Claude Desktop') : _folderName(_cwd));
    return AppBackdrop(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: ChatHeader.heightOf(context),
            child: ChatHeader(
              title: context.l10n.commonNewChat,
              status: const HeaderStatus(StatusTone.ok, 'LAN 局域网'),
              detail: hostLabel(HostKind.claude, widget.host.name),
              onOpenDrawer: () => Scaffold.maybeOf(context)?.openDrawer(),
              trailing: ClaudeModelChip(
                model: _model,
                effort: _effort,
                catalog: _catalog,
                grouped: true,
                onSelected: _pickModel,
              ),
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
                  workspace: workspace,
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
                    placeholder: '给 Claude 发消息…',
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
    );
  }
}
