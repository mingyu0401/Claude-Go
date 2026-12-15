// A Claude task's question (AskUserQuestion) drawn with the chat's own card:
// the same anatomy as DSH Go's question card — a tinted header, the question
// and its detail, selectable option rows (radio or checkbox) with a custom
// answer field, and one full-width submit — so both apps ask the same way.
//
// While the desktop window is running the task, the plugin parks the call for
// the phone (the bridge says `askable`), so answering here unblocks the
// computer's turn. A question the desktop window already drew is shown
// read-only: the person is answering it there.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../remote/claude/claude_remote_client.dart';
import '../chat/widgets/chat_card.dart';
import '../common/expand_reveal.dart';
import '../common/pressable.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
class ClaudeQuestionCard extends StatefulWidget {
  const ClaudeQuestionCard({super.key, required this.question, required this.onAnswer});

  final ClaudeRemoteQuestion question;

  /// Sends the answers; returns once the computer has them.
  final Future<void> Function(List<({String question, List<String> selected, String? custom})> answers) onAnswer;

  @override
  State<ClaudeQuestionCard> createState() => _ClaudeQuestionCardState();
}

class _ClaudeQuestionCardState extends State<ClaudeQuestionCard> {
  late final List<Set<int>> _picked = [for (final _ in widget.question.questions) <int>{}];
  late final List<TextEditingController> _custom = [
    for (final _ in widget.question.questions) TextEditingController(),
  ];
  late final List<bool> _customOpen = [for (final q in widget.question.questions) q.options.isEmpty];
  bool _sending = false;

  /// Answered here: the card stays up (with the picks shown) until the
  /// transcript settles the question, so the screen does not jump under the
  /// finger while the answer travels.
  bool _sent = false;

  @override
  void dispose() {
    for (final controller in _custom) {
      controller.dispose();
    }
    super.dispose();
  }

  bool get _enabled => !_sending && !_sent;

  bool get _complete {
    for (var i = 0; i < widget.question.questions.length; i++) {
      if (_picked[i].isEmpty && _custom[i].text.trim().isEmpty) return false;
    }
    return true;
  }

  void _toggle(int q, int option, bool multi) {
    setState(() {
      final picked = _picked[q];
      if (multi) {
        picked.contains(option) ? picked.remove(option) : picked.add(option);
      } else {
        picked
          ..clear()
          ..add(option);
      }
    });
  }

  Future<void> _submit() async {
    if (!_complete || !_enabled) return;
    setState(() => _sending = true);
    final questions = widget.question.questions;
    final answers = [
      for (var i = 0; i < questions.length; i++)
        (
          question: questions[i].question,
          selected: [
            for (var j = 0; j < questions[i].options.length; j++)
              if (_picked[i].contains(j)) questions[i].options[j].label,
          ],
          custom: _customOpen[i] && _custom[i].text.trim().isNotEmpty ? _custom[i].text.trim() : null,
        ),
    ];
    try {
      await widget.onAnswer(answers);
      if (mounted) setState(() => _sent = true);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final questions = widget.question.questions;
    const button = Size(0, 44);
    final submit = FilledButton(
      onPressed: _complete && _enabled ? _submit : null,
      style: FilledButton.styleFrom(minimumSize: button, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
      child: AnimatedSwitcher(
        duration: AppMotion.of(context, AppMotion.quick),
        child: _sending
            ? SizedBox.square(
                key: const ValueKey('sending'),
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2, color: theme.colorScheme.onPrimary),
              )
            : Text(_sent ? '已提交' : '提交', key: const ValueKey('submit')),
      ),
    );
    return ChatCard(
      icon: AppIcons.question,
      title: questions.length > 1 ? 'Claude 的问题（${questions.length} 个）' : 'Claude 的提问',
      tone: ChatCardTone.ask,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(ChatCard.inset, 4, ChatCard.inset, ChatCard.inset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!widget.question.askable && !_sent)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    '回答会作为你的下一条消息发给 Claude。',
                    style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                  ),
                ),
              if (_sent)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    '已提交，等电脑那边继续。',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary),
                  ),
                ),
              for (var i = 0; i < questions.length; i++) ...[
                if (i > 0) const SizedBox(height: 24),
                _QuestionBlock(
                  question: questions[i],
                  index: questions.length > 1 ? i + 1 : null,
                  picked: _picked[i],
                  controller: _custom[i],
                  customOpen: _customOpen[i],
                  enabled: _enabled,
                  onToggle: (option) => _toggle(i, option, questions[i].multiSelect),
                  onToggleCustom: () => setState(() => _customOpen[i] = !_customOpen[i]),
                  onTextChanged: () => setState(() {}),
                ),
              ],
              const SizedBox(height: 16),
              submit,
            ],
          ),
        ),
      ],
    );
  }
}

