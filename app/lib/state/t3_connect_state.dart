import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:t3_client/t3_client.dart';

import '../remote/t3/clerk_auth.dart';
import 'hosts_state.dart';
import 't3_hosts_state.dart';
import 't3_connect_transport.dart';

final t3CloudAuthProvider = Provider<CloudAuthClient>((ref) {
  final client = NativeClerkAuthClient();
  ref.onDispose(() => unawaited(client.close()));
  return client;
});

final t3CloudEnvironmentsProvider = Provider<CloudEnvironmentClient>((ref) {
  final client = CloudEnvironmentClient();
  ref.onDispose(() => unawaited(client.close()));
  return client;
});

typedef T3ConnectStatusReader = Future<T3RelayStatus> Function(CloudToken token, CloudEnvironment environment);
final t3ConnectStatusReaderProvider = Provider<T3ConnectStatusReader>((ref) {
  final transport = ref.read(t3ConnectTransportProvider);
  return transport.status;
});

enum T3ConnectPhase { loading, signedOut, authorizing, signedIn }

class T3ConnectState {
  const T3ConnectState({this.phase = T3ConnectPhase.loading, this.token, this.authorization,
    this.environments = const [], this.statuses = const {}, this.refreshing = false,
    this.connectingId, this.errorCode});
  final T3ConnectPhase phase;
  final CloudToken? token;
  final CloudDeviceAuthorization? authorization;
  final List<CloudEnvironment> environments;
  /// Missing status is unknown, never implicitly online.
  final Map<String, String> statuses;
  final bool refreshing;
  final String? connectingId;
  final String? errorCode;
}

class T3ConnectController extends Notifier<T3ConnectState> {
  static const tokenKey = 't3.connect.cloud-token';
  static String dpopKey(String accountId) => 't3.connect.account.${base64Url.encode(utf8.encode(accountId))}.dpop';
  late Future<void> ready;
  int _generation = 0;
  CloudAuthorizationCancellation? _cancellation;
  Future<void> _mutations = Future.value();

  @override
  T3ConnectState build() {
    ref.onDispose(() { _generation++; _cancellation?.cancel(); });
    ready = _restore();
    return const T3ConnectState();
  }

  bool _current(int generation) => ref.mounted && generation == _generation;

  // Credential writes, connection installation and local sign-out share a queue:
  // a late network result cannot restore credentials after sign-out wins.
  Future<void> _mutate(Future<void> Function() operation) {
    final next = _mutations.then((_) => operation());
    _mutations = next.then((_) {}, onError: (Object error, StackTrace stack) {});
    return next;
  }

  String _code(Object error) => error is T3Exception ? error.code : 't3-connect-failed';

  /// Account id alone is not a generation guard: signing out and signing back
  /// into the same account must not let an old request write into the new one.
  bool isCurrentAccount(CloudToken token) => ref.mounted && identical(state.token, token);

  Future<void> persistForCurrentAccount(CloudToken token, Future<void> Function() operation) async {
    final generation = _generation;
    await _mutate(() async {
      if (!_current(generation) || !isCurrentAccount(token)) return;
      await operation();
    });
  }

