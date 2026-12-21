import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:t3_client/t3_client.dart' show T3AccessToken, T3Client, T3Exception;

import '../remote/t3/t3_projection.dart';
import 'hosts_state.dart';
import 't3_hosts_state.dart';
import 't3_connect_state.dart';
import 't3_connect_transport.dart';

export '../remote/t3/t3_projection.dart';

enum T3Phase { connecting, live, disconnected }

class T3WorkspaceState {
  const T3WorkspaceState({this.phase = T3Phase.connecting, this.catalog = const T3Catalog(), this.threadId, this.detail,
    this.loadingThread = false, this.loadingHistory = false, this.writing = false, this.canOperate = false,
    this.errorCode, this.writeOutcomeUnknown = false});
  final T3Phase phase;
  final T3Catalog catalog;
  final String? threadId;
  final T3ThreadDetail? detail;
  final bool loadingThread;
  final bool loadingHistory;
  final bool writing;
  final bool canOperate;
  final String? errorCode;
  final bool writeOutcomeUnknown;

  T3WorkspaceState copyWith({T3Phase? phase, T3Catalog? catalog, String? Function()? threadId,
    T3ThreadDetail? Function()? detail, bool? loadingThread, bool? loadingHistory, bool? writing,
    bool? canOperate, String? Function()? errorCode, bool? writeOutcomeUnknown}) => T3WorkspaceState(
    phase: phase ?? this.phase, catalog: catalog ?? this.catalog, threadId: threadId == null ? this.threadId : threadId(),
    detail: detail == null ? this.detail : detail(), loadingThread: loadingThread ?? this.loadingThread,
    loadingHistory: loadingHistory ?? this.loadingHistory, writing: writing ?? this.writing,
    canOperate: canOperate ?? this.canOperate, errorCode: errorCode == null ? this.errorCode : errorCode(),
    writeOutcomeUnknown: writeOutcomeUnknown ?? this.writeOutcomeUnknown,
  );
}

class T3WorkspaceController extends Notifier<T3WorkspaceState> {
  T3Client? _client;
  final _subscriptions = <StreamSubscription<T3Json>>[];
  StreamSubscription<T3Json>? _thread;
  Timer? _renewal;
  int _epoch = 0;
  int _threadEpoch = 0;

  @override
  T3WorkspaceState build() {
    final environment = ref.watch(t3HostsProvider.select((state) => state.selected));
    if (environment?.isCloud == true) {
      ref.listen(t3ConnectProvider.select((value) => value.token?.accountId), (previous, next) {
        if (next != environment!.cloudAccountId && ref.mounted) _disconnected('cloud_account_mismatch');
      });
    }
    ref.onDispose(_release);
    if (environment != null) Future<void>.microtask(() async { if (ref.mounted) await reconnect(); });
    return const T3WorkspaceState();
  }

  void _release() {
    _epoch++;
    _threadEpoch++;
    _renewal?.cancel();
    _renewal = null;
    for (final subscription in _subscriptions) { unawaited(subscription.cancel()); }
    _subscriptions.clear();
    unawaited(_thread?.cancel());
    _thread = null;
    final client = _client;
    _client = null;
    // Disconnecting only releases observations; it never interrupts the host run.
    if (client != null) unawaited(client.close());
  }

  bool _owns(int epoch) => ref.mounted && epoch == _epoch;

