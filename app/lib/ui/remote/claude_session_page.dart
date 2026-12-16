// One Claude Desktop task, drawn as the native conversation page: the chat's
// own header, message list and composer over the same wallpaper, veil and
// keyboard handling, with the bridge's transcript converted to ChatItems
// (claude_transcript.dart).

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../remote/claude/claude_remote_client.dart';
import '../../speech/voice_cloud.dart';
import '../../state/account_state.dart';
import '../../state/attachments.dart';
import '../../state/chat_state.dart' show PendingPrompt, SendMode;
import '../../state/claude_live_state.dart';
import '../../state/composer_quote.dart';
import '../../state/draft_store.dart';
import '../../state/settings_state.dart';
import '../../state/sessions_state.dart' show currentSessionProvider;
import '../../state/voice_state.dart';
import '../chat/chat_header.dart';
import '../chat/chat_rows.dart';
import '../chat/composer.dart';
import '../chat/dsh_ui/dsh_ui.dart';
import '../chat/render/markdown_image.dart' show CachedImageReader, MarkdownImageScope;
import '../chat/voice/voice_controller.dart';
import '../chat/widgets/assistant_message.dart';
import '../chat/widgets/attachments.dart';
import '../chat/widgets/change_card.dart';
import '../chat/widgets/command_row.dart';
import '../chat/widgets/notice_row.dart';
import '../chat/widgets/plus_panel.dart';
import '../chat/widgets/quote_chip.dart';
import '../chat/widgets/tool_row.dart';
import '../chat/widgets/turn_footnote.dart';
import '../chat/widgets/user_bubble.dart';
import '../common/app_sheet.dart';
import '../common/bleed.dart';
import '../common/brief_notice.dart';
import '../common/empty_view.dart';
import '../common/progressive_blur.dart';
import '../common/sheet_title_bar.dart';
import '../replay/replay_list.dart' show replayGapBefore;
import '../settings/settings_widgets.dart' show SettingsTile;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'claude_media.dart';
import 'claude_process.dart';
import 'claude_question_card.dart';
import 'claude_session_controls.dart';
import 'claude_transcript.dart';

/// One message's attachments may carry at most this much (the bridge writes
/// them to disk on the computer; the transcript only refers to the paths).
const claudeMaxUploadBytes = 24 * 1024 * 1024;

class ClaudeSessionPage extends ConsumerStatefulWidget {
  const ClaudeSessionPage({
    super.key,
    required this.host,
    required this.client,
    required this.session,
    this.embedded = false,
    this.onMenu,
  });

  final ClaudeRemoteHost host;
  final ClaudeRemoteClient client;
  final ClaudeRemoteSession session;

  /// Drawn inside the Claude home's drawer frame: the menu key opens the task
  /// list instead of popping a route.
  final bool embedded;
  final VoidCallback? onMenu;

  @override
  ConsumerState<ClaudeSessionPage> createState() => _ClaudeSessionPageState();
}

class _ClaudeSessionPageState extends ConsumerState<ClaudeSessionPage> {
  final _input = TextEditingController();
  final _focus = FocusNode();
  final _composerGroup = Object();
  final _scrolledUnder = ValueNotifier<double>(0);
  final _bottomScrolled = ValueNotifier<double>(0);
  final _veilHeight = ValueNotifier<double>(0);
  bool _bottomScrolledScheduled = false;
  double? _pendingBottomScrolled;

  late VoiceInputController _voice;
  StreamSubscription<Map<String, dynamic>>? _events;
  Timer? _timer;
  late ClaudeRemoteSession _session = widget.session;
  List<ClaudeRemoteMessage> _messages = const [];
  bool _loading = true;
  String? _error;
  bool _sending = false;
  bool _stopping = false;
  int _lastSeq = 0;

  /// The models this computer has run, for the header's picker. Read once per
  /// page and again when the bridge says the task list changed.
  ClaudeRemoteCatalog? _catalog;

  /// Prompts sent from the phone whose echo has not reached the transcript
  /// yet, drawn as optimistic bubbles (排队中 / 插话中 / 发送中).
  final _pending = <PendingPrompt>[];
  final _commandIds = <String, String>{};
  List<DraftAttachment> _drafts = const [];

  String get _quoteKey => 'claude:${widget.session.id}';
  String get _draftKey => 'claude-draft:${widget.host.id}:${widget.session.id}';

  late final DraftStore _draftStore;
  late final CachedImageReader _imageReader;

  /// The pictures each message carries, by seq (a transcript line names them;
  /// the row draws them).
  Map<int, List<ClaudeRemoteImage>> get _imagesBySeq => {
    for (final message in _messages)
      if (message.images.isNotEmpty) message.seq: message.images,
  };

