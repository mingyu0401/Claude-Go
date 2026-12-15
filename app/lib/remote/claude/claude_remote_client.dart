// Claude Remote, LAN mode: pairing and a small JSON-line protocol with the
// Claude Remote bridge the Claude Desktop plugin runs on this computer.
//
// Nothing here leaves the local network: discovery is a UDP broadcast, the
// connection is a plain TCP socket to a private address, and the token is the
// one the computer handed the phone at pairing time.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const claudeRemoteDefaultPort = 43117;
const _udpPort = 43119;

class ClaudeRemoteException implements Exception {
  ClaudeRemoteException(this.code);

  final String code;

  @override
  String toString() => code;
}

/// A computer paired with this phone. [token] lives in the SecretStore.
class ClaudeRemoteHost {
  const ClaudeRemoteHost({
    required this.id,
    required this.name,
    required this.addresses,
    required this.port,
    required this.deviceId,
    required this.pairedAt,
  });

  final String id;
  final String name;
  final List<String> addresses;
  final int port;
  final String deviceId;
  final int pairedAt;

  String get address => addresses.isEmpty ? '' : addresses.first;
  String get label => address.isEmpty ? name : '$name · $address:$port';

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'addresses': addresses,
    'port': port,
    'deviceId': deviceId,
    'pairedAt': pairedAt,
  };

  static ClaudeRemoteHost? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    if (id is! String || id.isEmpty || name is! String) return null;
    final addresses = (raw['addresses'] as List?)?.whereType<String>().toList() ?? const <String>[];
    final port = raw['port'] is int ? raw['port'] as int : claudeRemoteDefaultPort;
    return ClaudeRemoteHost(
      id: id,
      name: name,
      addresses: addresses,
      port: port,
      deviceId: raw['deviceId'] is String ? raw['deviceId'] as String : '',
      pairedAt: raw['pairedAt'] is int ? raw['pairedAt'] as int : 0,
    );
  }
}

class ClaudeRemoteSession {
  const ClaudeRemoteSession({
    required this.id,
    required this.title,
    required this.project,
    required this.cwd,
    required this.model,
    required this.status,
    this.effort = '',
    required this.live,
    required this.currentTool,
    required this.updatedAt,
    required this.messageCount,
    required this.preview,
    required this.lastRole,
    this.waking = false,
    this.archived = false,
    this.pinned = false,
    this.permission = '',
    this.question,
    this.contextTokens = 0,
    this.contextWindow = 0,
  });

  final String id;
  final String title;
  final String project;
  final String cwd;
  final String model;

  /// The reasoning effort this task runs with (`low`, `high`, `max`); empty
  /// when the computer does not say.
  final String effort;
  final String status; // working | idle | offline
  final bool live;
  final String currentTool;
  final int updatedAt;
  final int messageCount;
  final String preview;
  final String lastRole;

  /// The computer is starting this task again because the phone wrote to it;
  /// the rows say 唤醒中 instead of 未运行 meanwhile.
  final bool waking;

  /// Filed away in the drawer (the phone's own archive; Claude Code has none).
  final bool archived;
  final bool pinned;

  /// The permission mode this task runs under (`auto`, `default`,
  /// `acceptEdits`, `plan`, `bypassPermissions`), as the computer has it.
  final String permission;

  /// What the model holds in context and the window it is measured against.
  final int contextTokens;
  final int contextWindow;

  /// An AskUserQuestion the task is waiting on (null: none).
  final ClaudeRemoteQuestion? question;

  bool get isWorking => live && status == 'working';
  bool get isLive => live;

  double? get contextFraction =>
      contextWindow > 0 && contextTokens > 0 ? (contextTokens / contextWindow).clamp(0.0, 1.0) : null;

