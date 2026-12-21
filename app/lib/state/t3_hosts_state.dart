import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:t3_client/t3_client.dart';

import '../remote/t3/t3_environment.dart';
import 'hosts_state.dart';
import 't3_connect_transport.dart';

export '../remote/t3/t3_environment.dart';

typedef T3ClientFactory = T3Client Function(T3Environment environment);

final t3ClientFactoryProvider = Provider<T3ClientFactory>((ref) => (environment) {
  // Cloud environments must be assembled by the DPoP transport seam. Never
  // silently downgrade a Connect environment to an Authorization Bearer client.
  if (environment.isCloud) throw StateError('t3-cloud-connector-required');
  return T3Client(
    baseUri: environment.baseUri,
    expectedEnvironmentId: environment.environmentId.isEmpty ? null : environment.environmentId,
    allowInsecureLocalNetwork: environment.allowInsecureLocalNetwork,
  );
});

/// Main-agent seam for constructing a DPoP-backed client for a Connect
/// environment. The UI never turns a cloud token into a Bearer credential.
typedef T3ConnectConnector = Future<void> Function(CloudToken token, CloudEnvironment environment);

final t3ConnectConnectorProvider = Provider<T3ConnectConnector>((ref) {
  final transport = ref.read(t3ConnectTransportProvider);
  return transport.connect;
});

class T3HostsState {
  const T3HostsState({this.environments = const [], this.selectedId, this.loaded = false, this.errorCode});
  final List<T3Environment> environments;
  final String? selectedId;
  final bool loaded;
  final String? errorCode;

  T3Environment? get selected {
    for (final environment in environments) {
      if (environment.id == selectedId) return environment;
    }
    return null;
  }
}

class T3HostsController extends Notifier<T3HostsState> {
  static const prefsKey = 't3_environments';
  late Future<void> ready;
  bool _touched = false;

  @override
  T3HostsState build() {
    ready = _load();
    return const T3HostsState();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey);
      final json = raw == null ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
      final environments = [
        for (final value in json['environments'] as List? ?? const [])
          T3Environment.fromJson(Map<String, dynamic>.from(value as Map)),
      ];
      if (!ref.mounted || _touched) return;
      state = T3HostsState(
        environments: environments,
        selectedId: (prefs.getBool(RemoteAutoConnectController.prefsKey) ?? true) ? json['selectedId'] as String? : null,
        loaded: true,
      );
    } catch (_) {
      if (ref.mounted && !_touched) state = const T3HostsState(errorCode: 't3-storage-read-failed');
    }
  }

  Future<void> _persist(List<T3Environment> environments, String? selectedId) async {
    final saved = await (await SharedPreferences.getInstance()).setString(prefsKey, jsonEncode({
      'environments': [for (final environment in environments) environment.toJson()],
      'selectedId': selectedId,
    }));
    if (!saved) throw StateError('t3-storage-write-failed');
    if (ref.mounted) state = T3HostsState(environments: environments, selectedId: selectedId, loaded: true);
  }

  Future<void> select(String? id) async {
    await ready;
    if (!ref.mounted) return;
    if (!state.loaded) throw StateError('t3-storage-read-failed');
    _touched = true;
    if (id != null && !state.environments.any((environment) => environment.id == id)) {
      throw StateError('t3-environment-not-found');
    }
    await _persist(state.environments, id);
  }

  /// Only exchanges a credential supplied in the form; never reads a T3 installation.
  Future<void> pair({required String name, required Uri baseUri, required String credential, required bool allowHttp}) async {
    await ready;
    if (!ref.mounted) return;
    if (!state.loaded) throw StateError('t3-storage-read-failed');
    final draft = T3Environment(id: '', name: name, baseUri: baseUri, environmentId: '', allowInsecureLocalNetwork: allowHttp);
    final client = ref.read(t3ClientFactoryProvider)(draft);
    try {
      final descriptor = await client.descriptor();
      final environmentId = descriptor['environmentId'] as String;
      final environment = T3Environment(
        id: base64Url.encode(utf8.encode('${baseUri.origin}/$environmentId')),
        name: name,
        baseUri: baseUri,
        environmentId: environmentId,
        allowInsecureLocalNetwork: allowHttp,
      );
      Future<void> keepToken(T3AccessToken token) async {
        await ref.read(secretStoreProvider).write(environment.secretKey, jsonEncode(token.toJson()));
        if (!ref.mounted) return;
        _touched = true;
        await _persist([
          for (final saved in state.environments) if (saved.id != environment.id) saved,
          environment,
        ], environment.id);
      }
      try {
        await keepToken(await client.pair(credential: credential));
      } catch (_) {
        // The one-time credential may already be consumed when session validation
        // loses its response. Retain the issued token; connect validates it again.
        final issued = client.token;
        if (issued != null) await keepToken(issued);
        rethrow;
      }
    } finally {
      await client.close();
    }
  }

  Future<void> remove(T3Environment environment) async {
    await ready;
    if (!state.loaded) throw StateError('t3-storage-read-failed');
    await _persist([
      for (final saved in state.environments) if (saved.id != environment.id) saved,
    ], state.selectedId == environment.id ? null : state.selectedId);
    await ref.read(secretStoreProvider).delete(environment.secretKey);
    await ref.read(secretStoreProvider).delete(environment.pendingWriteKey);
  }

  Future<void> saveCloudEnvironment(T3Environment environment) async {
    await ready;
    if (!ref.mounted || !state.loaded) throw StateError('t3-storage-read-failed');
    _touched = true;
    await _persist([
      for (final saved in state.environments) if (saved.id != environment.id) saved,
      environment,
    ], environment.id);
  }

  /// Sign-out removes only Connect identities and leaves hand-paired hosts.
  Future<void> clearCloudEnvironments() async {
    await ready;
    if (!ref.mounted || !state.loaded) throw StateError('t3-storage-read-failed');
    final cloud = state.environments.where((environment) => environment.isCloud).toList();
    for (final environment in cloud) {
      await ref.read(secretStoreProvider).delete(environment.secretKey);
      await ref.read(secretStoreProvider).delete(environment.pendingWriteKey);
    }
    _touched = true;
    final remaining = state.environments.where((environment) => !environment.isCloud).toList();
    await _persist(remaining, remaining.any((e) => e.id == state.selectedId) ? state.selectedId : null);
  }
}

final t3HostsProvider = NotifierProvider<T3HostsController, T3HostsState>(T3HostsController.new);