  @override
  void initState() {
    super.initState();
    _draftStore = ref.read(draftStoreProvider.notifier);
    _imageReader = CachedImageReader(ClaudeRemoteImageReader(widget.client, widget.session.id));
    _showDraft(ref.read(draftStoreProvider).drafts[_draftKey]);
    _input.addListener(_saveDraft);
    ref.listenManual(draftStoreProvider.select((s) => s.loaded), (_, loaded) {
      if (loaded && mounted && _input.text.isEmpty && _drafts.isEmpty) {
        setState(() => _showDraft(ref.read(draftStoreProvider).drafts[_draftKey]));
      }
    });
    _voice = VoiceInputController(
      input: _input,
      bridge: ref.read(voiceBridgeProvider),
      // A Claude task has no DSH engine to recognise against: the phone's own
      // speech service (or the configured cloud one) does the listening.
      client: () => null,
      inputOwner: () => widget.host.id,
      cloud: (mode) => ref.read(voiceCloudProvider)(mode),
      cloudLikely: () => ref.read(voiceCloudLikelyProvider)(),
      signedIn: () => ref.read(accountProvider).signedIn,
    );
    // 新对话 opened from here (or from the drawer after viewing this task)
    // starts in this task's workspace.
    ref.read(claudeNewChatCwdProvider.notifier).set(widget.session.cwd);
    _events = widget.client.events.listen(_onEvent);
    unawaited(_load(initial: true));
    unawaited(_loadCatalog());
    // Opening a task (and with it the phone's first screen) wakes it on the
    // computer when it is not live there; already-live tasks are left alone.
    unawaited(widget.client.wake(widget.session.id).then<void>((_) {}, onError: (_) {}));
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_load(initial: false)));
  }

  void _saveDraft() => _draftStore.save(_draftKey, _input.text, _drafts);

  void _showDraft(ChatDraft? draft) {
    _drafts = draft?.attachments ?? const [];
    final text = draft?.text ?? '';
    _input.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }

  /// The models the computer has run. A failure leaves the picker with what
  /// the task itself says; it is not worth a banner.
  Future<void> _loadCatalog() async {
    try {
      final catalog = await widget.client.models();
      if (mounted) setState(() => _catalog = catalog);
    } catch (_) {}
  }

  /// The model and permission mode the task runs with from now on: the bridge
  /// remembers them for the next wake-up too.
  Future<void> _applySettings({String? model, String? effort, String? permission}) async {
    final before = _session;
    setState(() => _session = _session.copyWith(model: model, effort: effort, permission: permission));
    try {
      final live = await widget.client.setSessionSettings(widget.session.id, model: model, effort: effort, permission: permission);
      if (permission != null) setState(() => _session = _session.copyWith(live: live));
      // The computer's own mode wins only while it is actually running the
      // task; otherwise the pick took effect and is what the next wake uses.
      if (permission != null && live) _toast('任务正在电脑上运行，权限模式以电脑为准；这里的选择会在下次从手机唤醒时生效。');
    } on ClaudeRemoteException catch (error) {
      if (mounted) setState(() => _session = before);
      _toast('设置没有生效（${error.code}）。');
    } catch (_) {
      if (mounted) setState(() => _session = before);
      _toast('设置没有生效，请重试。');
    }
  }

  @override
  void didUpdateWidget(ClaudeSessionPage old) {
    super.didUpdateWidget(old);
    // The live provider refreshes the task's status every few seconds; a
    // status event from the bridge itself may already be newer.
    if (widget.session.id == _session.id && widget.session.status != old.session.status) {
      _session = _session.copyWith(
        status: widget.session.status,
        live: widget.session.live,
        currentTool: widget.session.currentTool,
      );
    }
    // The question is read with the transcript's summary: the page's own copy
    // must take a newly asked one (and drop a settled one) even before its
    // next poll.
    if (widget.session.id == _session.id && widget.session.question?.callId != _session.question?.callId) {
      _session = widget.session.question == null
          ? _session.copyWith(clearQuestion: true)
          : _session.copyWith(question: widget.session.question);
    }
  }

  @override
  void dispose() {
    _input.removeListener(_saveDraft);
    unawaited(_draftStore.flush());
    _timer?.cancel();
    unawaited(_events?.cancel());
    _voice.dispose();
    _input.dispose();
    _focus.dispose();
    _scrolledUnder.dispose();
    _bottomScrolled.dispose();
    _veilHeight.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------- transcript

  ScrollPosition? get _scrollPosition => _listScroll.position;

  bool _isNearBottom() {
    final p = _scrollPosition;
    if (p == null) return true;
    return p.maxScrollExtent - p.pixels < 140;
  }

  /// The turn still running on the computer (index into the derived turns);
  /// its process row keeps its clock running.
  int? _liveTurn;

  final _listScroll = _ScrollHandle();

  /// The bridge went away and came back: this page's client is dead, so
  /// reading again would fail the same way. Rebuild the live connection; the
  /// page is keyed by its client, so a fresh one replaces this one.
  void _reconnect() {
    setState(() {
      _loading = true;
      _error = null;
    });
    ref.invalidate(claudeLiveProvider(widget.host.id));
  }

  Future<void> _load({required bool initial}) async {
    if (initial) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final result = await widget.client.sessionMessages(
        widget.session.id,
        from: initial ? 0 : _lastSeq + 1,
        limit: initial ? 400 : 200,
      );
      if (!mounted) return;
      final nearBottom = _isNearBottom();
      final merged = initial ? result.messages : _merge(_messages, result.messages);
      final fresh = initial || merged.length != _messages.length;
      setState(() {
        _messages = merged;
        if (result.session != null) _session = result.session!;
        if (_messages.isNotEmpty) {
          _lastSeq = _messages.map((message) => message.seq).reduce((a, b) => a > b ? a : b);
        }
        _loading = false;
        _error = null;
        _dropEchoed();
      });
      if (initial) {
        _listScroll.jumpToBottom();
      } else if (fresh && nearBottom) {
        _listScroll.followSoon();
      }
    } on ClaudeRemoteException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (error.code == 'connection-closed' || error.code == 'connection-lost') {
          _error = '与电脑的连接断开了，请返回重连。';
        }
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _onEvent(Map<String, dynamic> event) {
    final name = event['event'];
    final data = (event['data'] as Map?)?.cast<String, dynamic>();
    if (data == null) return;
    if (name == 'command.result') {
      if (data['sessionId'] != widget.session.id) return;
      final commandId = data['commandId'] as String?;
      final ok = data['ok'] == true && (data['error'] as String? ?? '').isEmpty;
      final requestId = commandId == null ? null : _commandIds[commandId];
      if (!ok && requestId != null) {
        _failPending(requestId, data['error'] as String? ?? '发送失败');
      } else if (ok) {
        // Delivered: the bubble waits for its echo, which a later read brings.
        unawaited(_load(initial: false));
      }
      return;
    }
    if (data['sessionId'] != widget.session.id) return;
    if (name == 'session.message') {
      final incoming = ((data['messages'] as List?) ?? const [])
          .whereType<Map>()
          .map((raw) => ClaudeRemoteMessage.fromJson(raw.cast<String, dynamic>()))
          .where((message) => message.seq > 0)
          .toList();
      if (incoming.isEmpty) return;
      final nearBottom = _isNearBottom();
      final merged = _merge(_messages, incoming);
      final grew = merged.length != _messages.length;
      if (!grew && !_changed(_messages, incoming)) return;
      setState(() {
        _messages = merged;
        _lastSeq = _messages.map((message) => message.seq).reduce((a, b) => a > b ? a : b);
        _dropEchoed();
      });
      if (grew && nearBottom) _listScroll.followSoon();
    } else if (name == 'session.status') {
      setState(() {
        _session = _session.copyWith(
          status: data['status'] as String? ?? 'offline',
          live: data['status'] != 'offline',
          currentTool: data['currentTool'] as String? ?? '',
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
      });
      if (!_session.isWorking && _stopping) setState(() => _stopping = false);
    } else if (name == 'sessions.changed') {
      // The question's state (asked / answered) and the turn's own rows ride
      // the session summary: read it again.
      unawaited(_load(initial: false));
    }
  }

  /// [incoming] merged into [base] by seq — a tool's result arrives as an
  /// update of its own message — kept in order.
  static List<ClaudeRemoteMessage> _merge(
    List<ClaudeRemoteMessage> base,
    List<ClaudeRemoteMessage> incoming,
  ) {
    if (!_changed(base, incoming)) return base;
    final bySeq = {for (final message in base) message.seq: message};
    for (final message in incoming) {
      if (message.seq > 0) bySeq[message.seq] = message;
    }
    return bySeq.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));
  }

  static bool _changed(List<ClaudeRemoteMessage> base, List<ClaudeRemoteMessage> incoming) {
    final bySeq = {for (final message in base) message.seq: message};
    return incoming.any((message) => !_sameMessage(bySeq[message.seq], message));
  }

  static bool _sameMessage(ClaudeRemoteMessage? a, ClaudeRemoteMessage b) =>
      a != null &&
      a.seq == b.seq &&
      a.role == b.role &&
      a.text == b.text &&
      a.tool == b.tool &&
      a.toolUseId == b.toolUseId &&
      a.input == b.input &&
      a.result == b.result &&
      a.isError == b.isError &&
      a.at == b.at;

  /// A prompt the bridge echoed back is no longer pending. Steered words come
  /// back as a queued-command row (the bridge reads it as the person's
  /// message), so the same text match covers both.
  void _dropEchoed() {
    if (_pending.isEmpty) return;
    final echoed = {
      for (final message in _messages)
        if (message.role == 'user') claudeUserText(message.text).trim(),
    };
    _pending.removeWhere((prompt) => echoed.contains(prompt.text.trim()));
    _commandIds.removeWhere((requestId, _) => !_pending.any((prompt) => prompt.requestId == requestId));
  }

  void _failPending(String requestId, String message) {
    final index = _pending.indexWhere((prompt) => prompt.requestId == requestId);
    if (index < 0) return;
    final prompt = _pending[index];
    setState(() => _pending.removeAt(index));
    _commandIds.remove(requestId);
    if (!mounted) return;
    // The words go back where they came from, unless the person has started
    // typing something else.
    if (_input.text.trim().isEmpty && prompt.text.isNotEmpty) {
      final (:quote, :body) = splitQuote(prompt.text);
      if (quote != null) ref.read(composerQuoteProvider.notifier).set(_quoteKey, quote);
      _input.text = body;
    }
    _toast('发送失败：$message');
  }

  void _toast(String text) {
    if (mounted) showBriefNotice(context, text);
  }

  // ------------------------------------------------------------------ send

  Future<void> _send({SendMode mode = SendMode.now}) async {
    if (_sending) return;
    final typed = _input.text.trim();
    final drafts = List<DraftAttachment>.of(_drafts);
    if (typed.isEmpty && drafts.isEmpty) return;
    // As the native composer says while a turn runs: typed words join it.
    final effective = mode == SendMode.now && _session.isWorking ? SendMode.steer : mode;
    final quote = ref.read(composerQuoteProvider)[_quoteKey];
    final text = quote == null ? typed : withQuote(quote, typed);
    final requestId = 'p${DateTime.now().microsecondsSinceEpoch}';
    setState(() {
      _sending = true;
      _pending.add(
        PendingPrompt(
          requestId: requestId,
          text: typed.isEmpty ? '（附件）' : text,
          time: DateTime.now(),
          mode: effective,
          attachments: drafts,
        ),
      );
      _input.clear();
      _drafts = const [];
    });
    _saveDraft();
    ref.read(composerQuoteProvider.notifier).clear(_quoteKey);
    _focus.requestFocus();
    try {
      final receipt = await widget.client.prompt(
        widget.session.id,
        text,
        mode: switch (effective) {
          SendMode.steer => 'steer',
          SendMode.interrupt => 'interrupt',
          SendMode.queue => 'queue',
          SendMode.now => 'now',
        },
        files: [for (final draft in drafts) (name: draft.name, mediaType: draft.mediaType, bytes: draft.bytes)],
      );
      final commandId = receipt.commandId;
      if (commandId != null) _commandIds[requestId] = commandId;
      if (receipt.waking && mounted) {
        // The computer is starting this task again in its own workspace; the
        // bubble says so until the new turn reaches the transcript.
        setState(() => _session = _session.copyWith(waking: true, status: 'working', live: true));
      }
      Feel.cue(Cue.send);
    } on ClaudeRemoteException catch (error) {
      _failPending(requestId, _promptError(error.code));
    } catch (_) {
      _failPending(requestId, '发送失败，请重试');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  static String _promptError(String code) => switch (code) {
    'not-live' => '这个任务已经不在电脑上运行了',
    'claude-missing' => '电脑上找不到 Claude Code 命令行，没法唤醒这个任务',
    'wake-failed' => '电脑上启动这个任务失败了',
    'no-session' => '电脑上找不到这个任务的记录',
    'empty' => '没有可发送的内容',
    _ => code,
  };

  /// The phone's answer to the question the task is waiting on.
  Future<void> _answerQuestion(List<({String question, List<String> selected, String? custom})> answers) async {
    final question = _session.question;
    if (question == null) return;
    try {
      await widget.client.answer(widget.session.id, question.callId, answers);
      if (!mounted) return;
      // The card stays up with its picks until the transcript settles the
      // question (the read below brings the result); only then does it go.
      unawaited(_load(initial: false));
    } on ClaudeRemoteException catch (error) {
      _toast('回答没有送达（${error.code}）。');
    } catch (_) {
      _toast('回答没有送达，请重试。');
    }
  }

  Future<void> _stop() async {    if (_stopping) return;
    setState(() => _stopping = true);
    try {
      await widget.client.abort(widget.session.id);
    } on ClaudeRemoteException catch (error) {
      _toast(error.code == 'not-live' ? '这个任务已经不在电脑上运行了。' : '停止失败（${error.code}）。');
    } catch (_) {
      _toast('停止失败，请重试。');
    }
    // The turn ending is what clears it; a lost event must not wedge the key.
    Timer(const Duration(seconds: 8), () {
      if (mounted && _stopping) setState(() => _stopping = false);
    });
  }

  /// Long-press on send during a running turn: how the message should land.
  Future<void> _sendOptions() async {
    if (!_session.isWorking) return _send();
    final l10n = context.l10n;
    final mode = await showAppSheet<SendMode>(
      context,
      builder: (sheet) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l10n.chatSendMode),
            SheetGroup(
              margin: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
              children: [
                for (final (mode, icon, title, subtitle) in [
                  (SendMode.steer, AppIcons.steer, l10n.chatSteer, l10n.chatSteerHint),
                  (SendMode.interrupt, AppIcons.interrupt, l10n.chatInterruptAndSend, l10n.chatInterruptHint),
                  (SendMode.queue, AppIcons.queued, l10n.chatQueue, l10n.chatQueueHint),
                ])
                  SettingsTile(
                    tinted: false,
                    chevron: false,
                    icon: icon,
                    title: title,
                    subtitle: subtitle,
                    onTap: () => Navigator.pop(sheet, mode),
                  ),
              ],
            ),
            const SizedBox(height: 20),
          ],
        ),
      ),
    );
    if (mode != null && mounted) await _send(mode: mode);
  }

  Future<void> _withdraw(PendingPrompt prompt) async {
    final commandId = _commandIds[prompt.requestId];
    if (commandId == null) {
      // The bridge has not taken it yet: drop it here and give the words back.
      setState(() {
        _pending.removeWhere((p) => p.requestId == prompt.requestId);
        if (_input.text.trim().isEmpty && prompt.text.isNotEmpty) _input.text = prompt.text;
        if (_drafts.isEmpty && prompt.attachments.isNotEmpty) _drafts = prompt.attachments;
      });
      _saveDraft();
      return;
    }
    try {
      final cancelled = await widget.client.cancel(widget.session.id, commandId);
      if (!mounted) return;
      if (!cancelled) {
        _toast('已经开始发送，无法撤回。');
        return;
      }
      setState(() {
        _pending.removeWhere((p) => p.requestId == prompt.requestId);
        if (_input.text.trim().isEmpty && prompt.text.isNotEmpty) _input.text = prompt.text;
        if (_drafts.isEmpty && prompt.attachments.isNotEmpty) _drafts = prompt.attachments;
      });
      _commandIds.remove(prompt.requestId);
      _saveDraft();
      _focus.requestFocus();
    } on ClaudeRemoteException {
      _toast('撤回失败，请重试。');
    }
  }

  // ------------------------------------------------------------ attachments

  Future<void> _attach() async {
    final room = maxAttachments - _drafts.length;
    final choice = await showPlusPanel(context, files: true, sessionId: null);
    if (choice is! AttachChoice || !mounted) return;
    if (room <= 0) {
      _toast(context.l10n.chatAttachmentLimit(maxAttachments));
      return;
    }
    final picker = ref.read(attachmentPickerProvider);
    final PickedAttachments picked;
    try {
      picked = switch (choice.source) {
        AttachSource.gallery => PickedAttachments(await picker.pickImages(limit: room)),
        AttachSource.camera => PickedAttachments([?await picker.takePhoto()]),
        AttachSource.files => await picker.pickFiles(limit: room, heldBytes: totalAttachmentBytes(_drafts)),
      };
    } catch (_) {
      _toast('读取附件失败。');
      return;
    }
    if (!mounted) return;
    final accepted = <DraftAttachment>[];
    var used = totalAttachmentBytes(_drafts);
    for (final draft in picked.attachments) {
      final problem = attachmentProblem(draft) ?? attachmentBudgetProblem(used, draft);
      if (problem != null) {
        _toast(problem);
        continue;
      }
      if (used + draft.size > claudeMaxUploadBytes) {
        _toast('Claude Remote 一次最多发送 ${formatBytes(claudeMaxUploadBytes)} 附件。');
        continue;
      }
      accepted.add(draft);
      used += draft.size;
    }
    if (accepted.isEmpty) return;
    setState(() => _drafts = [..._drafts, ...accepted]);
    _saveDraft();
    if (picked.problem != null) _toast(picked.problem!);
  }

  void _removeDraft(DraftAttachment draft) {
    setState(() => _drafts = [..._drafts.where((d) => d.id != draft.id)]);
    _saveDraft();
  }

  /// 编辑后重发: the task's history cannot be truncated (Claude Desktop has no
  /// rewind for a running conversation), so the words come back to the
  /// composer and going on appends a new message.
  void _editPrompt(String text) {
    _input.text = text;
    _focus.requestFocus();
    _toast('Claude 会话无法回退已发送的内容，已把原文放回输入框；发送后会作为新消息继续。');
  }

  void _quote(String passage) => ref.read(composerQuoteProvider.notifier).set(_quoteKey, passage);

  // ---------------------------------------------------------------- layout

  void _reportBottomOverflow(ScrollMetrics metrics) {
    if (metrics.axis != Axis.vertical) return;
    final next = (metrics.extentAfter / 24).clamp(0.0, 1.0);
    if ((_bottomScrolled.value - next).abs() < 0.005 && _pendingBottomScrolled == null) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      _pendingBottomScrolled = next;
      if (!_bottomScrolledScheduled) {
        _bottomScrolledScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _bottomScrolledScheduled = false;
          final pending = _pendingBottomScrolled;
          _pendingBottomScrolled = null;
          if (mounted && pending != null && (_bottomScrolled.value - pending).abs() >= 0.005) {
            _bottomScrolled.value = pending;
          }
        });
      }
      return;
    }
    _bottomScrolled.value = next;
  }

  @override
  Widget build(BuildContext context) {
    final working = _session.isWorking;
    final conversation = claudeConversation(_messages, working: working, model: _session.model);
    // Every turn folds into one process row, as Claude Desktop draws them; the
    // turn still running keeps its row open, its clock running and its plan
    // ticking over. (The list is told no turn is open, so the running turn
    // folds too; `_liveTurn` says which row that is.)
    final rows = deriveRows(
      items: conversation.items,
      turns: conversation.turns,
      running: false,
      pending: _pending,
      foldTurns: true,
    );
    final liveTurn = conversation.liveTurn ? conversation.turns.length - 1 : null;
    _liveTurn = liveTurn;
    final headerHeight = ChatHeader.heightOf(context);
    final title = _session.title.trim();
    final status = HeaderStatus(
      claudeRowTone(_session),
      claudeRowStatusLabel(_session),
      spoken: working ? 'Claude 正在工作' : null,
    );
    final quote = ref.watch(composerQuoteProvider.select((quotes) => quotes[_quoteKey]));
    final settings = ref.watch(settingsProvider);
    final screen = Scaffold(
      backgroundColor: Colors.transparent,
      resizeToAvoidBottomInset: true,
      body: CustomMultiChildLayout(
        delegate: _ClaudeChatLayout(_veilHeight),
        children: [
          LayoutId(
            id: _Slot.body,
            child: Padding(
              padding: EdgeInsets.only(top: headerHeight),
              child: MarkdownImageScope(
                sessionId: _session.id,
                baseDir: _session.cwd,
                reader: _imageReader,
                child: _BodyTextScale(
                  child: _ClaudeMessageList(
                  frameKey: _session.id,
                  rows: rows,
                  scrolledUnder: _scrolledUnder,
                  onBottomOverflow: _reportBottomOverflow,
                  scroll: _listScroll,
                  empty: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : EmptyView(
                          icon: AppIcons.chat,
                          title: _error != null ? '连接中断' : '这个任务还没有消息',
                          message: _error ?? '在电脑上的 Claude Desktop 里继续，或在这里发第一条消息。',
                        ),
                  buildRow: _rowWidget,
                ),
                ),
              ),
            ),
          ),
          LayoutId(
            id: _Slot.veilBlur,
            child: IgnorePointer(
              child: ValueListenableBuilder<double>(
                valueListenable: _bottomScrolled,
                builder: (context, t, _) {
                  if (t <= 0) return const SizedBox.shrink();
                  final feather = lerpDouble(
                    _ClaudeChatLayout.bottomRestFeather,
                    _ClaudeChatLayout.bottomFeather,
                    t,
                  )!;
                  return Align(
                    alignment: Alignment.bottomCenter,
                    child: ProgressiveBlur(
                      key: const ValueKey('claude-bottom-progressive-blur'),
                      direction: AxisDirection.down,
                      height: feather + _ClaudeChatLayout.bottomBlurOverlap,
                      maxSigma: 8,
                      intensity: t,
                    ),
                  );
                },
              ),
            ),
          ),
          LayoutId(
            id: _Slot.veil,
            child: ValueListenableBuilder<double>(
              valueListenable: _bottomScrolled,
              builder: (context, t, _) {
                final feather = lerpDouble(
                  _ClaudeChatLayout.bottomRestFeather,
                  _ClaudeChatLayout.bottomFeather,
                  t,
                )!;
                return BackdropVeil(solidHeight: _veilHeight, feather: feather);
              },
            ),
          ),
          LayoutId(
            id: _Slot.header,
            child: ChatHeader(
              scrolledUnder: _scrolledUnder,
              title: title.isEmpty ? 'Claude Desktop' : title,
              status: status,
              detail: _session.project.isEmpty ? null : _session.project,
              onOpenDrawer: widget.embedded ? widget.onMenu : null,
              back: widget.embedded ? null : (label: '返回', onTap: () => Navigator.of(context).maybePop()),
              // 新对话 mirrors the menu key, as in the chat's own header: it
              // leaves this task (the computer keeps running it).
              onNewChat: widget.embedded
                  ? () {
                      // 新对话 opened from this task starts in its workspace.
                      ref.read(claudeNewChatCwdProvider.notifier).set(_session.cwd);
                      ref.read(currentSessionProvider.notifier).select(null);
                    }
                  : null,
              // 顶栏右侧: the model and effort this task runs with, picked from
              // the models this computer has actually run.
              trailing: ClaudeModelChip(
                model: _session.model,
                effort: _session.effort,
                catalog: _catalog,
                grouped: true,
                onSelected: (model, effort) => unawaited(_applySettings(model: model, effort: effort)),
              ),
            ),
          ),
          LayoutId(
            id: _Slot.composer,
            child: SafeArea(
              top: false,
              minimum: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: AppSpace.floatingWidth),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: ErrorBanner(
                              info: true,
                              message: _error!,
                              action: (label: '重试', onPressed: _reconnect),
                            ),
                          ),
                        // 发送框上方的权限选择: Claude Code's own permission mode for
                        // this task.
                        Padding(
                          padding: const EdgeInsets.only(left: 2, bottom: 8),
                          child: Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: ClaudePermissionPill(
                              mode: _session.permission,
                              onSelected: (mode) => unawaited(_applySettings(permission: mode)),
                            ),
                          ),
                        ),
                        if (_session.question case final question?)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: ClaudeQuestionCard(
                              key: ValueKey('claude-question-${question.callId}'),
                              question: question,
                              onAnswer: _answerQuestion,
                            ),
                          ),
                        Composer(
                          controller: _input,
                          focusNode: _focus,
                          groupId: _composerGroup,
                          maxLines: Composer.linesFor(context),
                          hardwareEnterSends: settings.hardwareEnterSends,
                          sendSound: false,
                          // A task the computer is not running is started again
                          // by the next message, so the field stays usable.
                          connected: true,
                          running: working,
                          stopping: _stopping,
                          sessionReady: true,
                          busy: _sending,
                          onSend: () => unawaited(_send()),
                          onSendOptions: () => unawaited(_sendOptions()),
                          onStop: () => unawaited(_stop()),
                          voice: _voice,
                          placeholder: _session.isLive ? '给 Claude 发消息…' : '发消息会在这台电脑上重新启动这个任务',
                          hasAttachments: _drafts.isNotEmpty,
                          leading: TextFieldTapRegion(
                            groupId: _composerGroup,
                            child: AttachButton(onPressed: _attach),
                          ),
                          tray: ComposerTrayStack.maybe(
                            quote: switch (quote) {
                              final quote? => QuoteChip(
                                quote: quote,
                                onRemove: () => ref.read(composerQuoteProvider.notifier).clear(_quoteKey),
                              ),
                              null => null,
                            },
                            attachments: _drafts.isEmpty
                                ? null
                                : ComposerTray(items: _drafts, onRemove: _removeDraft),
                          ),
                          // 发送框内部的右侧的上下文提示.
                          accessory: ClaudeContextRing(
                            tokens: _session.contextTokens,
                            window: _session.contextWindow,
                          ),
                          keyboardInset: MediaQuery.viewInsetsOf(context).bottom,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dshSystemOverlay(Theme.of(context).brightness),
      child: screen,
    );
  }

  static Future<void> _noRespond(ApprovalRequest request, ApprovalDecision decision) async {}

  Widget _rowWidget(ChatRow row) {
    return switch (row) {
      // A message's pictures are drawn as pictures: the transcript only names
      // their path on the computer.
      UserRow(:final item) => UserBubble(
        text: item.text,
        attachments: switch (_imagesBySeq[item.seq]) {
          final images? when images.isNotEmpty => ClaudeMessageImages(
            client: widget.client,
            sessionId: widget.session.id,
            images: images,
          ),
          _ => null,
        },
        onEdit: item.text.isEmpty ? null : () => _editPrompt(item.text),
        onQuote: _quote,
      ),
      PendingRow(:final prompt) => _pendingBubble(prompt),
      AssistantRow(:final item, :final showActions, :final footnote) => DshUiScope(
        sessionId: widget.session.id,
        messageId: item.id,
        state: DshUiState.expired,
        child: AssistantMessage(
          item: item,
          showActions: showActions,
          footnote: footnote == null ? null : TurnFootnote(trace: footnote),
          onQuote: _quote,
        ),
      ),
      TurnFootnoteRow(:final trace) => Bleed(
        horizontal: 8,
        child: Align(alignment: Alignment.centerLeft, child: TurnFootnote(trace: trace)),
      ),
      ToolCallRow(:final item, :final card) => ToolRow(item: item, card: card, onRespond: _noRespond),
      ToolGroupRow(:final tools, :final live) => ToolGroup(tools: tools, live: live, onRespond: _noRespond),
      final TurnProcessRow row => ClaudeTurnProcess(row: row, live: _liveTurn != null && row.trace.turn == _liveTurn),
      NoticeRowData(:final item) => NoticeRow(item: item),
      ChangeCardRow(:final files) => ChangeCard(files: files),
      CommandNoticeRow(:final notice) => CommandRow(notice: notice),
      ArtifactCardRow() || ApprovalRow() || QuestionRow() => const SizedBox.shrink(),
    };
  }

  Widget _pendingBubble(PendingPrompt prompt) {
    final (label, icon) = switch (prompt.mode) {
      SendMode.steer => (context.l10n.chatSteering, AppIcons.steer),
      SendMode.queue => (context.l10n.chatQueued, AppIcons.queued),
      SendMode.interrupt => (context.l10n.chatStoppingTurn, AppIcons.interrupt),
      SendMode.now => (context.l10n.chatSending, AppIcons.queued),
    };
    return UserBubble(
      text: prompt.text,
      attachments: prompt.attachments.isEmpty ? null : SentAttachments.pending(prompt.attachments),
      pendingLabel: label,
      pendingIcon: icon,
      pendingActions: [('撤回', () => unawaited(_withdraw(prompt)))],
    );
  }
}