  ClaudeRemoteSession copyWith({
    String? status,
    bool? live,
    String? currentTool,
    int? updatedAt,
    String? title,
    String? model,
    String? effort,
    bool? waking,
    bool? archived,
    bool? pinned,
    String? permission,
    ClaudeRemoteQuestion? question,
    bool clearQuestion = false,
    int? contextTokens,
    int? contextWindow,
  }) => ClaudeRemoteSession(
    id: id,
    title: title ?? this.title,
    project: project,
    cwd: cwd,
    model: model ?? this.model,
    effort: effort ?? this.effort,
    status: status ?? this.status,
    live: live ?? this.live,
    currentTool: currentTool ?? this.currentTool,
    updatedAt: updatedAt ?? this.updatedAt,
    messageCount: messageCount,
    preview: preview,
    lastRole: lastRole,
    waking: waking ?? this.waking,
    archived: archived ?? this.archived,
    pinned: pinned ?? this.pinned,
    permission: permission ?? this.permission,
    question: clearQuestion ? null : (question ?? this.question),
    contextTokens: contextTokens ?? this.contextTokens,
    contextWindow: contextWindow ?? this.contextWindow,
  );

  static ClaudeRemoteSession fromJson(Map<String, dynamic> raw) => ClaudeRemoteSession(
    id: raw['id'] as String? ?? '',
    title: raw['title'] as String? ?? '',
    project: raw['project'] as String? ?? '',
    cwd: raw['cwd'] as String? ?? '',
    model: raw['model'] as String? ?? '',
    effort: raw['effort'] as String? ?? '',
    status: raw['status'] as String? ?? 'offline',
    live: raw['live'] == true,
    currentTool: raw['currentTool'] as String? ?? '',
    updatedAt: (raw['updatedAt'] as num?)?.toInt() ?? 0,
    messageCount: (raw['messageCount'] as num?)?.toInt() ?? 0,
    preview: raw['preview'] as String? ?? '',
    lastRole: raw['lastRole'] as String? ?? '',
    waking: raw['waking'] == true,
    archived: raw['archived'] == true,
    pinned: raw['pinned'] == true,
    permission: raw['permission'] as String? ?? '',
    question: ClaudeRemoteQuestion.fromJson(raw['question']),
    contextTokens: (raw['contextTokens'] as num?)?.toInt() ?? 0,
    contextWindow: (raw['contextWindow'] as num?)?.toInt() ?? 0,
  );
}

/// One picture a message carries: [path] on the computer (the phone reads its
/// bytes through the bridge), or a URL the transcript already pointed at.
class ClaudeRemoteImage {
  const ClaudeRemoteImage({this.path = '', this.url = '', this.mediaType = 'image/png'});

  final String path;
  final String url;
  final String mediaType;

  static ClaudeRemoteImage? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final path = raw['media'] as String? ?? '';
    final url = raw['url'] as String? ?? '';
    if (path.isEmpty && url.isEmpty) return null;
    return ClaudeRemoteImage(path: path, url: url, mediaType: raw['mediaType'] as String? ?? 'image/png');
  }
}

class ClaudeRemoteMessage {
  const ClaudeRemoteMessage({
    required this.seq,
    required this.role,
    required this.text,
    required this.tool,
    required this.toolUseId,
    required this.input,
    required this.result,
    required this.isError,
    required this.at,
    this.model = '',
    this.images = const [],
  });

  final int seq;
  final String role; // user | assistant | tool | system
  final String text;
  final String tool;
  final String toolUseId;
  final String input;
  final String result;
  final bool isError;
  final int at;

  /// The model that produced an assistant block (the header's model picker
  /// starts from what the task actually ran).
  final String model;
  final List<ClaudeRemoteImage> images;

  static ClaudeRemoteMessage fromJson(Map<String, dynamic> raw) => ClaudeRemoteMessage(
    seq: (raw['seq'] as num?)?.toInt() ?? 0,
    role: raw['role'] as String? ?? 'assistant',
    text: raw['text'] as String? ?? '',
    tool: raw['tool'] as String? ?? '',
    toolUseId: raw['toolUseId'] as String? ?? '',
    input: raw['input'] as String? ?? '',
    result: raw['result'] as String? ?? '',
    isError: raw['isError'] == true,
    at: (raw['at'] as num?)?.toInt() ?? 0,
    model: raw['model'] as String? ?? '',
    images: [
      for (final image in (raw['images'] as List?) ?? const []) ?ClaudeRemoteImage.fromJson(image),
    ],
  );
}