class _QuestionBlock extends StatelessWidget {
  const _QuestionBlock({
    required this.question,
    required this.index,
    required this.picked,
    required this.controller,
    required this.customOpen,
    required this.enabled,
    required this.onToggle,
    required this.onToggleCustom,
    required this.onTextChanged,
  });

  final ClaudeRemoteQuestionItem question;
  final int? index;
  final Set<int> picked;
  final TextEditingController controller;
  final bool customOpen;
  final bool enabled;
  final ValueChanged<int> onToggle;
  final VoidCallback onToggleCustom;
  final VoidCallback onTextChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final header = question.header.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (index != null || header.isNotEmpty || question.multiSelect)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              [
                if (index != null) '$index',
                if (header.isNotEmpty) header,
                if (question.multiSelect) '多选',
              ].join(' · '),
              style: AppType.eyebrow(color: dsh.textTertiary),
            ),
          ),
        Text(question.question, style: theme.textTheme.bodyLarge?.copyWith(color: colors.onSurface, height: 1.5)),
        const SizedBox(height: 4),
        for (var i = 0; i < question.options.length; i++)
          _OptionRow(
            option: question.options[i],
            selected: picked.contains(i),
            multi: question.multiSelect,
            enabled: enabled,
            onTap: () => onToggle(i),
          ),
        if (question.options.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: enabled ? onToggleCustom : null,
                icon: AnimatedRotation(
                  // ＋ 转 45° 成 ×:同一个图形,不换图标。
                  turns: customOpen ? 0.125 : 0,
                  duration: AppMotion.of(context, AppMotion.standard),
                  curve: AppMotion.std,
                  child: const Icon(AppIcons.add, size: 18),
                ),
                label: const Text('其他答案'),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          ),
        ExpandReveal(
          open: customOpen,
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: TextField(
              controller: controller,
              enabled: enabled,
              minLines: 1,
              maxLines: 4,
              onChanged: (_) => onTextChanged(),
              decoration: InputDecoration(
                isDense: true,
                hintText: '在这里写下你的答案',
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 可选中的选项行:选中 = 主色浅底 + 主色细线 + 实心勾;按下轻轻缩放。
class _OptionRow extends StatelessWidget {
  const _OptionRow({
    required this.option,
    required this.selected,
    required this.multi,
    required this.enabled,
    required this.onTap,
  });

  final ClaudeRemoteQuestionOption option;
  final bool selected;
  final bool multi;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final fg = selected ? colors.onPrimaryContainer : colors.onSurface;
    final icon = selected
        ? (multi ? AppIcons.checkboxOn : AppIcons.radioOn)
        : (multi ? AppIcons.checkboxOff : AppIcons.radioOff);
    final duration = AppMotion.of(context, AppMotion.quick);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Pressable(
        enabled: enabled,
        behavior: HitTestBehavior.translucent,
        child: AnimatedContainer(
          duration: duration,
          curve: AppMotion.std,
          decoration: ShapeDecoration(
            color: selected ? colors.primaryContainer : colors.onSurface.withValues(alpha: 0.03),
            shape: Squircle.border(
              12,
              side: BorderSide(
                color: selected ? colors.primary.withValues(alpha: 0.5) : colors.outlineVariant.withValues(alpha: 0.8),
              ),
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            shape: Squircle.border(12),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: enabled ? onTap : null,
              child: Semantics(
                checked: selected,
                inMutuallyExclusiveGroup: multi ? null : true,
                enabled: enabled,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      AnimatedSwitcher(
                        duration: duration,
                        child: Icon(
                          icon,
                          key: ValueKey(selected),
                          size: 20,
                          color: selected ? colors.primary : colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              option.label,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: fg,
                                height: 1.43,
                                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                              ),
                            ),
                            if (option.description case final description? when description.trim().isNotEmpty)
                              Text(
                                description.trim(),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: selected ? colors.onPrimaryContainer : colors.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
