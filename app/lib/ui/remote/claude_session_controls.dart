// The pieces a Claude task's header and composer share: its model chip (what
// the computer is running, picked from what it has run), the permission pill
// (Claude Code's own permission modes), and the context ring. They are drawn
// with the chat's own glass and motion so a Claude conversation looks like any
// other; only what they change differs — the computer, over the bridge.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../remote/claude/claude_remote_client.dart';
import '../chat/model_sheet.dart' show effortLabel;
import '../chat/widgets/permission_pill.dart' show PermissionPillMetrics;
import '../common/app_sheet.dart';
import '../common/pressable.dart';
import '../common/segmented_pill.dart';
import '../common/smooth_size.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../common/status_dot.dart' show StatusTone;
import '../settings/settings_widgets.dart' show SettingsTile;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'claude_remote_widgets.dart';

/// Claude Code's permission modes, with the desktop's own names and wording.
String claudePermissionName(String mode) => switch (mode) {
  'auto' => '自动',
  'default' => '手动',
  'acceptEdits' => '接受编辑',
  'plan' => '计划',
  'bypassPermissions' => '绕过权限',
  _ => mode.isEmpty ? '手动' : mode,
};

String claudePermissionHint(String mode) => switch (mode) {
  'auto' => 'Claude 处理权限决策 · 推荐',
  'default' => '在进行更改之前始终询问',
  'acceptEdits' => '自动接受所有文件编辑',
  'plan' => '进行更改前先制定计划',
  'bypassPermissions' => '接受所有权限',
  _ => '',
};

/// The modes a picker offers, in the desktop menu's order.
const claudePermissionModes = ['auto', 'default', 'acceptEdits', 'plan', 'bypassPermissions'];

/// Whether the mode is looser than the ordinary one (the pill warns then).
bool claudePermissionRisky(String mode) => mode == 'bypassPermissions' || mode == 'acceptEdits';

/// A model's short name: `mythos-magpie-1505138152[1m]` → `magpie-1505138152`.
String claudeModelShortName(String id) {
  var name = id.trim();
  final bracket = name.indexOf('[');
  if (bracket > 0) name = name.substring(0, bracket);
  final slash = name.lastIndexOf('/');
  if (slash >= 0) name = name.substring(slash + 1);
  final dash = name.indexOf('-');
  if (dash > 0 && dash < 8) name = name.substring(dash + 1);
  return name.isEmpty ? id : name;
}

/// A model id without Claude Code's 1M-context selector: the desktop app may
/// keep `mythos-magpie-…[1m]` while the gateway lists the plain id.
String _modelKey(String id) => id.replaceFirst(RegExp(r'\[1m\]$'), '');

/// What the chip says: the gateway's own name for the model when it has one
/// (a routing group's label), else the id's short form.
String _chipName(String model, ClaudeRemoteCatalog? catalog) {
  final key = _modelKey(model);
  for (final entry in catalog?.models ?? const <ClaudeRemoteModel>[]) {
    if (_modelKey(entry.id) == key && entry.name.isNotEmpty) return entry.name;
  }
  return claudeModelShortName(model);
}

/// 顶栏右侧的模型胶囊, in the chat's chrome glass: what this task runs with
/// (its model and reasoning effort, like DSH Go's model chip), and a tap to
/// pick another model and effort.
class ClaudeModelChip extends StatelessWidget {
  const ClaudeModelChip({
    super.key,
    required this.model,
    this.effort = '',
    required this.catalog,
    required this.onSelected,
    this.grouped = false,
    this.enabled = true,
  });

  final String model;
  final String effort;
  final ClaudeRemoteCatalog? catalog;
  final void Function(String model, String effort) onSelected;
  final bool grouped;
  final bool enabled;

  static const _padStart = 12.0;
  static const _padEnd = 8.0;
  static const _chevron = 16.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.labelMedium?.copyWith(fontSize: 13);
    final label = model.isEmpty ? '选择模型' : _chipName(model, catalog);
    final em = MediaQuery.textScalerOf(context).scale(13);
    void open() => unawaited(
      showClaudeModelSheet(context, current: model, effort: effort, catalog: catalog, onSelected: onSelected),
    );
    return GlassSurface(
      tier: GlassTier.chrome,
      style: DshThemeStyle.of(context).headerGlass(theme.colorScheme),
      stadium: true,
      grouped: grouped,
      onTap: enabled ? open : null,
      child: Semantics(
        button: true,
        label: effort.isEmpty ? '模型：$label' : '模型：$label · 思考深度${effortLabel(effort)}',
        onTap: enabled ? open : null,
        excludeSemantics: true,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(_padStart, 0, _padEnd, 0),
            child: SmoothSize(
              duration: AppMotion.of(context, AppMotion.standard),
              curve: AppMotion.std,
              alignment: Alignment.centerRight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: em * 13),
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: label),
                            if (effort.isNotEmpty)
                              TextSpan(
                                text: ' · ${effortLabel(effort)}',
                                style: TextStyle(
                                  color: theme.colorScheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style,
                      ),
                    ),
                  ),
                  Icon(AppIcons.expand, size: _chevron, color: theme.colorScheme.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 模型弹层: every model this computer's gateway serves, then anything its
/// transcripts used that the gateway no longer lists. Names are the gateway's
/// own ("DeepSeek V4.1 Flash · routing group"), so a routing group is
/// recognisable. Below them, the thinking effort the selected model takes —
/// DSH Go's capsule picker, fed by what the gateway says (`reasoning_levels`).
Future<void> showClaudeModelSheet(
  BuildContext context, {
  required String current,
  String effort = '',
  required ClaudeRemoteCatalog? catalog,
  required void Function(String model, String effort) onSelected,
}) {
  return showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (sheet) => _ClaudeModelSheet(current: current, effort: effort, catalog: catalog, onSelected: onSelected),
  );
}

class _ClaudeModelSheet extends StatefulWidget {
  const _ClaudeModelSheet({required this.current, required this.effort, required this.catalog, required this.onSelected});