/// One model the computer has run, for the header's picker.
class ClaudeRemoteModel {
  const ClaudeRemoteModel({required this.id, this.sessions = 0, this.name = '', this.levels = const []});

  final String id;
  final int sessions;

  /// The reasoning efforts the gateway offers for this model (`low`, `high`,
  /// `max`, ...); empty when the model takes none or the gateway doesn't say.
  final List<String> levels;

  /// The gateway's own wording for the model ("ds4.1f 400K · routing group");
  /// empty when the model is only known from a transcript.
  final String name;

  /// What the picker shows: the gateway's name when it has one, else the id
  /// without the parts that only the wire cares about
  /// (`mythos-magpie-1505138152[1m]` → `magpie-1505138152`).
  String get label {
    if (name.isNotEmpty) return name;
    var short = id;
    final bracket = short.indexOf('[');
    if (bracket > 0) short = short.substring(0, bracket);
    final slash = short.lastIndexOf('/');
    if (slash >= 0) short = short.substring(slash + 1);
    return short;
  }
}

/// One question an AskUserQuestion call asks, and whether the phone can answer
/// it (the plugin parked the call for this phone) or only watch it.
class ClaudeRemoteQuestion {
  const ClaudeRemoteQuestion({
    required this.callId,
    required this.at,
    required this.askable,
    required this.questions,
  });

  final String callId;
  final int at;

  /// The plugin is waiting on this phone's answer.
  final bool askable;
  final List<ClaudeRemoteQuestionItem> questions;

  static ClaudeRemoteQuestion? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final callId = raw['callId'];
    if (callId is! String || callId.isEmpty) return null;
    return ClaudeRemoteQuestion(
      callId: callId,
      at: (raw['at'] as num?)?.toInt() ?? 0,
      askable: raw['askable'] == true,
      questions: [
        for (final item in (raw['questions'] as List?) ?? const [])
          if (item is Map) ?ClaudeRemoteQuestionItem.fromJson(item.cast<String, dynamic>()),
      ],
    );
  }
}

class ClaudeRemoteQuestionItem {
  const ClaudeRemoteQuestionItem({
    required this.question,
    this.header = '',
    this.multiSelect = false,
    this.options = const [],
  });

  final String question;
  final String header;
  final bool multiSelect;
  final List<ClaudeRemoteQuestionOption> options;

  static ClaudeRemoteQuestionItem? fromJson(Map<String, dynamic> raw) {
    final question = raw['question'];
    if (question is! String || question.trim().isEmpty) return null;
    return ClaudeRemoteQuestionItem(
      question: question,
      header: raw['header'] as String? ?? '',
      multiSelect: raw['multiSelect'] == true,
      options: [
        for (final option in (raw['options'] as List?) ?? const [])
          if (option is Map && option['label'] is String)
            ClaudeRemoteQuestionOption(
              label: option['label'] as String,
              description: option['description'] is String ? option['description'] as String : null,
            ),
      ],
    );
  }
}

class ClaudeRemoteQuestionOption {
  const ClaudeRemoteQuestionOption({required this.label, this.description});

  final String label;
  final String? description;
}

class ClaudeRemoteCatalog {
  const ClaudeRemoteCatalog({required this.models, required this.preferred, this.effort = '', required this.window});

  final List<ClaudeRemoteModel> models;
  final String preferred;

  /// The reasoning effort that goes with [preferred] on this computer.
  final String effort;
  final int window;

  ClaudeRemoteModel? modelById(String id) {
    for (final model in models) {
      if (model.id == id) return model;
    }
    return null;
  }
}

/// What the bridge did with a prompt: the id to cancel it by, and whether the
/// task had to be started again on the computer first.
class ClaudePromptReceipt {
  const ClaudePromptReceipt({this.commandId, this.waking = false});

  final String? commandId;
  final bool waking;
}

class ClaudeDiscoveryResult {
  const ClaudeDiscoveryResult({
    required this.id,
    required this.name,
    required this.addresses,
    required this.port,
  });