/// The list's scroll controller, shared with the page (jump to the newest row
/// once the transcript is first read).
class _ScrollHandle {
  ScrollController? controller;

  ScrollPosition? get position {
    final c = controller;
    return c != null && c.hasClients ? c.position : null;
  }

  void jumpToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final p = position;
      if (p == null || !p.hasContentDimensions) return;
      p.jumpTo(p.maxScrollExtent);
    });
  }

  void followSoon() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final p = position;
      if (p == null || !p.hasContentDimensions) return;
      if (p.maxScrollExtent - p.pixels > 0.5) p.jumpTo(p.maxScrollExtent);
    });
  }
}

class _ClaudeMessageList extends StatefulWidget {
  const _ClaudeMessageList({
    required this.frameKey,
    required this.rows,
    required this.scrolledUnder,
    required this.onBottomOverflow,
    required this.scroll,
    required this.empty,
    required this.buildRow,
  });

  final String frameKey;
  final List<ChatRow> rows;
  final ValueNotifier<double> scrolledUnder;
  final ValueChanged<ScrollMetrics> onBottomOverflow;
  final _ScrollHandle scroll;
  final Widget empty;
  final Widget Function(ChatRow row) buildRow;

  @override
  State<_ClaudeMessageList> createState() => _ClaudeMessageListState();
}

