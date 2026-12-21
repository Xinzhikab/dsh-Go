import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:t3_client/t3_client.dart';
import 'package:test/test.dart';

// Envelopes mirror T3's pinned Effect RpcMessage.ts and RpcSerialization.layerJson.
// Domain fields mirror contracts/orchestrationV2.ts. These are not JSON-RPC frames.
class FakeSocket implements T3Socket {
  final inbound = StreamController<Object?>();
  final sent = <Map<String, dynamic>>[];
  final outbound = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  @override
  Stream<Object?> get messages => inbound.stream;
  @override
  void send(String text) {
    final frame = jsonDecode(text) as Map<String, dynamic>;
    sent.add(frame);
    outbound.add(frame);
  }

  void emit(Object frame) => inbound.add(jsonEncode(frame));
  @override
  Future<void> close() async {
    if (!inbound.isClosed) unawaited(inbound.close());
  }
}

void main() {
  late FakeSocket socket;
  late T3Rpc rpc;
  late Map<String, dynamic> fixtures;
  setUp(() async {
    fixtures = jsonDecode(await File('test/fixtures/effect_rpc.json').readAsString())
        as Map<String, dynamic>;
    socket = FakeSocket();
    rpc = T3Rpc(socket);
  });
  tearDown(() async {
    await rpc.close();
    await socket.outbound.close();
  });

  test('sends Effect request and decodes a successful unary exit', () async {
    final result = rpc.call('orchestration.dispatchCommand',
        (fixtures['request'] as Map<String, dynamic>)['payload'] as Map<String, dynamic>,
        mutation: true);
    expect(socket.sent.single, fixtures['request']);
    socket.emit(fixtures['success'] as Object);
    expect(await result, {'sequence': 84});
  });

  test('typed Fail cause is a definitive server rejection, not unknown', () async {
    final result = rpc.call('orchestration.dispatchCommand', {}, mutation: true);
    final assertion = expectLater(result,
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'EnvironmentAuthorizationError')
            .having((e) => e.outcomeUnknown, 'unknown', false)));
    socket.emit(fixtures['failure'] as Object);
    await assertion;
  });

  test('generic T3 dispatch Fail may follow commits and remains unknown', () async {
    final result = rpc.call('orchestration.dispatchCommand', {}, mutation: true);
    final checked = expectLater(result, throwsA(isA<T3OutcomeUnknownException>()));
    socket.emit({
      '_tag': 'Exit', 'requestId': '1',
      'exit': {'_tag': 'Failure', 'cause': [
        {'_tag': 'Fail', 'error': {'_tag': 'OrchestrationV2DispatchCommandError', 'message': 'host failed'}},
      ]},
    });
    await checked;
    expect(socket.sent.length, 1);
  });

  test('batched chunks preserve order, ACK once per chunk, cancel interrupts', () async {
    final values = <Map<String, dynamic>>[];
    final received = Completer<void>();
    final subscription = rpc.subscribe('orchestration.subscribeThread', {'threadId': 'thread:1'})
        .listen((value) {
      values.add(value);
      if (values.length == 2) received.complete();
    });
    final ack = socket.outbound.stream.firstWhere((f) => f['_tag'] == 'Ack');
    socket.emit([
      fixtures['chunk'],
      {'_tag': 'Chunk', 'requestId': '1', 'values': [{'kind': 'synchronized'}]},
    ]);
    await received.future;
    await ack;
    expect(values.first['sequence'], 83);
    expect(values.last['kind'], 'synchronized');
    expect(socket.sent.where((e) => e['_tag'] == 'Ack').length, 2);
    await subscription.cancel();
    expect(socket.sent.last, fixtures['interrupt']);
  });

  test('disconnect marks only sent mutations unknown, no automatic replay', () async {
    final write = rpc.call('orchestration.dispatchCommand', {}, mutation: true);
    final read = rpc.call('server.probe', {});
    final writeCheck = expectLater(write, throwsA(isA<T3OutcomeUnknownException>()));
    final readCheck = expectLater(read,
        throwsA(isA<T3Exception>().having((e) => e.outcomeUnknown, 'unknown', false)));
    await socket.close();
    await Future.wait([writeCheck, readCheck]);
    expect(socket.sent.length, 2);
    expect(rpc.isConnected, false);
  });

  test('malformed frame closes the connection without exposing its body', () async {
    final result = rpc.call('server.probe', {});
    final check = expectLater(result,
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'invalid_rpc_frame')));
    socket.inbound.add('secret reflected token');
    await check;
    expect(rpc.isConnected, false);
  });

  test('mutation timeout interrupts observation and reports unknown once', () async {
    await rpc.close();
    socket = FakeSocket();
    rpc = T3Rpc(socket, requestTimeout: Duration.zero);
    await expectLater(rpc.call('orchestration.dispatchCommand', {}, mutation: true),
        throwsA(isA<T3OutcomeUnknownException>()));
    expect(socket.sent.map((e) => e['_tag']), ['Request', 'Interrupt']);
  });

  test('heartbeat emits Effect Ping and closes an unresponsive socket', () async {
    await rpc.close();
    socket = FakeSocket();
    rpc = T3Rpc(socket,
        pingInterval: const Duration(milliseconds: 5),
        pingTimeout: const Duration(milliseconds: 10));
    final failure = Completer<T3Exception>();
    final sub = rpc.subscribe('orchestration.subscribeShell', {}).listen((_) {},
        onError: (Object e) => failure.complete(e as T3Exception));
    expect((await failure.future).code, 'heartbeat_timeout');
    expect(socket.sent.any((e) => e['_tag'] == 'Ping'), true);
    await sub.cancel();
  });
}
