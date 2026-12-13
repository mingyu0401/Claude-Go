import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../remote/claude/claude_remote_client.dart';
import 'hosts_state.dart' show secretStoreProvider;

/// The computers this phone paired with over the LAN. Tokens live in the
/// SecretStore, never in SharedPreferences.
class ClaudeRemoteHostsController extends AsyncNotifier<List<ClaudeRemoteHost>> {
  static const _prefsKey = 'claude_remote.hosts';

  @override
  Future<List<ClaudeRemoteHost>> build() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      return list.map(ClaudeRemoteHost.fromJson).whereType<ClaudeRemoteHost>().toList();
    } catch (_) {
      return const [];
    }
  }

  List<ClaudeRemoteHost> get _now => state.value ?? const [];

  Future<void> _save(List<ClaudeRemoteHost> hosts) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(hosts.map((host) => host.toJson()).toList()));
    state = AsyncData(List.unmodifiable(hosts));
  }

  Future<void> add(ClaudeRemoteHost host, String token) async {
    await ref.read(secretStoreProvider).write(_tokenKey(host.id), token);
    final hosts = _now.where((existing) => existing.id != host.id).toList()..add(host);
    await _save(hosts);
  }

  Future<String?> tokenFor(ClaudeRemoteHost host) => ref.read(secretStoreProvider).read(_tokenKey(host.id));

  Future<void> remove(ClaudeRemoteHost host) async {
    await ref.read(secretStoreProvider).delete(_tokenKey(host.id));
    await _save(_now.where((existing) => existing.id != host.id).toList());
  }

  static String _tokenKey(String hostId) => 'claude_remote.$hostId.token';
}

final claudeRemoteHostsProvider = AsyncNotifierProvider<ClaudeRemoteHostsController, List<ClaudeRemoteHost>>(
  ClaudeRemoteHostsController.new,
);
