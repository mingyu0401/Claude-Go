// Claude Remote (LAN): the computers this phone paired with, and the way in.
// A paired computer opens its live and recent Claude Desktop sessions.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../remote/claude/claude_remote_client.dart';
import '../../state/claude_remote_state.dart';
import '../../state/hosts_state.dart';
import '../common/app_dialog.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'claude_add_host_page.dart';
import 'claude_remote_widgets.dart';

class ClaudeRemotePage extends ConsumerWidget {
  const ClaudeRemotePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hosts = ref.watch(claudeRemoteHostsProvider);
    void push(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
    return AppPage.list(
      title: 'Claude Remote',
      subtitle: const Text('局域网直连 Claude Desktop · 无需登录'),
      children: [
        hosts.when(
          loading: () => const Padding(
            padding: EdgeInsets.symmetric(vertical: 80),
            child: Center(child: CircularProgressIndicator()),
          ),
          error: (_, _) => SettingsSection(
            title: '已配对的电脑',
            children: [
              SettingsTile(
                icon: AppIcons.refresh,
                tinted: false,
                title: '读取配对记录失败',
                subtitle: '点击重试',
                onTap: () => ref.invalidate(claudeRemoteHostsProvider),
              ),
            ],
          ),
          data: (list) => SettingsSection(
            title: '已配对的电脑',
            footer: const Text('在电脑端 Claude Desktop 启用 Claude Remote 插件，并让手机与电脑连接同一个局域网。'),
            children: [
              for (final host in list)
                SettingsTile(
                  key: ValueKey('claude-host-${host.id}'),
                  icon: AppIcons.computer,
                  tinted: false,
                  title: host.name,
                  subtitle: '${host.address}:${host.port} · 配对于 ${claudeRemoteAgo(host.pairedAt)}',
                  trailing: IconButton(
                    tooltip: '移除',
                    icon: const Icon(AppIcons.delete, size: 18),
                    onPressed: () => unawaited(_remove(context, ref, host)),
                  ),
                  onTap: () => _use(context, ref, host),
                ),
              SettingsTile(
                icon: AppIcons.add,
                tinted: false,
                title: '添加电脑',
                subtitle: '扫码、搜索或手动输入电脑上显示的配对码',
                onTap: () => push(const ClaudeAddHostPage()),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Makes the computer the active host: the home becomes its chat, with the
  /// task list on a left-edge swipe.
  void _use(BuildContext context, WidgetRef ref, ClaudeRemoteHost host) {
    ref.read(activeHostProvider.notifier).select(HostRef.claude(host.id, name: host.name));
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  Future<void> _remove(BuildContext context, WidgetRef ref, ClaudeRemoteHost host) async {
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('移除这台电脑？'),
        content: Text('将从 Claude Go 中删除“${host.name}”的配对记录，下次需要重新配对。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('移除')),
        ],
      ),
    );
    if (ok != true) return;
    if (ref.read(activeHostProvider) == HostRef.claude(host.id)) {
      ref.read(activeHostProvider.notifier).select(HostRef.local);
    }
    await ref.read(claudeRemoteHostsProvider.notifier).remove(host);
  }
}
