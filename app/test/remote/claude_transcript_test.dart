// The Claude bridge's messages as the chat's own items: one turn per prompt,
// tool results on their own call, attachment notes hidden from the bubble.

import 'package:dsh_app/remote/claude/claude_remote_client.dart';
import 'package:dsh_app/ui/remote/claude_transcript.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

ClaudeRemoteMessage _message(
  int seq,
  String role, {
  String text = '',
  String tool = '',
  String toolUseId = '',
  String input = '',
  String result = '',
  bool isError = false,
  int at = 1000,
}) => ClaudeRemoteMessage(
  seq: seq,
  role: role,
  text: text,
  tool: tool,
  toolUseId: toolUseId,
  input: input,
  result: result,
  isError: isError,
  at: at * seq,
);

void main() {
  test('a prompt starts a turn; the working one stays open', () {
    final messages = [
      _message(1, 'user', text: '看看这个仓库'),
      _message(2, 'assistant', text: '我先看一下目录。'),
      _message(3, 'tool', tool: 'Bash', toolUseId: 'toolu_1', input: '{"command":"ls"}', result: 'a\nb'),
      _message(4, 'assistant', text: '看完了：两个文件。'),
      _message(5, 'user', text: '继续'),
    ];
    final conversation = claudeConversation(messages, working: true);
    // The second prompt has no reply yet: the answered turn is the only one.
    expect(conversation.turns.length, 1);
    final first = conversation.turns.single;
    expect(first.startSeq, 1);
    expect(first.endSeq, 4);
    expect(first.endReason?.kind, 'completed');
    expect(first.steps, 2);
    expect(first.running, isFalse);

    final tool = conversation.items.whereType<ToolChatItem>().single;
    expect(tool.callId, 'toolu_1');
    expect(tool.name, 'Bash');
    expect(tool.status, ToolStatus.succeeded);
    expect((tool.resultParts.single as TextPart).text, 'a\nb');
    expect(conversation.items.whereType<UserChatItem>().last.text, '继续');
  });

  test('a tool with no result is running only while its turn is', () {
    final working = claudeConversation([
      _message(1, 'user', text: '跑一下'),
      _message(2, 'tool', tool: 'Bash', toolUseId: 'toolu_2'),
    ], working: true);
    expect(working.items.whereType<ToolChatItem>().single.status, ToolStatus.running);

    final done = claudeConversation([
      _message(1, 'user', text: '跑一下'),
      _message(2, 'tool', tool: 'Bash', toolUseId: 'toolu_2'),
    ], working: false);
    expect(done.turns.single.running, isFalse);
    expect(done.items.whereType<ToolChatItem>().single.status, ToolStatus.cancelled);
  });

  test('a failed tool carries its failure', () {
    final conversation = claudeConversation([
      _message(1, 'user', text: '读文件'),
      _message(2, 'tool', tool: 'Read', toolUseId: 'toolu_3', result: 'ENOENT', isError: true),
    ], working: false);
    final tool = conversation.items.whereType<ToolChatItem>().single;
    expect(tool.status, ToolStatus.failed);
    expect(tool.failure?.code, 'ERROR');
    expect(tool.failure?.reason, 'ENOENT');
  });

  test('attachment notes the bridge adds stay out of the bubble', () {
    expect(
      claudeUserText('看这张图\n\n[附件：C:\\Users\\me\\shot.png]'),
      '看这张图',
    );
    expect(claudeUserText('[附件：C:\\Users\\me\\shot.png]'), '（附件）');
    expect(claudeUserText('普通消息'), '普通消息');
  });

  test('system lines become notices', () {
    final conversation = claudeConversation([
      _message(1, 'system', text: '会话已压缩'),
      _message(2, 'user', text: '继续'),
    ], working: false);
    final notice = conversation.items.whereType<NoticeChatItem>().single;
    expect(notice.text, '会话已压缩');
    // Neither a bare line nor an unanswered prompt is a turn.
    expect(conversation.turns, isEmpty);
  });
}