  Future<void> reconnect({bool renewCloudToken = false}) async {
    final environment = ref.read(t3HostsProvider).selected;
    if (environment == null) return;
    final selectedThread = state.threadId;
    _release();
    final epoch = _epoch;
    state = state.copyWith(phase: T3Phase.connecting, writing: false, errorCode: () => null);
    try {
      final T3Client client;
      if (environment.isCloud) {
        final accountId = environment.cloudAccountId!;
        final connect = ref.read(t3ConnectProvider.notifier);
        final cloudToken = await connect.freshTokenForAccount(accountId);
        client = await ref.read(t3ConnectTransportProvider).clientFor(
          environment,
          cloudToken: cloudToken,
          renew: renewCloudToken,
          persist: (operation) => connect.persistForCurrentAccount(cloudToken, operation),
        );
      } else {
        client = ref.read(t3ClientFactoryProvider)(environment);
      }
      if (!_owns(epoch)) { await client.close(); return; }
      _client = client;
      final raw = await ref.read(secretStoreProvider).read(environment.secretKey);
      final pending = await ref.read(secretStoreProvider).read(environment.pendingWriteKey);
      if (!_owns(epoch)) return;
      state = state.copyWith(writeOutcomeUnknown: pending != null);
      if (raw == null && client.token == null) throw StateError('t3-pairing-required');
      final token = client.token ?? T3AccessToken.fromJson(t3Map(jsonDecode(raw!)));
      if (token.isExpired) throw StateError('t3-token-expired');
      if (client.token == null) client.restoreToken(token);
      await client.connect();
      if (!_owns(epoch)) return;
      final catalog = T3Catalog.snapshot(await client.shellSnapshot());
      if (!_owns(epoch)) return;
      state = state.copyWith(phase: T3Phase.live, catalog: catalog, canOperate: (client.token ?? token).allows('orchestration:operate'));
      if (environment.isCloud) {
        final remaining = (client.token ?? token).expiresAt.difference(DateTime.now().toUtc());
        final renewal = remaining > const Duration(hours: 1) ? const Duration(hours: 1) : remaining;
        _renewal = Timer(renewal > Duration.zero ? renewal : Duration.zero, () {
          if (_owns(epoch)) unawaited(reconnect(renewCloudToken: true));
        });
      }
      _subscriptions.add(client.subscribeShell(afterSequence: catalog.sequence).listen((item) {
        if (!_owns(epoch)) return;
        if (item['kind'] == 'snapshot-required') { _disconnected('t3-snapshot-required'); return; }
        try { state = state.copyWith(catalog: state.catalog.apply(item)); } catch (_) { _disconnected('t3-invalid-shell-event'); }
      }, onError: (Object error) { if (_owns(epoch)) _disconnected(_code(error)); },
        onDone: () { if (_owns(epoch)) _disconnected('t3-stream-closed'); }));
      _subscriptions.add(client.subscribeServerConfig().listen((item) {
        if (!_owns(epoch)) return;
        final config = item['config'];
        if (config is Map && config['environment'] is Map && (config['environment'] as Map)['environmentId'] != environment.environmentId) {
          _disconnected('t3-environment-mismatch');
        }
      }, onError: (Object error) { if (_owns(epoch)) _disconnected(_code(error)); }));
      if (selectedThread != null) await selectThread(selectedThread);
    } catch (error) {
      if (_client != null && !_client!.isConnected) {
        unawaited(_client!.close());
        _client = null;
      }
      if (_owns(epoch)) _disconnected(_code(error));
    }
  }

  void _disconnected(String code) {
    if (!ref.mounted) return;
    _release();
    state = state.copyWith(phase: T3Phase.disconnected, writing: false, writeOutcomeUnknown: state.writeOutcomeUnknown || state.writing,
      loadingThread: false, loadingHistory: false, errorCode: () => code);
  }

  Future<void> selectThread(String id) async {
    final client = _client;
    if (client == null || state.phase != T3Phase.live) return;
    final epoch = _epoch;
    final threadEpoch = ++_threadEpoch;
    await _thread?.cancel();
    if (!_owns(epoch) || threadEpoch != _threadEpoch) return;
    state = state.copyWith(threadId: () => id, detail: () => null, loadingThread: true, loadingHistory: false, errorCode: () => null);
    try {
      final detail = T3ThreadDetail.snapshot(await client.threadSnapshot(id));
      if (!_owns(epoch) || threadEpoch != _threadEpoch) return;
      state = state.copyWith(detail: () => detail, loadingThread: false);
      _thread = client.subscribeThread(id, afterSequence: detail.sequence).listen((item) {
        if (!_owns(epoch) || threadEpoch != _threadEpoch) return;
        try { state = state.copyWith(detail: () => state.detail!.apply(item)); }
        catch (_) { _disconnected('t3-thread-out-of-sync'); }
      }, onError: (Object error) { if (_owns(epoch) && threadEpoch == _threadEpoch) _disconnected(_code(error)); },
        onDone: () { if (_owns(epoch) && threadEpoch == _threadEpoch) _disconnected('t3-stream-closed'); });
    } catch (error) {
      if (_owns(epoch) && threadEpoch == _threadEpoch) state = state.copyWith(loadingThread: false, errorCode: () => _code(error));
    }
  }