  final String id;
  final String name;
  final List<String> addresses;
  final int port;
}

/// Broadcasts on the LAN and collects the Claude Remote bridges that answer.
Future<List<ClaudeDiscoveryResult>> discoverClaudeRemoteHosts({
  Duration timeout = const Duration(seconds: 2),
}) async {
  final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  final found = <String, ClaudeDiscoveryResult>{};
  try {
    socket.broadcastEnabled = true;
    final payload = Uint8List.fromList(
      utf8.encode(jsonEncode({'service': 'claude-remote', 'method': 'discover'})),
    );
    void send() {
      try {
        socket.send(payload, InternetAddress('255.255.255.255'), _udpPort);
      } catch (_) {}
      for (final interface in _interfaces) {
        try {
          socket.send(payload, interface, _udpPort);
        } catch (_) {}
      }
    }

    _interfaces
      ..clear()
      ..addAll(await _broadcastAddresses());
    send();
    final timer = Timer.periodic(const Duration(milliseconds: 350), (_) => send());
    final done = Completer<void>();
    final subscription = socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = socket.receive();
      if (datagram == null) return;
      try {
        final value = jsonDecode(utf8.decode(datagram.data));
        if (value is! Map || value['service'] != 'claude-remote') return;
        final host = value['host'];
        if (host is! Map) return;
        final id = host['id'] as String? ?? '';
        if (id.isEmpty) return;
        final addresses = <String>[];
        for (final entry in (host['addresses'] as List?) ?? const []) {
          if (entry is Map && entry['address'] is String) {
            addresses.add(entry['address'] as String);
          }
        }
        final port = host['port'] is int ? host['port'] as int : claudeRemoteDefaultPort;
        // The datagram's source address is the one this phone can actually
        // reach, which matters on a laptop with a hotspot and several virtual
        // adapters: try it before the rest.
        final source = datagram.address.address;
        final ordered = [source, ...addresses.where((address) => address != source)];
        found[id] = ClaudeDiscoveryResult(id: id, name: host['name'] as String? ?? 'Claude Desktop', addresses: ordered, port: port);
      } catch (_) {}
    });
    Timer(timeout, () {
      if (!done.isCompleted) done.complete();
    });
    await done.future;
    timer.cancel();
    await subscription.cancel();
    return found.values.toList();
  } finally {
    socket.close();
  }
}

final List<InternetAddress> _interfaces = [];

Future<List<InternetAddress>> _broadcastAddresses() async {
  final out = <InternetAddress>[];
  try {
    for (final interface in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final address in interface.addresses) {
        final parts = address.rawAddress;
        if (parts.length != 4) continue;
        // A /24 broadcast covers the usual home and office LANs; discovery also
        // reaches the bridge through the limited broadcast above.
        out.add(InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'));
      }
    }
  } catch (_) {}
  return out;
}

class ClaudePairTarget {
  const ClaudePairTarget({required this.addresses, required this.port, required this.code, this.name});

  final List<String> addresses;
  final int port;
  final String code;
  final String? name;

  String get address => addresses.isEmpty ? '' : addresses.first;

  static ClaudePairTarget? parseQr(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme != 'clauderemote' || uri.host != 'pair') return null;
    final host = uri.queryParameters['host'];
    final code = uri.queryParameters['code'];
    if (host == null || host.isEmpty || code == null || code.isEmpty) return null;
    final port = int.tryParse(uri.queryParameters['port'] ?? '') ?? claudeRemoteDefaultPort;
    final rest = (uri.queryParameters['addresses'] ?? '')
        .split(',')
        .map((address) => address.trim())
        .where((address) => address.isNotEmpty);
    return ClaudePairTarget(
      addresses: [host, ...rest.where((address) => address != host)],
      port: port,
      code: code,
      name: uri.queryParameters['name'],
    );
  }
}

