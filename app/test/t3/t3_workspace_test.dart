import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/t3_hosts_state.dart';
import 'package:dsh_app/state/t3_workspace_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:t3_client/t3_client.dart' show T3AccessToken, T3Client, T3OutcomeUnknownException;

class FakeT3Client extends T3Client {
  FakeT3Client() : super(baseUri: Uri.parse('https://t3.example.com'));
  final shell = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final thread = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  final config = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  int dispatches = 0;
  int interruptions = 0;
  int? threadCursor;
  String? dispatchThread;
  bool unknown = false;
  Completer<Map<String, dynamic>>? pendingWrite;
  Completer<Map<String, dynamic>>? pendingHistory;

  @override
  Future<void> connect() async {}
  @override
  Future<Map<String, dynamic>> shellSnapshot() async => {'snapshotSequence': 10, 'projects': [], 'threads': [{'id': 'original-thread', 'title': 'Original'}], 'archivedThreads': []};
  @override
  Stream<Map<String, dynamic>> subscribeShell({int? afterSequence}) => shell.stream;
  @override
  Stream<Map<String, dynamic>> subscribeServerConfig() => config.stream;
  @override
  Future<Map<String, dynamic>> threadSnapshot(String threadId, {bool bounded = true}) async => {
    'snapshotSequence': 20, 'historyCursor': 'opaque', 'hasMoreHistory': true,
    'projection': {'thread': {'id': threadId, 'title': 'Original'}, 'messages': [], 'turnItems': [], 'runs': [{'id': 'run', 'status': 'running'}], 'runtimeRequests': []},
  };
  @override
  Stream<Map<String, dynamic>> subscribeThread(String threadId, {int? afterSequence}) { threadCursor = afterSequence; return thread.stream; }
  @override
  Future<Map<String, dynamic>> threadHistory(String threadId, {required String cursor}) => pendingHistory!.future;
  @override
  Future<Map<String, dynamic>> dispatchMessage({required String commandId, required String threadId, required String messageId,
    required String text, Map<String, dynamic> dispatchMode = const {'type': 'start_immediately'}, Map<String, dynamic>? modelSelection}) async {
    dispatches++;
    dispatchThread = threadId;
    if (unknown) throw const T3OutcomeUnknownException();
    if (pendingWrite != null) return pendingWrite!.future;
    return {'sequence': 21};
  }
  @override
  Future<Map<String, dynamic>> interruptRun({required String commandId, required String threadId, required String runId}) async {
    interruptions++;
    return {'sequence': 22};
  }
  @override
  Future<void> close() async {
    if (pendingWrite != null && !pendingWrite!.isCompleted) pendingWrite!.completeError(const T3OutcomeUnknownException());
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final environment = T3Environment(id: 'env', name: 'T3', baseUri: Uri.parse('https://t3.example.com'), environmentId: 'server-env');
  late MemorySecretStore secrets;
  late List<FakeT3Client> clients;
  late ProviderContainer container;

  Future<void> drain() async { for (var i = 0; i < 12; i++) { await Future<void>.delayed(Duration.zero); } }

  setUp(() async {
    SharedPreferences.setMockInitialValues({T3HostsController.prefsKey: jsonEncode({'selectedId': 'env', 'environments': [environment.toJson()]})});
    secrets = MemorySecretStore({environment.secretKey: jsonEncode(T3AccessToken(accessToken: 'test-secret',
      expiresAt: DateTime.utc(2099), scopes: ['orchestration:read', 'orchestration:operate']).toJson())});
    clients = [];
    container = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(secrets),
      t3ClientFactoryProvider.overrideWithValue((_) { final client = FakeT3Client(); clients.add(client); return client; })]);
    await container.read(t3HostsProvider.notifier).ready;
  });

  tearDown(() async {
    container.dispose();
    for (final client in clients) { await client.shell.close(); await client.thread.close(); await client.config.close(); }
  });

  test('opens original thread snapshot and resumes at its cursor; sends and stops on T3 only', () async {
    final listener = container.listen(t3WorkspaceProvider, (_, _) {});
    addTearDown(listener.close);
    await drain();
    final controller = container.read(t3WorkspaceProvider.notifier);
    await controller.selectThread('original-thread');
    expect(clients.single.threadCursor, 20);
    expect(await controller.send('hello'), isTrue);
    expect(clients.single.dispatchThread, 'original-thread');
    expect(await controller.interrupt(), isTrue);
    expect(clients.single.interruptions, 1);
    expect(secrets.values.containsKey(environment.pendingWriteKey), isFalse);
    listener.close();
    await drain();
    expect(clients.single.interruptions, 1, reason: 'Disposal cancels observations, not runs.');
  });

  test('unknown writes block new command IDs and survive reconnect', () async {
    final listener = container.listen(t3WorkspaceProvider, (_, _) {});
    addTearDown(listener.close);
    await drain();
    final controller = container.read(t3WorkspaceProvider.notifier);
    await controller.selectThread('original-thread');
    clients.single.unknown = true;
    expect(await controller.send('hello'), isFalse);
    expect(await controller.send('hello'), isFalse);
    expect(clients.single.dispatches, 1);
    expect(secrets.values[environment.pendingWriteKey], 'pending');
    await controller.reconnect();
    expect(container.read(t3WorkspaceProvider).writeOutcomeUnknown, isTrue);
    expect(await controller.send('hello'), isFalse);
    expect(clients.last.dispatches, 0);
  });

  test('socket loss during a write retains uncertainty before canceling observers', () async {
    final listener = container.listen(t3WorkspaceProvider, (_, _) {});
    addTearDown(listener.close);
    await drain();
    final controller = container.read(t3WorkspaceProvider.notifier);
    await controller.selectThread('original-thread');
    final client = clients.single;
    client.pendingWrite = Completer();
    final send = controller.send('hello');
    await drain();
    client.shell.addError(StateError('connection lost'));
    expect(await send, isFalse);
    expect(container.read(t3WorkspaceProvider).writeOutcomeUnknown, isTrue);
    expect(secrets.values[environment.pendingWriteKey], 'pending');
  });

  test('switching threads while history loads clears its busy flag', () async {
    final listener = container.listen(t3WorkspaceProvider, (_, _) {});
    addTearDown(listener.close);
    await drain();
    final controller = container.read(t3WorkspaceProvider.notifier);
    await controller.selectThread('original-thread');
    clients.single.pendingHistory = Completer();
    final history = controller.loadHistory();
    await controller.selectThread('second-thread');
    expect(container.read(t3WorkspaceProvider).loadingHistory, isFalse);
    clients.single.pendingHistory!.complete({'messages': [], 'items': [], 'nextCursor': null, 'hasMoreHistory': false});
    await history;
    expect(container.read(t3WorkspaceProvider).threadId, 'second-thread');
  });

  test('pairing stores only token in secret store and no credential in preferences', () async {
    expect((await SharedPreferences.getInstance()).getString(T3HostsController.prefsKey), isNot(contains('test-secret')));
    await container.read(t3HostsProvider.notifier).select(null);
    expect(container.read(t3HostsProvider).selected, isNull);
    expect(secrets.values[environment.secretKey], contains('test-secret'));
  });
}
