import 'dart:async';
import 'dart:convert';

import 'package:t3_client/t3_client.dart';
import 'package:test/test.dart';

import 'rpc_test.dart' show FakeSocket;

const environment = <String, dynamic>{
  'environmentId': 'environment:host',
  'label': 'Development host',
  'serverVersion': 'test',
  'orchestrationProtocolVersion': 2,
  'platform': {'os': 'linux', 'arch': 'arm64'},
  'capabilities': {'repositoryIdentity': false},
};
const sessionState = <String, dynamic>{
  'authenticated': true,
  'auth': {'policy': 'remote-reachable'},
  'sessionMethod': 'bearer-access-token',
  'scopes': ['orchestration:read', 'orchestration:operate'],
  'permissions': ['orchestration:read', 'orchestration:operate'],
};

class RecordedRequest {
  RecordedRequest(this.method, this.uri, this.headers, this.body);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;
}

class FakeTransport implements T3Transport {
  final requests = <RecordedRequest>[];
  final socket = FakeSocket();
  final responses = <String, T3HttpResponse>{};
  final sockets = <Uri>[];
  bool autoConfig = true;
  Map<String, dynamic> socketEnvironment = environment;

  FakeTransport() {
    socket.outbound.stream.listen((frame) {
      if (frame['_tag'] == 'Request' && frame['tag'] == 'server.getConfig' && autoConfig) {
        socket.emit({
          '_tag': 'Exit',
          'requestId': frame['id'],
          'exit': {'_tag': 'Success', 'value': {'environment': socketEnvironment}},
        });
      }
    });
  }

  @override
  Future<T3HttpResponse> request(String method, Uri uri,
      {Map<String, String> headers = const {}, String? body}) async {
    requests.add(RecordedRequest(method, uri, headers, body));
    final overridden = responses[uri.path];
    if (overridden != null) return overridden;
    final Object value = switch (uri.path) {
      '/.well-known/t3/environment' => environment,
      '/oauth/token' => {
          'access_token': 'issued-secret',
          'issued_token_type': 'urn:ietf:params:oauth:token-type:access_token',
          'token_type': 'Bearer',
          'expires_in': 3600,
          'scope': 'orchestration:read orchestration:operate',
        },
      '/api/auth/session' => sessionState,
      '/api/auth/websocket-ticket/rpc' || '/api/auth/websocket-ticket' =>
        {'ticket': 'short-ticket', 'expiresAt': '2099-01-01T00:00:00Z'},
      '/api/projects' => {'projects': []},
      '/api/orchestration/shell' => {'snapshotSequence': 80, 'projects': [], 'threads': []},
      _ => {
          'snapshotSequence': 83,
          'projection': {'messages': []},
          'historyCursor': 'opaque:/?cursor',
          'hasMoreHistory': true,
        },
    };
    return T3HttpResponse(200, jsonEncode(value));
  }

  @override
  Future<T3Socket> connect(Uri uri) async {
    sockets.add(uri);
    return socket;
  }

  @override
  Future<void> close() => socket.close();
}

T3AccessToken savedToken({List<String>? permissions}) => T3AccessToken(
      accessToken: 'saved-secret',
      expiresAt: DateTime.utc(2099),
      scopes: ['orchestration:read', 'orchestration:operate'],
      permissions: permissions,
    );