/// The live connection to one computer. Requests are JSON lines with an id;
/// the bridge also pushes events (session status, new messages) on the same
/// socket.
class ClaudeRemoteClient {
  ClaudeRemoteClient._(this._socket) {
    _subscription = _socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .listen(
          _onData,
          onError: (_) => _close(ClaudeRemoteException('connection-lost')),
          onDone: () => _close(ClaudeRemoteException('connection-closed')),
        );
  }

  final Socket _socket;
  late final StreamSubscription<String> _subscription;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final StreamController<Map<String, dynamic>> _events = StreamController<Map<String, dynamic>>.broadcast();
  int _nextId = 0;
  String _buffer = '';
  bool _closed = false;
  Map<String, dynamic> hostInfo = const {};
  Map<String, dynamic> deviceInfo = const {};

  Stream<Map<String, dynamic>> get events => _events.stream;
  bool get isClosed => _closed;

  static Future<ClaudeRemoteClient> connect({
    required List<String> addresses,
    required int port,
    required String token,
  }) async {
    Object? lastError;
    for (final address in addresses) {
      try {
        final socket = await Socket.connect(address, port, timeout: const Duration(seconds: 4));
        socket.setOption(SocketOption.tcpNoDelay, true);
        final client = ClaudeRemoteClient._(socket);
        try {
          final hello = await client.call('hello', {'token': token});
          client.hostInfo = (hello['host'] as Map?)?.cast<String, dynamic>() ?? const {};
          client.deviceInfo = (hello['device'] as Map?)?.cast<String, dynamic>() ?? const {};
          return client;
        } catch (_) {
          await client.dispose();
          rethrow;
        }
      } catch (error) {
        lastError = error;
      }
    }
    throw ClaudeRemoteException(lastError is ClaudeRemoteException ? lastError.code : 'unreachable');
  }

  void _onData(String text) {
    _buffer += text;
    var index = _buffer.indexOf('\n');
    while (index >= 0) {
      final line = _buffer.substring(0, index);
      _buffer = _buffer.substring(index + 1);
      if (line.trim().isNotEmpty) _onLine(line);
      index = _buffer.indexOf('\n');
    }
  }