  final String current;
  final String effort;
  final ClaudeRemoteCatalog? catalog;
  final void Function(String model, String effort) onSelected;

  @override
  State<_ClaudeModelSheet> createState() => _ClaudeModelSheetState();
}

class _ClaudeModelSheetState extends State<_ClaudeModelSheet> {
  late String _model = widget.current;
  late String _effort = widget.effort;
  Timer? _close;

  @override
  void dispose() {
    _close?.cancel();
    super.dispose();
  }

  List<String> _levels(String modelId) =>
      widget.catalog?.modelById(modelId)?.levels ??
      widget.catalog?.modelById(_modelKey(modelId))?.levels ??
      const [];

  /// The effort a model starts with: the one already picked when it takes it,
  /// else the computer's default, else the highest it offers.
  String _effortFor(String modelId, String wanted) {
    final levels = _levels(modelId);
    if (levels.isEmpty) return '';
    if (levels.contains(wanted)) return wanted;
    final preferred = widget.catalog?.effort ?? '';
    if (levels.contains(preferred)) return preferred;
    return levels.contains(_effort) ? _effort : levels.last;
  }

  void _pickModel(String modelId) {
    final next = _effortFor(modelId, _effort);
    setState(() {
      _model = modelId;
      _effort = next;
    });
    widget.onSelected(modelId, next);
  }

  void _pickEffort(String effort) {
    setState(() => _effort = effort);
    widget.onSelected(_model, effort);
    _close?.cancel();
    final settle = AppMotion.reduced(context) ? Duration.zero : AppMotion.standard + const Duration(milliseconds: 120);
    _close = Timer(settle, () {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final models = widget.catalog?.models ?? const <ClaudeRemoteModel>[];
    final levels = _levels(_model);
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SheetTitleBar('选择模型'),
              if (models.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 4, SheetTitleBar.inset, 24),
                  child: Text(
                    '这台电脑还没有可用模型。确认它的模型网关（如 magpie）正在运行。',
                    style: theme.textTheme.bodySmall,
                  ),
                )
              else
                SheetGroup(
                  margin: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
                  children: [
                    for (final model in models)
                      SettingsTile(
                        tinted: false,
                        chevron: false,
                        icon: _modelKey(model.id) == _modelKey(_model) ? AppIcons.done : AppIcons.model,
                        // The whole name: a routing group's label is how a
                        // person tells two of them apart.
                        title: model.label,
                        titleMaxLines: 2,
                        subtitle: _modelKey(model.id) == _modelKey(widget.current)
                            ? '这个任务正在用'
                            : (_modelKey(model.id) == _modelKey(widget.catalog?.preferred ?? '')
                                  ? '电脑的默认模型'
                                  : null),
                        onTap: () {
                          if (_modelKey(model.id) != _modelKey(_model)) _pickModel(model.id);
                        },
                      ),
                  ],
                ),
              if (levels.length >= 2) ...[
                const Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: SheetSectionLabel('思考深度'),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
                  child: SegmentedPill<String>(
                    height: 40,
                    segments: [for (final level in levels) PillSegment(level, effortLabel(level))],
                    selected: levels.contains(_effort) ? _effort : _effortFor(_model, _effort),
                    onChanged: _pickEffort,
                  ),
                ),
              ],
              const SizedBox(height: 20),
            ],
          ),
        ),
      ),
    );
  }
}

/// 发送框上方的权限选择: Claude Code's permission mode for this task. Drawn like
/// the chat's own permission pill — warning colours once it is looser than
/// asking — and a tap lists the modes.
class ClaudePermissionPill extends StatelessWidget {
  const ClaudePermissionPill({super.key, required this.mode, required this.onSelected});

