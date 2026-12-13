// Pair a Claude Desktop computer over the LAN: scan the QR the Claude Remote
// plugin shows, find it through a UDP broadcast, or type its address and the
// six-digit code. No account, no relay, nothing outside this network.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../remote/claude/claude_remote_client.dart';
import '../../state/claude_remote_state.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';

class ClaudeAddHostPage extends ConsumerStatefulWidget {
  const ClaudeAddHostPage({super.key});

  @override
  ConsumerState<ClaudeAddHostPage> createState() => _ClaudeAddHostPageState();
}

class _ClaudeAddHostPageState extends ConsumerState<ClaudeAddHostPage> {
  final _address = TextEditingController();
  final _port = TextEditingController(text: '$claudeRemoteDefaultPort');
  final _code = TextEditingController();

  bool _discovering = false;
  bool _pairing = false;
  String? _error;
  List<ClaudeDiscoveryResult> _found = const [];
  List<String> _candidates = const [];

  @override
  void dispose() {
    _address.dispose();
    _port.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _discover() async {
    if (_discovering) return;
    setState(() {
      _discovering = true;
      _error = null;
      _found = const [];
    });
    try {
      final found = await discoverClaudeRemoteHosts();
      if (!mounted) return;
      setState(() => _found = found);
      if (found.isEmpty) setState(() => _error = '没有发现电脑。请确认 Claude Desktop 已启用 Claude Remote 插件，并和手机在同一 Wi-Fi。');
    } catch (_) {
      if (mounted) setState(() => _error = '搜索失败，请检查网络后重试，或手动输入地址。');
    } finally {
      if (mounted) setState(() => _discovering = false);
    }
  }

  Future<void> _scan() async {
    final raw = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const ClaudeQrScanPage()));
    if (!mounted || raw == null) return;
    final target = ClaudePairTarget.parseQr(raw);
    if (target == null) {
      setState(() => _error = '这不是 Claude Remote 的配对二维码。');
      return;
    }
    setState(() {
      _address.text = target.address;
      _port.text = '${target.port}';
      _code.text = target.code;
      _candidates = target.addresses;
      _error = null;
    });
    await _pair();
  }

  Future<void> _pair() async {
    if (_pairing) return;
    final address = _address.text.trim();
    final port = int.tryParse(_port.text.trim()) ?? claudeRemoteDefaultPort;
    final code = _code.text.trim();
    if (address.isEmpty) {
      setState(() => _error = '请输入电脑的 IP 地址。');
      return;
    }
    if (code.length != 6) {
      setState(() => _error = '配对码是电脑上显示的 6 位数字。');
      return;
    }
    setState(() {
      _pairing = true;
      _error = null;
    });
    try {
      await ref.read(claudeRemoteHostsProvider.future);
      final candidates = _candidates.isNotEmpty && _candidates.first == address ? _candidates : [address];
      final result = await pairClaudeRemoteAny(
        addresses: candidates,
        port: port,
        code: code,
        deviceName: 'Claude Go 手机',
      );
      final info = result.host;
      final addresses = <String>[result.address];
      for (final entry in (info['addresses'] as List?) ?? const []) {
        if (entry is Map && entry['address'] is String) {
          final value = entry['address'] as String;
          if (!addresses.contains(value)) addresses.add(value);
        }
        if (addresses.length >= 8) break;
      }
      final host = ClaudeRemoteHost(
        id: info['id'] as String? ?? address,
        name: info['name'] as String? ?? 'Claude Desktop',
        addresses: addresses,
        port: (info['port'] as num?)?.toInt() ?? port,
        deviceId: result.device['id'] as String? ?? '',
        pairedAt: DateTime.now().millisecondsSinceEpoch,
      );
      await ref.read(claudeRemoteHostsProvider.notifier).add(host, result.token);
      if (!mounted) return;
      Navigator.of(context).pop(host);
    } on ClaudeRemoteException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = switch (error.code) {
          'wrong-code' => '配对码不正确，请对准电脑上显示的 6 位数字。',
          'too-many-attempts' => '尝试次数过多，请在电脑上重新显示配对码后再试。',
          'unreachable' => '连不上这台电脑。请确认地址正确、电脑和手机在同一局域网，并允许 Windows 防火墙访问。',
          _ => '配对失败（${error.code}）。',
        };
      });
    } catch (_) {
      if (mounted) setState(() => _error = '配对失败，请重试。');
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final decorative = scheme.surfaceContainerHigh.withValues(alpha: theme.brightness == Brightness.dark ? 0.55 : 0.7);
    return AppPage.list(
      title: '添加电脑',
      subtitle: const Text('Claude Remote · 局域网模式'),
      children: [
        SettingsSection(
          title: '扫码配对',
          children: [
            SettingsTile(
              icon: AppIcons.qrCode,
              tinted: false,
              title: '扫描电脑上的二维码',
              subtitle: '在 Claude Desktop 运行 /claude-remote 即可看到',
              onTap: () => unawaited(_scan()),
            ),
          ],
        ),
        SettingsSection(
          title: '局域网发现',
          footer: const Text('电脑端需要安装 Node.js，并让 Claude Desktop 中的 Claude Remote 插件保持启用。'),
          children: [
            SettingsTile(
              icon: AppIcons.search,
              tinted: false,
              title: _discovering ? '正在搜索局域网内的电脑…' : '搜索局域网内的电脑',
              subtitle: '自动发现同一 Wi-Fi 下运行 Claude Remote 的电脑',
              trailing: _discovering ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : null,
              onTap: _discovering ? null : () => unawaited(_discover()),
            ),
            for (final host in _found)
              SettingsTile(
                icon: AppIcons.computer,
                tinted: false,
                title: host.name,
                subtitle: '${host.addresses.isEmpty ? host.id : host.addresses.join(' / ')}:${host.port}',
                onTap: () {
                  setState(() {
                    _address.text = host.addresses.isEmpty ? '' : host.addresses.first;
                    _port.text = '${host.port}';
                    _candidates = host.addresses;
                    _error = null;
                  });
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已填入地址，请输入电脑上显示的 6 位配对码')),
                  );
                },
              ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Container(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            decoration: BoxDecoration(color: decorative, borderRadius: BorderRadius.circular(20)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('手动配对', style: theme.textTheme.titleSmall),
                const SizedBox(height: 12),
                TextField(
                  controller: _address,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: const InputDecoration(labelText: '电脑地址', hintText: '例如 192.168.1.5'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _port,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '端口', hintText: '43117'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _code,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  decoration: const InputDecoration(labelText: '配对码', hintText: '电脑上显示的 6 位数字', counterText: ''),
                  onSubmitted: (_) => unawaited(_pair()),
                ),
                if (_error case final error?) ...[
                  const SizedBox(height: 10),
                  Text(error, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                ],
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: _pairing ? null : () => unawaited(_pair()),
                  icon: _pairing
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(AppIcons.link, size: 18),
                  label: Text(_pairing ? '正在配对…' : '配对这台电脑'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// The camera page for a Claude Remote QR. Pops the raw code it reads.
class ClaudeQrScanPage extends StatefulWidget {
  const ClaudeQrScanPage({super.key});

  @override
  State<ClaudeQrScanPage> createState() => _ClaudeQrScanPageState();
}

class _ClaudeQrScanPageState extends State<ClaudeQrScanPage> {
  final _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );
  bool _reported = false;
  late final Future<void> _initialization;

  @override
  void initState() {
    super.initState();
    _initialization = !kIsWeb && defaultTargetPlatform == TargetPlatform.android
        ? const MethodChannel('dsh/app').invokeMethod<void>('initializePairingScanner')
        : Future<void>.value();
  }

  @override
  void dispose() {
    unawaited(_controller.dispose());
    super.dispose();
  }

  void _report(BarcodeCapture capture) {
    if (!mounted || _reported) return;
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null || raw.isEmpty) continue;
      _reported = true;
      unawaited(_controller.stop());
      Navigator.of(context).pop(raw);
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          FutureBuilder<void>(
            future: _initialization,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return const Center(child: Text('相机不可用，请返回后手动输入地址和配对码', style: TextStyle(color: Colors.white70)));
              }
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              return MobileScanner(
                controller: _controller,
                onDetect: _report,
                errorBuilder: (context, error) => const Center(
                  child: Text('无法打开相机，请允许相机权限，或返回手动配对', style: TextStyle(color: Colors.white70)),
                ),
              );
            },
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.topLeft,
              child: IconButton(
                onPressed: () => Navigator.of(context).maybePop(),
                style: IconButton.styleFrom(backgroundColor: Colors.black45),
                icon: const Icon(AppIcons.close, color: Colors.white),
              ),
            ),
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Container(
                margin: const EdgeInsets.all(24),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(999)),
                child: const Text('对准电脑上 Claude Remote 面板里的二维码', style: TextStyle(color: Colors.white)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