class _ClaudeMessageListState extends State<_ClaudeMessageList> {
  final _controller = ScrollController();
  bool _pinned = true;
  bool _showJump = false;
  late final _physics = _FollowPhysics(() => _pinned);
  Map<String, int> _indices = const {};

  @override
  void initState() {
    super.initState();
    widget.scroll.controller = _controller;
  }

  @override
  void didUpdateWidget(_ClaudeMessageList old) {
    super.didUpdateWidget(old);
    if (old.frameKey != widget.frameKey) {
      _pinned = true;
      _showJump = false;
    }
  }

  @override
  void dispose() {
    if (widget.scroll.controller == _controller) widget.scroll.controller = null;
    _controller.dispose();
    super.dispose();
  }

  bool _onScroll(ScrollNotification n) {
    if (n.depth != 0) return false;
    final m = n.metrics;
    widget.scrolledUnder.value = ((m.pixels - m.minScrollExtent) / 24).clamp(0.0, 1.0);
    widget.onBottomOverflow(m);
    if (n is ScrollUpdateNotification && n.dragDetails != null) {
      _pinned = m.maxScrollExtent - m.pixels < 48;
    } else if (n is ScrollEndNotification) {
      _pinned = m.maxScrollExtent - m.pixels < 48;
    }
    final show = !_pinned;
    if (show != _showJump) setState(() => _showJump = show);
    return false;
  }