  void _onLine(String line) {
    Map<String, dynamic> value;
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map) return;
      value = decoded.cast<String, dynamic>();
    } catch (_) {
      return;
    }
    final id = value['id'];
    if (id is num) {
      final completer = _pending.remove(id.toInt());
      if (completer == null) return;
      if (value['ok'] == true) {
        completer.complete((value['result'] as Map?)?.cast<String, dynamic>() ?? const {});
      } else {
        completer.completeError(ClaudeRemoteException(value['error'] as String? ?? 'request-failed'));
      }
      return;
    }
    if (value['event'] is String) {
      _events.add(value);
    }
  }

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic>? params,
    Duration timeout = const Duration(seconds: 15),
  ]) {
    if (_closed) return Future.error(ClaudeRemoteException('connection-closed'));
    final id = ++_nextId;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    try {
      _socket.write('${jsonEncode({'id': id, 'method': method, 'params': params ?? const {}})}\n');
    } catch (_) {
      _pending.remove(id);
      return Future.error(ClaudeRemoteException('connection-closed'));
    }
    return completer.future.timeout(timeout, onTimeout: () {
      _pending.remove(id);
      throw ClaudeRemoteException('timeout');
    });
  }

  Future<List<ClaudeRemoteSession>> sessions() async {
    final result = await call('sessions.list');
    return ((result['sessions'] as List?) ?? const [])
        .whereType<Map>()
        .map((raw) => ClaudeRemoteSession.fromJson(raw.cast<String, dynamic>()))
        .where((session) => session.id.isNotEmpty)
        .toList();
  }

  Future<({List<ClaudeRemoteMessage> messages, bool truncated, ClaudeRemoteSession? session})> sessionMessages(
    String sessionId, {
    int from = 0,
    int limit = 300,
  }) async {
    final result = await call('session.get', {'sessionId': sessionId, 'from': from, 'limit': limit});
    final messages = ((result['messages'] as List?) ?? const [])
        .whereType<Map>()
        .map((raw) => ClaudeRemoteMessage.fromJson(raw.cast<String, dynamic>()))
        .where((message) => message.seq > 0)
        .toList();
    final session = (result['session'] as Map?)?.cast<String, dynamic>();
    return (
      messages: messages,
      truncated: result['truncated'] == true,
      session: session == null ? null : ClaudeRemoteSession.fromJson(session),
    );
  }

  /// Sends [text] into the task, waiting for its turn if one runs, steering
  /// into it, or stopping it first. Returns the bridge's command id.
  ///
  /// A task the computer no longer has loaded is started again there
  /// (`claude --resume`, its own workspace) and the prompt becomes its first
  /// message; [ClaudePromptReceipt.waking] says so.
  ///
  /// [files] travel as base64; the bridge saves them on the computer and the
  /// prompt names their paths (Claude reads them with its Read tool).
  Future<ClaudePromptReceipt> prompt(
    String sessionId,
    String text, {
    String mode = 'now',
    List<({String name, String? mediaType, Uint8List bytes})> files = const [],
  }) async {
    final result = await call(
      'session.prompt',
      {
        'sessionId': sessionId,
        'text': text,
        'mode': mode,
        if (files.isNotEmpty)
          'files': [
            for (final file in files)
              {
                'name': file.name,
                'mediaType': file.mediaType ?? 'application/octet-stream',
                'data': base64Encode(file.bytes),
              },
          ],
      },
      // An uploaded photo travels with the request; a slow LAN still makes it.
      files.isEmpty ? const Duration(seconds: 15) : const Duration(seconds: 90),
    );
    final commandId = result['commandId'];
    return ClaudePromptReceipt(
      commandId: commandId is String && commandId.isNotEmpty ? commandId : null,
      waking: result['waking'] == true,
    );
  }

  /// Starts a task that does not exist yet, in [cwd], with [text] as its first
  /// message. The bridge hands back the id the CLI wrote the transcript under.
  Future<String> create({
    required String text,
    String cwd = '',
    String model = '',
    String effort = '',
    String permission = '',
    List<({String name, String? mediaType, Uint8List bytes})> files = const [],
  }) async {
    final result = await call(
      'session.create',
      {
        'text': text,
        'cwd': cwd,
        if (model.isNotEmpty) 'model': model,
        if (effort.isNotEmpty) 'effort': effort,
        if (permission.isNotEmpty) 'permission': permission,
        if (files.isNotEmpty)
          'files': [
            for (final file in files)
              {
                'name': file.name,
                'mediaType': file.mediaType ?? 'application/octet-stream',
                'data': base64Encode(file.bytes),
              },
          ],
      },
      const Duration(seconds: 30),
    );
    return result['sessionId'] as String? ?? '';
  }

  /// The models this computer can run (its gateway's catalogue, plus what its
  /// transcripts show), and the window it compacts at.
  Future<ClaudeRemoteCatalog> models() async {
    final result = await call('models.list');
    return ClaudeRemoteCatalog(
      models: [
        for (final raw in (result['models'] as List?) ?? const [])
          if (raw is Map && raw['id'] is String)
            ClaudeRemoteModel(
              id: raw['id'] as String,
              sessions: (raw['sessions'] as num?)?.toInt() ?? 0,
              name: raw['label'] as String? ?? '',
              levels: [
                for (final level in (raw['levels'] as List?) ?? const [])
                  if (level is String && level.isNotEmpty) level,
              ],
            ),
      ],
      preferred: result['preferred'] as String? ?? '',
      effort: result['effort'] as String? ?? '',
      window: (result['window'] as num?)?.toInt() ?? 0,
    );
  }

  /// The model, reasoning effort and permission mode the task runs with from
  /// now on. [live] says whether the computer is running it right now.
  Future<bool> setSessionSettings(String sessionId, {String? model, String? effort, String? permission}) async {
    final result = await call('session.settings', {
      'sessionId': sessionId,
      'model': ?model,
      'effort': ?effort,
      'permission': ?permission,
    });
    return result['live'] == true;
  }

  /// Starts the task on the computer if it is not live there already.
  Future<void> wake(String sessionId) => call('session.wake', {'sessionId': sessionId});

  /// Answers a question the computer is waiting on, with each question's picked
  /// option labels (and free text, where given).
  Future<void> answer(
    String sessionId,
    String callId,
    List<({String question, List<String> selected, String? custom})> answers,
  ) => call('session.answer', {
    'sessionId': sessionId,
    'callId': callId,
    'questions': [
      for (final answer in answers)
        {
          'question': answer.question,
          'selected': answer.selected,
          if (answer.custom != null) 'custom': answer.custom,
        },
    ],
  });

  Future<void> archive(String sessionId, {bool archived = true}) =>
      call('session.archive', {'sessionId': sessionId, 'archived': archived});

  Future<void> pin(String sessionId, {bool pinned = true}) =>
      call('session.pin', {'sessionId': sessionId, 'pinned': pinned});

  Future<void> rename(String sessionId, String title) =>
      call('session.rename', {'sessionId': sessionId, 'title': title});

  /// Deletes the task's transcript on the computer (no undo).
  Future<void> delete(String sessionId) => call('session.delete', {'sessionId': sessionId});

  /// A picture a message refers to, read from the computer.
  Future<Uint8List?> media(String sessionId, String path) async {
    final result = await call('media.read', {'sessionId': sessionId, 'path': path}, const Duration(seconds: 30));
    final data = result['data'];
    if (data is! String || data.isEmpty) return null;
    try {
      return base64Decode(data);
    } catch (_) {
      return null;
    }
  }

  /// Takes a queued command back before the plugin picks it up.
  Future<bool> cancel(String sessionId, String commandId) async {
    final result = await call('session.cancel', {'sessionId': sessionId, 'commandId': commandId});
    return result['cancelled'] == true;
  }

  Future<void> abort(String sessionId) => call('session.abort', {'sessionId': sessionId});

  void _close(ClaudeRemoteException error) {
    if (_closed) return;
    _closed = true;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
    unawaited(_events.close());
  }

  Future<void> dispose() async {
    _close(ClaudeRemoteException('closed'));
    await _subscription.cancel();
    try {
      await _socket.close();
    } catch (_) {}
  }
}

