// A Claude Desktop task as the chat's own items: the bridge's messages become
// ChatItems and one TurnTrace per prompt, so the conversation is drawn by the
// chat's row widgets (deriveRows) and looks like a DSH conversation.

import 'package:dsh_client/dsh_client.dart';

import '../../remote/claude/claude_remote_client.dart';

/// Lines the bridge appends for attachments saved on the computer
/// (`[附件：C:\...\x.png]`); the model reads them, the bubble does not show
/// them.
final _attachmentNote = RegExp(r'^\[附件：.*\]$');

String claudeUserText(String raw) {
  final kept = [
    for (final line in raw.split('\n'))
      if (!_attachmentNote.hasMatch(line.trim())) line,
  ];
  final text = kept.join('\n').trimRight();
  // A message that was only an attachment: say so rather than show nothing.
  return text.isEmpty && raw.trim().isNotEmpty ? '（附件）' : text;
}

/// The words of a user message whose pictures are drawn as pictures: a message
/// that carried nothing but files has no bubble text at all.
String claudeUserTextWithImages(String raw, {required bool hasImages}) {
  final text = claudeUserText(raw);
  return hasImages && text == '（附件）' ? '' : text;
}

/// The conversation's items and turns. Every turn is closed so the chat list
/// folds each one into its process row (Claude Desktop's look); [working] only
/// marks the last turn as still going on, so its row can keep its clock
/// running and its steps open.
({List<ChatItem> items, List<TurnTrace> turns, bool liveTurn}) claudeConversation(
  List<ClaudeRemoteMessage> messages, {
  required bool working,
  String model = '',
}) {
  final items = <ChatItem>[];
  final turns = <TurnTrace>[];

  // Which turn each message belongs to: a prompt starts a new one.
  final turnOf = List<int?>.filled(messages.length, null);
  var turn = -1;
  for (var i = 0; i < messages.length; i++) {
    if (messages[i].role == 'user') turn++;
    if (turn >= 0) turnOf[i] = turn;
  }
  final ranges = <(int, int)>[];
  if (messages.isNotEmpty) {
    var start = 0;
    for (var i = 1; i <= messages.length; i++) {
      if (i == messages.length || turnOf[i] != turnOf[start]) {
        ranges.add((start, i - 1));
        start = i;
      }
    }
  }
  final lastRange = ranges.isEmpty ? null : ranges.last;

  for (var t = 0; t < ranges.length; t++) {
    final (first, last) = ranges[t];
    // A prompt with no reply yet (or a line before the first prompt) is not a
    // turn of its own: there is no process to fold and no duration to say.
    final hasReply = messages
        .sublist(first, last + 1)
        .any((message) => message.role == 'assistant' || message.role == 'tool');
    if (!hasReply) continue;
    turns.add(
      TurnTrace(
        turn: turns.length,
        startSeq: messages[first].seq,
        start: _time(messages[first]),
        endSeq: messages[last].seq,
        end: _time(messages[last]),
        endReason: const TurnEndReason('completed'),
        spans: [
          for (var step = 0, i = first; i <= last; i++)
            if (messages[i].role == 'assistant')
              TraceSpan(
                kind: TraceKind.model,
                step: ++step,
                seq: messages[i].seq,
                start: _time(messages[i]),
                end: _time(messages[i]),
                hasText: messages[i].text.trim().isNotEmpty,
                model: model.isEmpty ? null : model,
              ),
        ],
      ),
    );
  }

  for (var i = 0; i < messages.length; i++) {
    final m = messages[i];
    final at = _time(m);
    switch (m.role) {
      case 'user':
        items.add(
          UserChatItem(
            seq: m.seq,
            time: at,
            text: claudeUserTextWithImages(m.text, hasImages: m.images.isNotEmpty),
            images: const [],
            files: const [],
          ),
        );
      case 'assistant':
        if (m.text.trim().isEmpty) break;
        items.add(
          AssistantChatItem(
            id: 'a${m.seq}',
            rowKey: 'a${m.seq}',
            seq: m.seq,
            time: at,
            text: m.text,
            reasoning: '',
            model: model.isEmpty ? null : model,
          ),
        );
      case 'tool':
        final done = m.result.isNotEmpty;
        items.add(
          ToolChatItem(
            callId: m.toolUseId.isEmpty ? 'c${m.seq}' : m.toolUseId,
            name: m.tool.isEmpty ? 'tool' : m.tool,
            arguments: m.input,
            seq: m.seq,
            status: done
                ? (m.isError ? ToolStatus.failed : ToolStatus.succeeded)
                : (working && lastRange != null && i >= lastRange.$1 && i <= lastRange.$2
                      ? ToolStatus.running
                      : ToolStatus.cancelled),
            resultParts: done ? [TextPart(m.result)] : const [],
            failure: m.isError ? ToolFailure(m.tool, 'ERROR', m.result) : null,
          ),
        );
      case 'system':
        if (m.text.trim().isEmpty) break;
        items.add(NoticeChatItem(seq: m.seq, kind: 'info', text: m.text));
    }
  }
  return (items: items, turns: turns, liveTurn: working && _hasOpenWork(messages, lastRange));
}

DateTime _time(ClaudeRemoteMessage message) =>
    DateTime.fromMillisecondsSinceEpoch(message.at > 0 ? message.at : DateTime.now().millisecondsSinceEpoch);

/// Whether the last prompt's work has not all landed yet: its tools have run
/// but none has answered, or the answer is still coming. A transcript that has
/// already caught up says the turn is over even if the computer's status lags.
bool _hasOpenWork(List<ClaudeRemoteMessage> messages, (int, int)? lastRange) {
  if (lastRange == null) return false;
  for (var i = lastRange.$1; i <= lastRange.$2; i++) {
    final m = messages[i];
    if (m.role == 'tool' && m.result.isEmpty) return true;
    if (m.role == 'assistant' && m.text.trim().isNotEmpty) return false;
  }
  return false;
}
