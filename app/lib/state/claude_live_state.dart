// The live side of one paired Claude Desktop computer: the connection, its
// tasks, and the pushes that keep both the native drawer and the open
// conversation current. A Claude host is a host like any other to the home;
// only the transport differs.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show SessionProjections, SessionSummary;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../remote/claude/claude_remote_client.dart';
import 'claude_remote_state.dart';

class ClaudeLiveState {
  const ClaudeLiveState({
    required this.host,
    required this.client,
    required this.sessions,
    this.initialId,
    this.phase = 'online',
    this.error,
  });

  final ClaudeRemoteHost host;
  final ClaudeRemoteClient client;
  final List<ClaudeRemoteSession> sessions;

  /// The task the home opens on first connect (live first, else newest).
  final String? initialId;
  final String phase;
  final String? error;

  bool get online => phase == 'online';

  ClaudeRemoteSession? byId(String? id) {
    if (id == null) return null;
    for (final session in sessions) {
      if (session.id == id) return session;
    }
    return null;
  }

  ClaudeLiveState copyWith({
    List<ClaudeRemoteSession>? sessions,
    String? phase,
    String? Function()? error,
  }) => ClaudeLiveState(
    host: host,
    client: client,
    sessions: sessions ?? this.sessions,
    initialId: initialId,
    phase: phase ?? this.phase,
    error: error != null ? error() : this.error,
  );
}

/// The native session row for a Claude task: the drawer renders it like any
/// other conversation of the active host.
SessionSummary claudeSessionSummary(ClaudeRemoteSession session) => SessionSummary(
  sessionId: session.id,
  updatedAt: DateTime.fromMillisecondsSinceEpoch(session.updatedAt),
  running: session.status == 'working',
  blank: false,
  agentAvailable: session.live,
  cwd: session.project.isEmpty ? null : session.project,
  projections: SessionProjections(0, {if (session.title.isNotEmpty) 'title': session.title}),
);

class ClaudeLiveController extends AsyncNotifier<ClaudeLiveState> {
  ClaudeLiveController(this.hostId);

  final String hostId;
  ClaudeRemoteClient? _client;
  StreamSubscription<Map<String, dynamic>>? _events;
  Timer? _timer;
  bool _refreshing = false;
  DateTime _lastRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  Future<ClaudeLiveState> build() async {
    final hosts = await ref.watch(claudeRemoteHostsProvider.future);
    ClaudeRemoteHost? paired;
    for (final candidate in hosts) {
      if (candidate.id == hostId) {
        paired = candidate;
        break;
      }
    }
    if (paired == null) throw ClaudeRemoteException('host-missing');
    final token = await ref.read(claudeRemoteHostsProvider.notifier).tokenFor(paired);
    if (token == null || token.isEmpty) throw ClaudeRemoteException('unauthorized');
    final client = await ClaudeRemoteClient.connect(addresses: paired.addresses, port: paired.port, token: token);
    _client = client;
    ref.onDispose(() {
      _timer?.cancel();
      unawaited(_events?.cancel());
      unawaited(client.dispose());
    });
    _events = client.events.listen(_onEvent);
    var sessions = const <ClaudeRemoteSession>[];
    try {
      sessions = await client.sessions();
    } on ClaudeRemoteException catch (error) {
      // A cold transcript folder can outlast the request timeout; the timer
      // reads again while the home already shows its shell.
      if (error.code != 'timeout') rethrow;
    }
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => unawaited(refresh()));
    String? initial;
    for (final session in sessions) {
      if (session.live) {
        initial = session.id;
        break;
      }
    }
    initial ??= sessions.isEmpty ? null : sessions.first.id;
    return ClaudeLiveState(host: paired, client: client, sessions: sessions, initialId: initial);
  }

  void _onEvent(Map<String, dynamic> event) {
    final current = state.value;
    if (current == null) return;
    final name = event['event'];
    final data = (event['data'] as Map?)?.cast<String, dynamic>();
    if (name == 'session.status' && data != null) {
      final index = current.sessions.indexWhere((session) => session.id == data['sessionId']);
      if (index >= 0) {
        final sessions = [...current.sessions];
        sessions[index] = sessions[index].copyWith(
          status: data['status'] as String? ?? 'offline',
          live: data['status'] != 'offline',
          currentTool: data['currentTool'] as String? ?? '',
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
        state = AsyncData(current.copyWith(sessions: sessions));
      } else {
        _scheduleRefresh();
      }
      return;
    }
    if (name == 'sessions.changed' || name == 'session.message') _scheduleRefresh();
  }

  void _scheduleRefresh() {
    if (!ref.mounted || DateTime.now().difference(_lastRefresh) < const Duration(milliseconds: 900)) return;
    unawaited(refresh());
  }

  Future<void> refresh() async {
    final client = _client;
    final current = state.value;
    if (client == null || current == null || _refreshing) return;
    _refreshing = true;
    _lastRefresh = DateTime.now();
    try {
      final sessions = await client.sessions();
      if (!ref.mounted) return;
      state = AsyncData(current.copyWith(sessions: sessions, phase: 'online', error: () => null));
    } on ClaudeRemoteException catch (error) {
      if (!ref.mounted || error.code == 'timeout') return;
      state = AsyncData(current.copyWith(phase: 'error', error: () => error.code));
      _timer?.cancel();
    } catch (_) {
      // A timeout is a hiccup; the next tick tries again.
    } finally {
      _refreshing = false;
    }
  }

  /// The drawer's refresh button: connect again if the first read failed.
  void retry() => ref.invalidateSelf();

  /// Takes a task out of the computer's archive (the archived list's 恢复).
  Future<void> unarchive(String sessionId) async {
    final client = _client;
    if (client == null) return;
    await client.archive(sessionId, archived: false);
    await refresh();
  }
}

final claudeLiveProvider = AsyncNotifierProvider.autoDispose.family<ClaudeLiveController, ClaudeLiveState, String>(
  ClaudeLiveController.new,
);

/// The workspace (cwd) the next Claude 新对话 starts in: set when it is opened
/// from a task (that task's workspace), kept while the new-task screen is up.
class ClaudeNewChatCwd extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? value) => state = value;
}

final claudeNewChatCwdProvider = NotifierProvider<ClaudeNewChatCwd, String?>(ClaudeNewChatCwd.new);