  final String mode;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final risky = claudePermissionRisky(mode);
    final fg = risky ? dsh.onWarningContainer : theme.colorScheme.onSurfaceVariant;
    final name = claudePermissionName(mode);
    void open() => unawaited(showClaudePermissionSheet(context, current: mode, onSelected: onSelected));
    return Semantics(
      button: true,
      label: '权限：$name',
      onTap: open,
      excludeSemantics: true,
      child: Material(
        color: risky
            ? Color.alphaBlend(dsh.warningContainer.withValues(alpha: 0.94), theme.colorScheme.surface)
            : theme.colorScheme.onSurface.withValues(alpha: 0.06),
        shape: StadiumBorder(
          side: BorderSide(
            color: risky ? dsh.warning.withValues(alpha: 0.35) : theme.colorScheme.onSurface.withValues(alpha: 0.08),
            width: 0.5,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: open,
          child: SizedBox(
            height: PermissionPillMetrics.height,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: PermissionPillMetrics.inset),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    risky ? AppIcons.permissionRisky : AppIcons.permissions,
                    size: PermissionPillMetrics.icon,
                    color: fg,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(color: fg),
                    ),
                  ),
                  const SizedBox(width: 4),
                  SizedBox.square(
                    dimension: PermissionPillMetrics.icon,
                    child: Icon(AppIcons.disclosure, size: 14, color: fg),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> showClaudePermissionSheet(
  BuildContext context, {
  required String current,
  required ValueChanged<String> onSelected,
}) {
  return showAppSheet<void>(
    context,
    builder: (sheet) => SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetTitleBar('权限'),
          SheetGroup(
            margin: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
            children: [
              for (final mode in claudePermissionModes)
                SettingsTile(
                  tinted: false,
                  chevron: false,
                  icon: claudePermissionRisky(mode) ? AppIcons.permissionRisky : AppIcons.permissions,
                  title: claudePermissionName(mode),
                  subtitle: claudePermissionHint(mode),
                  trailing: mode == current ? const Icon(AppIcons.done, size: 18) : null,
                  onTap: () {
                    Navigator.pop(sheet);
                    if (mode != current) onSelected(mode);
                  },
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 10, SheetTitleBar.inset, 20),
            child: Text(
              '选择会保存为该任务的权限模式，下次从手机唤醒它时照这个来；电脑上正在运行的任务以电脑端当前模式为准。',
              style: Theme.of(sheet).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    ),
  );
}

/// 发送框里的上下文占用: the same small ring and percentage as the DSH chat, fed
/// by the task's last prompt tokens over the window the computer compacts at.
class ClaudeContextRing extends StatelessWidget {
  const ClaudeContextRing({super.key, required this.tokens, required this.window});

  final int tokens;
  final int window;

  @override
  Widget build(BuildContext context) {
    if (tokens <= 0 || window <= 0) return const SizedBox.shrink();
    final fraction = (tokens / window).clamp(0.0, 1.0);
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final tone = fraction > 0.85
        ? dsh.danger
        : fraction >= 0.6
        ? dsh.warning
        : theme.colorScheme.primary;
    final label = '${(fraction * 100).round()}%';
    return Tooltip(
      message: '上下文 ${_compact(tokens)} / ${_compact(window)}',
      child: Semantics(
        label: '上下文占用 $label',
        excludeSemantics: true,
        child: SizedBox(
          height: 36,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                CustomPaint(
                  size: const Size.square(15),
                  painter: _ClaudeRingPainter(
                    fraction: fraction,
                    track: theme.colorScheme.onSurface.withValues(alpha: 0.12),
                    fill: tone,
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: AppType.monoLabel(
                    color: fraction >= 0.6 ? tone : dsh.textTertiary,
                    weight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _compact(int value) => value >= 1000 ? '${(value / 1000).round()}k' : '$value';
}

class _ClaudeRingPainter extends CustomPainter {
  const _ClaudeRingPainter({required this.fraction, required this.track, required this.fill});

  final double fraction;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final stroke = size.shortestSide * 0.16;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect.deflate(stroke / 2), 0, 6.2832, false, paint..color = track);
    if (fraction > 0) {
      canvas.drawArc(rect.deflate(stroke / 2), -1.5708, 6.2832 * fraction, false, paint..color = fill);
    }
  }

  @override
  bool shouldRepaint(_ClaudeRingPainter old) =>
      old.fraction != fraction || old.track != track || old.fill != fill;
}

/// The drawer row's status while a task is being started again from the phone.
StatusTone claudeRowTone(ClaudeRemoteSession session) {
  if (session.waking) return StatusTone.busy;
  return claudeRemoteStatusTone(session);
}

String claudeRowStatusLabel(ClaudeRemoteSession session) {
  if (session.waking) return '唤醒中';
  return claudeRemoteStatusLabel(session);
}

/// A pressable row of the drawer's action sheet: 44 high, an icon and words.
class ClaudeActionTile extends StatelessWidget {
  const ClaudeActionTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.danger = false,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool danger;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = danger ? DshColors.of(context).danger : theme.colorScheme.onSurface;
    return Pressable(
      child: InkWell(
        onTap: onTap,
        customBorder: Squircle.border(AppShape.md),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Icon(icon, size: 20, color: color),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(title, style: theme.textTheme.bodyLarge?.copyWith(color: color)),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