/// Pairs over TCP and returns the token the bridge minted for this phone.
Future<({String token, String address, Map<String, dynamic> host, Map<String, dynamic> device})> pairClaudeRemote({
  required String address,
  required int port,
  required String code,
  required String deviceName,
}) async {
  Socket? socket;
  try {
    socket = await Socket.connect(address, port, timeout: const Duration(seconds: 5));
    socket.setOption(SocketOption.tcpNoDelay, true);
    final client = ClaudeRemoteClient._(socket);
    try {
      final result = await client.call('pair', {'code': code, 'deviceName': deviceName});
      final token = result['token'] as String?;
      if (token == null || token.isEmpty) throw ClaudeRemoteException('pair-failed');
      return (
        token: token,
        address: address,
        host: (result['host'] as Map?)?.cast<String, dynamic>() ?? const {},
        device: (result['device'] as Map?)?.cast<String, dynamic>() ?? const {},
      );
    } finally {
      await client.dispose();
    }
  } catch (error) {
    try {
      await socket?.close();
    } catch (_) {}
    if (error is ClaudeRemoteException) rethrow;
    throw ClaudeRemoteException('unreachable');
  }
}

/// Tries each address the computer answered on: a laptop with a hotspot, a
/// Wi-Fi adapter and virtual switches has several, and only one may be on the
/// phone's network.
Future<({String token, String address, Map<String, dynamic> host, Map<String, dynamic> device})> pairClaudeRemoteAny({
  required List<String> addresses,
  required int port,
  required String code,
  required String deviceName,
}) async {
  ClaudeRemoteException? last;
  for (final address in addresses) {
    try {
      return await pairClaudeRemote(address: address, port: port, code: code, deviceName: deviceName);
    } on ClaudeRemoteException catch (error) {
      if (error.code == 'wrong-code' || error.code == 'too-many-attempts') rethrow;
      last = error;
    }
  }
  throw last ?? ClaudeRemoteException('unreachable');
}