  Future<void> loadHistory() async {
    final client = _client;
    final cursor = state.detail?.cursor;
    final id = state.threadId;
    if (client == null || cursor == null || id == null || state.loadingHistory) return;
    final epoch = _epoch;
    final threadEpoch = _threadEpoch;
    state = state.copyWith(loadingHistory: true);
    try {
      final page = await client.threadHistory(id, cursor: cursor);
      if (_owns(epoch) && threadEpoch == _threadEpoch) state = state.copyWith(detail: () => state.detail!.history(page), loadingHistory: false);
    } catch (error) {
      if (_owns(epoch) && threadEpoch == _threadEpoch) state = state.copyWith(loadingHistory: false, errorCode: () => _code(error));
    }
  }

  static String _id() => 'dsh-go-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(0x7fffffff)}';

  Future<bool> _write(Future<dynamic> Function(T3Client client, String threadId) action) async {
    final client = _client;
    final id = state.threadId;
    if (client == null || id == null || state.phase != T3Phase.live || !state.canOperate || state.writing || state.writeOutcomeUnknown) return false;
    final epoch = _epoch;
    final environment = ref.read(t3HostsProvider).selected!;
    final secrets = ref.read(secretStoreProvider);
    state = state.copyWith(writing: true, errorCode: () => null);
    try {
      // Persist before dispatch so leaving the surface or killing the app cannot
      // turn an unconfirmed mutation into a fresh send with a new command ID.
      await secrets.write(environment.pendingWriteKey, 'pending');
      if (!_owns(epoch)) return false;
      await action(client, id);
      await secrets.delete(environment.pendingWriteKey);
      if (_owns(epoch)) state = state.copyWith(writing: false);
      return true;
    } catch (error) {
      final unknown = error is! T3Exception || error.outcomeUnknown;
      if (!unknown) await secrets.delete(environment.pendingWriteKey);
      if (_owns(epoch)) state = state.copyWith(writing: false, writeOutcomeUnknown: unknown, errorCode: () => _code(error));
      return false;
    }
  }

  Future<bool> send(String text) => _write((client, id) => client.dispatchMessage(commandId: _id(), threadId: id, messageId: _id(), text: text));
  Future<bool> interrupt() {
    final run = state.detail?.activeRunId;
    if (run == null) return Future.value(false);
    return _write((client, id) => client.interruptRun(commandId: _id(), threadId: id, runId: run));
  }
  Future<bool> respond(String requestId, {String? decision, T3Json? answers}) => _write((client, id) => client.respondRuntimeRequest(
    commandId: _id(), threadId: id, requestId: requestId, decision: decision, answers: answers,
  ));

  /// Acknowledges uncertainty, not permission to replay the previous write.
  Future<void> acknowledgeUnknown() async {
    final environment = ref.read(t3HostsProvider).selected;
    if (environment == null) return;
    final epoch = _epoch;
    try {
      await ref.read(secretStoreProvider).delete(environment.pendingWriteKey);
      if (_owns(epoch)) state = state.copyWith(writeOutcomeUnknown: false, errorCode: () => null);
    } catch (_) {
      if (_owns(epoch)) state = state.copyWith(errorCode: () => 't3-storage-write-failed');
    }
  }

  static String _code(Object error) => error is T3Exception ? error.code : error is StateError ? error.message.toString() : 't3-operation-failed';
}

final t3WorkspaceProvider = NotifierProvider.autoDispose<T3WorkspaceController, T3WorkspaceState>(T3WorkspaceController.new);