void main() {
  late FakeTransport transport;
  late T3Client client;
  setUp(() {
    transport = FakeTransport();
    client = T3Client(
        baseUri: Uri.parse('https://host.example'),
        expectedEnvironmentId: 'environment:host',
        transport: transport);
  });
  tearDown(() async {
    await client.close();
    await transport.socket.outbound.close();
  });

  test('explicit pairing uses the official form exchange, then exact session permissions', () async {
    final token = await client.pair(credential: 'one-time-code');
    expect(token.allows('orchestration:operate'), true);
    final exchange = transport.requests[1];
    expect(exchange.uri.path, '/oauth/token');
    expect(exchange.headers['content-type'], 'application/x-www-form-urlencoded');
    expect(exchange.headers.containsKey('authorization'), false);
    final form = Uri.splitQueryString(exchange.body!);
    expect(form['grant_type'], 'urn:ietf:params:oauth:grant-type:token-exchange');
    expect(form['subject_token_type'], 'urn:t3:params:oauth:token-type:environment-bootstrap');
    expect(form['scope'], 'orchestration:read orchestration:operate');
    expect(form['client_device_type'], 'mobile');
    expect(transport.requests.last.headers['authorization'], 'Bearer issued-secret');
    expect(T3AccessToken.fromJson(token.toJson()).toJson(), token.toJson());
    expect(token.toString(), isNot(contains('issued-secret')));
  });

  test('pairing consumed token remains recoverable when session lookup fails', () async {
    transport.responses['/api/auth/session'] = const T3HttpResponse(503, '{}');
    await expectLater(client.pair(credential: 'one-time-code'), throwsA(isA<T3Exception>()));
    expect(client.token?.accessToken, 'issued-secret');
    expect(transport.requests.where((r) => r.uri.path == '/oauth/token').length, 1);
  });

  test('token exchange server failure is unknown and never consumes the pairing again automatically', () async {
    transport.responses['/oauth/token'] = const T3HttpResponse(500, '{}');
    await expectLater(client.pair(credential: 'one-time-code'),
        throwsA(isA<T3OutcomeUnknownException>()));
    expect(transport.requests.where((r) => r.uri.path == '/oauth/token').length, 1);
  });

  test('environment mismatch fails before sending any credential', () async {
    transport.responses['/.well-known/t3/environment'] = T3HttpResponse(200,
        jsonEncode({...environment, 'environmentId': 'environment:other'}));
    client.restoreToken(savedToken());
    await expectLater(client.connect(),
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'environment_mismatch')));
    expect(transport.requests.length, 1);
    expect(transport.requests.single.headers.containsKey('authorization'), false);
    expect(transport.sockets, isEmpty);
  });

  test('protocol mismatch is not silently downgraded', () async {
    transport.responses['/.well-known/t3/environment'] = T3HttpResponse(200,
        jsonEncode({...environment, 'orchestrationProtocolVersion': 1}));
    await expectLater(client.pair(credential: 'code'),
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'unsupported_protocol')));
    expect(transport.requests.length, 1);
  });

  test('does not use DPoP or unsafe-no-auth as Bearer fallback', () async {
    transport.responses['/oauth/token'] = const T3HttpResponse(200,
        '{"token_type":"DPoP","access_token":"never-use","expires_in":3600,"scope":"orchestration:read"}');
    await expectLater(client.pair(credential: 'code'),
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'unsupported_auth')));
    expect(client.token, isNull);
  });

  test('unsafe-no-auth host is rejected even if it echoes authenticated', () async {
    client.restoreToken(savedToken());
    transport.responses['/api/auth/session'] = T3HttpResponse(200, jsonEncode({
      ...sessionState, 'auth': {'policy': 'unsafe-no-auth'},
    }));
    await expectLater(client.connect(),
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'unsupported_auth')));
    expect(transport.sockets, isEmpty);
  });

  test('ticket auth keeps long lived token out of socket URLs and validates socket environment', () async {
    client.restoreToken(savedToken());
    await client.connect();
    expect(client.isConnected, true);
    expect(client.serverConfig?['environment'], environment);
    final socketUri = transport.sockets.single;
    expect(socketUri.scheme, 'wss');
    expect(socketUri.path, '/ws');
    expect(socketUri.queryParameters['wsTicket'], 'short-ticket');
    expect(socketUri.queryParameters['orchestrationProtocol'], '2');
    expect(socketUri.toString(), isNot(contains('saved-secret')));
  });

  test('websocket ticket compatibility fallback is exactly 404 only', () async {
    client.restoreToken(savedToken());
    transport.responses['/api/auth/websocket-ticket/rpc'] = const T3HttpResponse(404, '{}');
    await client.connect();
    expect(transport.requests.any((r) => r.uri.path == '/api/auth/websocket-ticket'), true);
  });

  test('forbidden ticket is not retried using legacy route', () async {
    client.restoreToken(savedToken());
    transport.responses['/api/auth/websocket-ticket/rpc'] = const T3HttpResponse(403, '{"code":"insufficient_scope"}');
    await expectLater(client.connect(), throwsA(isA<T3Exception>()));
    expect(transport.requests.any((r) => r.uri.path == '/api/auth/websocket-ticket'), false);
  });

  test('socket environment mismatch prevents readiness', () async {
    client.restoreToken(savedToken());
    transport.socketEnvironment = {...environment, 'environmentId': 'environment:other'};
    await expectLater(client.connect(),
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'environment_mismatch')));
    expect(client.isConnected, false);
  });

  test('exact empty permissions deny writes despite legacy scopes', () async {
    client.restoreToken(savedToken(permissions: []));
    await expectLater(client.interruptRun(commandId: 'c', threadId: 't', runId: 'r'),
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'insufficient_scope')));
    expect(transport.socket.sent, isEmpty);
  });

  test('HTTP bounded snapshot and opaque history cursor use scoped protocol routes', () async {
    client.restoreToken(savedToken());
    await client.threadSnapshot('thread:one');
    expect(transport.requests.last.uri.path, '/api/orchestration/threads/thread:one/bounded');
    await client.threadHistory('thread:one', cursor: 'opaque:/? +&=');
    expect(transport.requests.last.uri.queryParameters['cursor'], 'opaque:/? +&=');
    expect(transport.requests.last.headers['x-t3-orchestration-protocol'], '2');
    await client.threadSnapshot('thread:a/b +%');
    expect(transport.requests.last.uri.pathSegments,
        ['api', 'orchestration', 'threads', 'thread:a/b +%', 'bounded']);
  });

  test('dispatch payload matches the actual command union and result shape', () async {
    client.restoreToken(savedToken());
    await client.connect();
    final result = client.dispatchMessage(
        commandId: 'command:1', threadId: 'thread:one', messageId: 'message:one', text: 'hello');
    final request = transport.socket.sent.last;
    expect(request['tag'], 'orchestration.dispatchCommand');
    expect(request['payload'], {
      'type': 'message.dispatch', 'commandId': 'command:1', 'threadId': 'thread:one',
      'messageId': 'message:one', 'text': 'hello', 'attachments': [],
      'createdBy': 'user', 'creationSource': 'mobile',
      'dispatchMode': {'type': 'start_immediately'},
    });
    transport.socket.emit({
      '_tag': 'Exit', 'requestId': request['id'],
      'exit': {'_tag': 'Success', 'value': {'sequence': 87}},
    });
    expect(await result, {'sequence': 87});
  });

  test('resubscription sends the caller committed cursor without guessing continuity', () async {
    client.restoreToken(savedToken());
    await client.connect();
    final sub = client.subscribeThread('thread:one', afterSequence: 83).listen((_) {});
    expect(transport.socket.sent.last['payload'], {
      'threadId': 'thread:one', 'afterSequence': 83,
      'requestCompletionMarker': true, 'acceptBoundedSnapshot': true,
    });
    await sub.cancel();
    expect(transport.socket.sent.last['_tag'], 'Interrupt');
  });

  test('interrupt and user-approved runtime response use the official flat command fields', () async {
    client.restoreToken(savedToken());
    await client.connect();
    final interrupted = client.interruptRun(commandId: 'stop:1', threadId: 't', runId: 'r');
    final stopFrame = transport.socket.sent.last;
    expect(stopFrame['payload'], {
      'type': 'run.interrupt', 'commandId': 'stop:1', 'threadId': 't', 'runId': 'r',
    });
    transport.socket.emit({
      '_tag': 'Exit', 'requestId': stopFrame['id'],
      'exit': {'_tag': 'Success', 'value': {'sequence': 88}},
    });
    await interrupted;
    final answered = client.respondRuntimeRequest(
        commandId: 'answer:1', threadId: 't', requestId: 'request:1',
        answers: {'question:1': 'Yes'}, feedback: 'Reviewed by the user');
    final answerFrame = transport.socket.sent.last;
    expect(answerFrame['payload'], {
      'type': 'runtime-request.respond', 'commandId': 'answer:1', 'threadId': 't',
      'requestId': 'request:1', 'answers': {'question:1': 'Yes'},
      'feedback': 'Reviewed by the user',
    });
    transport.socket.emit({
      '_tag': 'Exit', 'requestId': answerFrame['id'],
      'exit': {'_tag': 'Success', 'value': {'sequence': 89}},
    });
    await answered;
    final before = transport.socket.sent.length;
    await expectLater(client.respondRuntimeRequest(
        commandId: 'answer:2', threadId: 't', requestId: 'request:1', decision: 'approve'),
        throwsA(isA<T3Exception>()));
    expect(transport.socket.sent.length, before);
  });

  test('disconnect during socket handshake cannot later publish ready state', () async {
    client.restoreToken(savedToken());
    transport.autoConfig = false;
    final configRequested = transport.socket.outbound.stream.firstWhere((e) => e['tag'] == 'server.getConfig');
    final connecting = client.connect();
    final checked = expectLater(connecting, throwsA(isA<T3Exception>()));
    await configRequested;
    await client.disconnect();
    await checked;
    expect(client.isConnected, false);
    expect(client.serverConfig, isNull);
  });

  test('expired stored credentials never leave the client', () async {
    client.restoreToken(T3AccessToken(accessToken: 'expired', expiresAt: DateTime.utc(2000), scopes: []));
    await expectLater(client.session(),
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'auth_required')));
    expect(transport.requests.every((r) => !r.headers.containsKey('authorization')), true);
  });

  test('untrusted HTTP errors cannot reflect credentials through codes', () async {
    client.restoreToken(savedToken());
    transport.responses['/api/projects'] = const T3HttpResponse(403,
        '{"code":"saved-secret","message":"Bearer saved-secret"}');
    await expectLater(client.projects(), throwsA(isA<T3Exception>()
        .having((e) => e.code, 'code', 'http_error')
        .having((e) => e.toString(), 'message', isNot(contains('saved-secret')))));
  });
}