  void _jump() {
    _pinned = true;
    setState(() => _showJump = false);
    _controller.animateTo(
      _controller.position.maxScrollExtent,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    _indices = {for (var i = rows.length - 1; i >= 0; i--) rows[i].key: i};
    const top = AppSpace.sm;
    final list = NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) {
        if (n.depth == 0) widget.onBottomOverflow(n.metrics);
        return false;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScroll,
        child: rows.isEmpty
            ? widget.empty
            : CustomScrollView(
                controller: _controller,
                physics: _physics,
                slivers: [
                  SliverToBoxAdapter(child: SizedBox(height: top)),
                  SliverList(
                    delegate: SliverChildBuilderDelegate(
                      (context, i) => KeyedSubtree(key: ValueKey<String>(rows[i].key), child: _buildRow(rows, i)),
                      childCount: rows.length,
                      findChildIndexCallback: (key) => key is ValueKey<String> ? _indices[key.value] : null,
                    ),
                  ),
                  const SliverToBoxAdapter(child: SizedBox(height: _ClaudeChatLayout.overlap + AppSpace.sm)),
                ],
              ),
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) => Stack(
        children: [
          Positioned.fill(child: list),
          Positioned(
            right: math.max(0.0, (constraints.maxWidth - AppSpace.readingWidth) / 2) + AppSpace.floatInset,
            bottom: _ClaudeChatLayout.overlap + 12,
            child: IgnorePointer(
              ignoring: !_showJump,
              child: AnimatedOpacity(
                opacity: _showJump ? 1 : 0,
                duration: AppMotion.of(context, AppMotion.quick),
                child: SizedBox.square(
                  dimension: 44,
                  child: GlassSurface(
                    tier: GlassTier.chrome,
                    blur: false,
                    circle: true,
                    onTap: _jump,
                    child: Center(
                      child: Icon(
                        AppIcons.scrollToBottom,
                        size: 22,
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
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

  Widget _buildRow(List<ChatRow> rows, int index) {
    final row = rows[index];
    final previous = index > 0 ? rows[index - 1] : null;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: AppSpace.readingWidth),
        child: Container(
          width: double.infinity,
          padding: EdgeInsets.fromLTRB(AppSpace.gutter, replayGapBefore(row, previous), AppSpace.gutter, 0),
          child: widget.buildRow(row),
        ),
      ),
    );
  }
}

/// Keeps the newest row in view while it grows, in the same layout pass.
class _FollowPhysics extends ScrollPhysics {
  const _FollowPhysics(this.follows, {super.parent});

  final bool Function() follows;

  @override
  _FollowPhysics applyTo(ScrollPhysics? ancestor) => _FollowPhysics(follows, parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final adjusted = super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
    if (isScrolling || velocity != 0 || !follows()) return adjusted;
    return newPosition.maxScrollExtent;
  }
}

/// The chat's own text scale on top of the system's.
class _BodyTextScale extends ConsumerWidget {
  const _BodyTextScale({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final factor = ref.watch(settingsProvider.select((s) => s.chatTextScale));
    if (factor == 1.0) return child;
    final media = MediaQuery.of(context);
    return MediaQuery(
      data: media.copyWith(textScaler: _ChatScaler(media.textScaler, factor)),
      child: child,
    );
  }
}

class _ChatScaler extends TextScaler {
  const _ChatScaler(this.base, this.factor);
  final TextScaler base;
  final double factor;

  @override
  double scale(double fontSize) => base.scale(fontSize) * factor;

  @override
  double get textScaleFactor => scale(1);

  @override
  bool operator ==(Object other) => other is _ChatScaler && other.base == base && other.factor == factor;

  @override
  int get hashCode => Object.hash(base, factor);
}

enum _Slot { body, veilBlur, veil, header, composer }

class _ClaudeChatLayout extends MultiChildLayoutDelegate {
  _ClaudeChatLayout(this.veilHeight);

  /// How far the list reaches below the composer's top edge.
  static const overlap = 12.0;
  static const bottomRestFeather = 20.0;
  static const bottomFeather = 44.0;
  static const bottomBlurOverlap = 6.0;

  final ValueNotifier<double> veilHeight;

  @override
  void performLayout(Size size) {
    final width = size.width;
    final along = BoxConstraints(minWidth: width, maxWidth: width);
    final composer = layoutChild(_Slot.composer, along);
    final top = size.height - composer.height;
    positionChild(_Slot.composer, Offset(0, top));
    final bodyOverlap = math.min(overlap, composer.height);
    veilHeight.value = math.max(0.0, composer.height - bodyOverlap);

    layoutChild(_Slot.body, BoxConstraints.tight(Size(width, math.max(0, top + bodyOverlap))));
    positionChild(_Slot.body, Offset.zero);
    layoutChild(_Slot.veilBlur, BoxConstraints.tight(Size(width, bottomFeather + bottomBlurOverlap)));
    positionChild(
      _Slot.veilBlur,
      Offset(
        0,
        size.height - math.max(0.0, veilHeight.value - bottomBlurOverlap) - bottomFeather - bottomBlurOverlap,
      ),
    );
    layoutChild(_Slot.veil, BoxConstraints.tight(size));
    positionChild(_Slot.veil, Offset.zero);
    layoutChild(_Slot.header, along);
    positionChild(_Slot.header, Offset.zero);
  }

  @override
  bool shouldRelayout(_ClaudeChatLayout oldDelegate) => oldDelegate.veilHeight != veilHeight;
}
