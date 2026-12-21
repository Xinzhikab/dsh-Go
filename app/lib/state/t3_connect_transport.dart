import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:t3_client/t3_client.dart';

import 'hosts_state.dart';
import '../remote/secret_store.dart';
import '../remote/t3/t3_environment.dart';
import 't3_connect_state.dart';

/// The app-side assembly point for T3 Connect. Cloud credentials never become
/// Bearer host credentials: relay and environment exchange are DPoP-bound.
class T3ConnectTransport {
  T3ConnectTransport(this.ref, {Uri? relayUri})
      : relayUri = relayUri ?? _defaultRelayUri;

  final Ref ref;
  final Uri relayUri;

  Future<T3DpopSigner> _signer(CloudToken token) {
    return T3DpopSigner.loadOrCreate(_DpopStore(
      ref.read(secretStoreProvider),
      _dpopKey(token.accountId!),
      (operation) => ref.read(t3ConnectProvider.notifier).persistForCurrentAccount(token, operation),
    ));
  }

  T3RelayEndpoint _endpoint(CloudEnvironment environment) => T3RelayEndpoint(
        httpBaseUri: environment.httpBaseUri,
        wsBaseUri: environment.wsBaseUri,
        providerKind: environment.providerKind,
      );

  Future<T3ConnectRelay> _relay(CloudToken token) async => T3ConnectRelay(
        relayUri: relayUri,
        signer: await _signer(token),
      );

  /// Reads cloud presence through the DPoP relay, never through host Bearer.
  Future<T3RelayStatus> status(CloudToken token, CloudEnvironment environment) async {
    final accountId = token.accountId;
    if (accountId == null || accountId.isEmpty) throw const T3Exception('cloud_identity_required', 'Cloud identity is required.');
    final relay = await _relay(token);
    try {
      return await relay.getEnvironmentStatus(
        clerkToken: token.accessToken,
        environmentId: environment.environmentId,
        expectedEndpoint: _endpoint(environment),
      );
    } finally {
      await relay.close();
    }
  }

  /// Exchanges the cloud token at the relay, then pairs the returned one-time
  /// bootstrap credential with the environment's DPoP key.
  Future<void> connect(CloudToken token, CloudEnvironment environment) async {
    final accountId = token.accountId;
    if (accountId == null || accountId.isEmpty) throw const T3Exception('cloud_identity_required', 'Cloud identity is required.');
    final signer = await _signer(token);
    if (!ref.read(t3ConnectProvider.notifier).isCurrentAccount(token)) {
      throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
    }
    final relay = T3ConnectRelay(relayUri: relayUri, signer: signer);
    T3Client? client;
    try {
      final connection = await relay.connectEnvironment(
        clerkToken: token.accessToken,
        environmentId: environment.environmentId,
        expectedEndpoint: _endpoint(environment),
      );
      if (!ref.read(t3ConnectProvider.notifier).isCurrentAccount(token)) {
        throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
      }
      client = T3Client(
        baseUri: connection.endpoint.httpBaseUri,
        wsBaseUri: connection.endpoint.wsBaseUri,
        expectedEnvironmentId: environment.environmentId,
        dpopSigner: signer,
        connectionMethod: 'direct',
      );
      final issued = await client.pairDpop(credential: connection.credential);
      await ref.read(t3ConnectProvider.notifier).persistForCurrentAccount(token, () =>
          ref.read(secretStoreProvider).write(_environment(environment).secretKey, jsonEncode(issued.toJson())));
    } finally {
      await client?.close();
      await relay.close();
    }
  }

  /// Builds a cloud client for workspace reconnect. A valid host DPoP token is
  /// reused; an expired/missing one is re-brokered from the current cloud token.
  Future<T3Client> clientFor(T3Environment environment, {CloudToken? cloudToken, bool renew = false,
      Future<void> Function(Future<void> Function())? persist}) async {
    if (!environment.isCloud || environment.cloudAccountId == null) {
      throw StateError('t3-cloud-environment-required');
    }
    if (cloudToken == null || cloudToken.accountId != environment.cloudAccountId) {
      throw StateError('t3-cloud-token-refresh-required');
    }
    final signer = await _signer(cloudToken);
    final client = T3Client(
      baseUri: environment.baseUri,
      wsBaseUri: environment.wsBaseUri,
      expectedEnvironmentId: environment.environmentId,
      dpopSigner: signer,
      connectionMethod: 'direct',
    );
    final raw = await ref.read(secretStoreProvider).read(environment.secretKey);
    if (raw != null) {
      final token = T3AccessToken.fromJson(Map<String, dynamic>.from(jsonDecode(raw) as Map));
      if (!renew && !token.isExpired && token.tokenType == 'DPoP') {
        client.restoreToken(token);
        return client;
      }
    }
    if (!ref.read(t3ConnectProvider.notifier).isCurrentAccount(cloudToken)) {
      await client.close();
      throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
    }
    try {
      final relay = T3ConnectRelay(relayUri: relayUri, signer: signer);
      try {
        final connection = await relay.connectEnvironment(
          clerkToken: cloudToken.accessToken,
          environmentId: environment.environmentId,
          expectedEndpoint: _endpoint(CloudEnvironment(
            accountId: environment.cloudAccountId!,
            environmentId: environment.environmentId,
            label: environment.name,
            httpBaseUri: environment.baseUri,
            wsBaseUri: environment.wsBaseUri!,
            providerKind: environment.providerKind!,
            linkedAt: environment.linkedAt ?? DateTime.now().toUtc(),
          )),
        );
        final issued = await client.pairDpop(credential: connection.credential);
        if (!ref.read(t3ConnectProvider.notifier).isCurrentAccount(cloudToken)) {
          throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
        }
        Future<void> write() => ref.read(secretStoreProvider).write(environment.secretKey, jsonEncode(issued.toJson()));
        if (persist != null) {
          await persist(write);
        } else {
          await write();
        }
        return client;
      } finally {
        await relay.close();
      }
    } catch (_) {
      await client.close();
      rethrow;
    }
  }

  T3Environment _environment(CloudEnvironment environment) => T3Environment(
        id: base64Url.encode(utf8.encode('${environment.accountId}/${environment.environmentId}')),
        name: environment.label,
        baseUri: environment.httpBaseUri,
        environmentId: environment.environmentId,
        cloudAccountId: environment.accountId,
        providerKind: environment.providerKind,
        wsBaseUri: environment.wsBaseUri,
        linkedAt: environment.linkedAt,
      );
}

final t3ConnectTransportProvider = Provider<T3ConnectTransport>((ref) => T3ConnectTransport(ref));

final _defaultRelayUri = Uri.parse('https://relay.t3.codes');
String _dpopKey(String accountId) =>
    't3.connect.account.${base64Url.encode(utf8.encode(accountId))}.dpop';

class _DpopStore implements T3DpopKeyStore {
  _DpopStore(this._store, this._key, this._persist);
  final SecretStore _store;
  final String _key;
  final Future<void> Function(Future<void> Function()) _persist;
  @override
  Future<String?> load() => _store.read(_key);
  @override
  Future<void> save(String privateJwkJson) => _persist(() => _store.write(_key, privateJwkJson));
}