  Future<CloudToken> freshTokenForAccount(String accountId) async {
    final auth = ref.read(t3CloudAuthProvider);
    if (auth is NativeClerkAuthClient) {
      final refreshed = await auth.freshToken();
      if (refreshed.accountId != accountId) {
        throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
      }
      if (ref.mounted && state.token != null && state.token!.accountId == accountId) {
        state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: refreshed,
          environments: state.environments, statuses: state.statuses);
      }
      await persistForCurrentAccount(state.token ?? refreshed, () async {
        await ref.read(secretStoreProvider).write(tokenKey, jsonEncode(refreshed.toJson()));
      });
      return refreshed;
    }
    final current = state.token;
    if (current == null || current.accountId != accountId) {
      throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
    }
    if (!current.isExpired) return current;
    final refreshed = await ref.read(t3CloudAuthProvider).refresh(current);
    if (refreshed.accountId != accountId || !isCurrentAccount(current)) {
      throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
    }
    await persistForCurrentAccount(current, () async {
      await ref.read(secretStoreProvider).write(tokenKey, jsonEncode(refreshed.toJson()));
    });
    if (ref.mounted && isCurrentAccount(current)) {
      state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: refreshed,
        environments: state.environments, statuses: state.statuses);
    }
    return refreshed;
  }

  Future<void> _restore() async {
    final generation = _generation;
    try {
      final auth = ref.read(t3CloudAuthProvider);
      if (auth is NativeClerkAuthClient) {
        final account = await auth.currentAccount();
        if (!_current(generation)) return;
        if (account == null) {
          await ref.read(secretStoreProvider).delete(tokenKey);
          state = const T3ConnectState(phase: T3ConnectPhase.signedOut);
          return;
        }
        final token = await auth.freshToken();
        if (token.accountId != account.id) {
          throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
        }
        await _accept(token, generation);
        return;
      }
      final raw = await ref.read(secretStoreProvider).read(tokenKey);
      if (!_current(generation)) return;
      if (raw == null) {
        state = const T3ConnectState(phase: T3ConnectPhase.signedOut);
        return;
      }
      var token = CloudToken.fromJson(Map<String, dynamic>.from(jsonDecode(raw) as Map));
      if (token.accountId == null || token.accountId!.isEmpty) throw StateError('cloud-identity-required');
      if (token.isExpired) token = await ref.read(t3CloudAuthProvider).refresh(token);
      if (!_current(generation)) return;
      await _accept(token, generation);
    } catch (error) {
      if (_current(generation)) state = T3ConnectState(phase: T3ConnectPhase.signedOut, errorCode: _code(error));
    }
  }

  Future<void> signIn() async {
    await ready;
    if (!ref.mounted) return;
    await signOut(revoke: false);
    if (!ref.mounted) return;
    final generation = ++_generation;
    final cancellation = _cancellation = CloudAuthorizationCancellation();
    state = const T3ConnectState(phase: T3ConnectPhase.authorizing);
    try {
      final auth = ref.read(t3CloudAuthProvider);
      if (auth is NativeClerkAuthClient) {
        final token = await auth.signInNative();
        if (_current(generation)) await _accept(token, generation);
        return;
      }
      final authorization = await auth.beginDeviceAuthorization();
      if (!_current(generation)) return;
      state = T3ConnectState(phase: T3ConnectPhase.authorizing, authorization: authorization);
      final token = await auth.pollDeviceAuthorization(authorization, cancellation: cancellation);
      if (_current(generation)) await _accept(token, generation);
    } on CloudAuthorizationCancelled {
      if (_current(generation)) state = const T3ConnectState(phase: T3ConnectPhase.signedOut);
    } catch (error) {
      if (_current(generation)) state = T3ConnectState(phase: T3ConnectPhase.signedOut, errorCode: _code(error));
    }
  }

  /// Used by the transport seam before cloud calls that may outlive a page.
  Future<CloudToken> tokenForTransport(String accountId) => freshTokenForAccount(accountId);

  void cancelAuthorization() {
    _generation++;
    _cancellation?.cancel();
    state = const T3ConnectState(phase: T3ConnectPhase.signedOut);
  }

  Future<void> _accept(CloudToken token, int generation) async {
    if (token.accountId == null || token.accountId!.isEmpty) throw StateError('cloud-identity-required');
    await _mutate(() async {
      if (!_current(generation)) return;
      await ref.read(secretStoreProvider).write(tokenKey, jsonEncode(token.toJson()));
    });
    if (!_current(generation)) return;
    state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: token);
    await refreshEnvironments();
  }

  Future<void> refreshEnvironments() async {
    final generation = _generation;
    var token = state.token;
    if (token == null || state.refreshing) return;
    state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: token, refreshing: true);
    try {
      final accountId = token.accountId;
      final auth = ref.read(t3CloudAuthProvider);
      if (auth is NativeClerkAuthClient) {
        token = await auth.freshToken();
      } else if (token.isExpired) {
        token = await auth.refresh(token);
      }
      if (token.accountId != accountId) throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
      if (auth is NativeClerkAuthClient || token.isExpired == false && state.token != token) {
        await _mutate(() async {
          if (_current(generation)) await ref.read(secretStoreProvider).write(tokenKey, jsonEncode(token!.toJson()));
        });
      }
      if (!_current(generation)) return;
      final environments = await ref.read(t3CloudEnvironmentsProvider).listEnvironments(token);
      if (!_current(generation)) return;
      if (environments.any((environment) => environment.accountId != token!.accountId)) {
        throw const T3Exception('cloud_account_mismatch', 'Cloud identity changed.');
      }
      state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: token, environments: environments);
      final statuses = <String, String>{};
      for (final environment in environments) {
        try {
          final result = await ref.read(t3ConnectStatusReaderProvider)(token, environment);
          if (!_current(generation)) return;
          if (result.environmentId != environment.environmentId) throw StateError('cloud-environment-mismatch');
          statuses[environment.environmentId] = result.status;
        } catch (_) {
          statuses[environment.environmentId] = 'unknown';
        }
        if (!_current(generation)) return;
        state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: token,
          environments: environments, statuses: Map.unmodifiable(statuses));
      }
    } catch (error) {
      // A failed list/identity/refresh has no trustworthy presence projection.
      if (_current(generation)) state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: token, errorCode: _code(error));
    }
  }

  Future<bool> connect(CloudEnvironment environment) async {
    final generation = _generation;
    var token = state.token;
    if (token == null || environment.accountId != token.accountId || state.connectingId != null) return false;
    if (ref.read(t3CloudAuthProvider) is NativeClerkAuthClient) {
      token = await freshTokenForAccount(token.accountId!);
      if (!_current(generation)) return false;
    }
    final currentToken = token;
    state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: currentToken,
      environments: state.environments, statuses: state.statuses, connectingId: environment.environmentId);
    try {
      // The connector may use [persistForCurrentAccount], which itself queues
      // secure writes. Keep the network exchange outside this queue to avoid a
      // self-await deadlock; generation checks make late results harmless.
      if (!_current(generation)) return false;
      await ref.read(t3ConnectConnectorProvider)(currentToken, environment);
      if (!_current(generation)) return false;
      await _mutate(() async {
        if (!_current(generation) || !isCurrentAccount(currentToken)) return;
        final id = base64Url.encode(utf8.encode('${environment.accountId}/${environment.environmentId}'));
        await ref.read(t3HostsProvider.notifier).saveCloudEnvironment(T3Environment(
          id: id,
          name: environment.label,
          baseUri: environment.httpBaseUri,
          environmentId: environment.environmentId,
          cloudAccountId: environment.accountId,
          providerKind: environment.providerKind,
          wsBaseUri: environment.wsBaseUri,
          linkedAt: environment.linkedAt,
        ));
      });
      return _current(generation);
    } catch (error) {
      if (_current(generation)) {
        state = T3ConnectState(phase: T3ConnectPhase.signedIn, token: currentToken,
          environments: state.environments, statuses: state.statuses, errorCode: _code(error));
      }
      return false;
    } finally {
      if (_current(generation) && state.connectingId != null) {
        state = T3ConnectState(phase: T3ConnectPhase.signedIn,
            token: currentToken, environments: state.environments, statuses: state.statuses);
      }
    }
  }

  Future<void> signOut({bool revoke = true}) async {
    final token = state.token;
    final generation = ++_generation;
    _cancellation?.cancel();
    state = const T3ConnectState(phase: T3ConnectPhase.signedOut);
    try {
      await _mutate(() async {
        final store = ref.read(secretStoreProvider);
        await store.delete(tokenKey);
        if (token?.accountId != null) await store.delete(dpopKey(token!.accountId!));
        await ref.read(t3HostsProvider.notifier).clearCloudEnvironments();
      });
      final auth = ref.read(t3CloudAuthProvider);
      if (auth is NativeClerkAuthClient) {
        await auth.signOutNative();
      } else if (revoke && token != null) {
        await auth.revoke(token);
      }
    } catch (error) {
      if (_current(generation)) state = T3ConnectState(phase: T3ConnectPhase.signedOut, errorCode: _code(error));
    }
  }
}

final t3ConnectProvider = NotifierProvider<T3ConnectController, T3ConnectState>(T3ConnectController.new);
