import 'dart:async';
import 'dart:convert';

import 'connect_dpop.dart';
import 'models.dart';
import 'rpc.dart';
import 'transport.dart';

class T3Client {
  T3Client({
    required this.baseUri,
    this.expectedEnvironmentId,
    bool allowInsecureLocalNetwork = false,
    this.requestTimeout = const Duration(seconds: 15),
    this.dpopSigner,
    this.wsBaseUri,
    this.connectionMethod = 'direct',
    T3Transport? transport,
  }) : _transport = transport ?? T3IoTransport(timeout: requestTimeout) {
    validateT3BaseUri(baseUri,
        allowInsecureLocalNetwork: allowInsecureLocalNetwork);
    if (wsBaseUri != null) {
      final socket = wsBaseUri!;
      if (socket.scheme != 'ws' && socket.scheme != 'wss' &&
          socket.scheme != 'http' && socket.scheme != 'https') {
        throw const T3Exception('invalid_endpoint', 'Use a WS(S) socket endpoint.');
      }
      validateT3BaseUri(socket.replace(
          scheme: socket.scheme == 'wss' || socket.scheme == 'https' ? 'https' : 'http',
          path: ''), allowInsecureLocalNetwork: allowInsecureLocalNetwork);
    }
  }

  final Uri baseUri;
  final String? expectedEnvironmentId;
  final Duration requestTimeout;
  final T3DpopSigner? dpopSigner;
  final Uri? wsBaseUri;
  final String connectionMethod;
  final T3Transport _transport;
  T3AccessToken? _token;
  T3Json? _descriptor;
  T3Json? _serverConfig;
  T3Rpc? _rpc;
  Future<void>? _connecting;
  bool _closed = false;
  int _generation = 0;

  T3AccessToken? get token => _token;
  T3Json? get serverConfig => _serverConfig;
  bool get isConnected => _serverConfig != null && _rpc?.isConnected == true;

  void restoreToken(T3AccessToken token) {
    if (isConnected || _connecting != null) {
      throw const T3Exception('already_connected', 'Disconnect before replacing credentials.');
    }
    _token = token;
  }

  Future<T3Json> descriptor() async {
    final value = await _http('GET', '/.well-known/t3/environment', authenticated: false);
    final environmentId = t3String(value, 'environmentId');
    final expected = expectedEnvironmentId ?? _descriptor?['environmentId'];
    if (expected != null && environmentId != expected) {
      throw const T3Exception('environment_mismatch', 'This endpoint is a different T3 environment.');
    }
    if (value['orchestrationProtocolVersion'] != 2) {
      throw const T3Exception('unsupported_protocol', 'This client requires T3 orchestration protocol 2.');
    }
    t3String(value, 'label');
    t3String(value, 'serverVersion');
    t3Object(value['capabilities']);
    _descriptor = value;
    return value;
  }

  Future<T3AccessToken> pair({
    required String credential,
    String clientLabel = 'DSH Go',
    List<String> scopes = const ['orchestration:read', 'orchestration:operate'],
  }) async {
    if (isConnected || _connecting != null) {
      throw const T3Exception('already_connected', 'Disconnect before pairing.');
    }
    if (credential.trim().isEmpty || scopes.isEmpty) {
      throw const T3Exception('invalid_pairing', 'A pairing credential and explicit scopes are required.');
    }
    await descriptor();
    final fields = {
      'grant_type': 'urn:ietf:params:oauth:grant-type:token-exchange',
      'subject_token': credential.trim(),
      'subject_token_type': 'urn:t3:params:oauth:token-type:environment-bootstrap',
      'requested_token_type': 'urn:ietf:params:oauth:token-type:access_token',
      'scope': scopes.join(' '),
      'client_label': clientLabel,
      'client_device_type': 'mobile',
    };
    final value = await _http('POST', '/oauth/token',
        authenticated: false,
        mutation: true,
        contentType: 'application/x-www-form-urlencoded',
        body: fields.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&'));
    if (value['token_type'] != 'Bearer') {
      throw const T3Exception('unsupported_auth', 'The environment did not issue a Bearer credential.');
    }
    _token = _tokenFromExchange(value, tokenType: 'Bearer');
    // Keep the issued token even if this read fails: a one-time link was consumed.
    await session();
    return _token!;
  }

  /// Exchanges a bootstrap credential for a key-bound DPoP access token.
  /// This intentionally does not connect the socket; callers may persist the token first.
  Future<T3AccessToken> pairDpop({
    required String credential,
    String clientLabel = 'DSH Go',
    List<String> scopes = const ['orchestration:read', 'orchestration:operate'],
  }) async {
    if (dpopSigner == null) {
      throw const T3Exception('unsupported_auth', 'A DPoP signer is required for this session.');
    }
    if (isConnected || _connecting != null) {
      throw const T3Exception('already_connected', 'Disconnect before pairing.');
    }
    if (credential.trim().isEmpty || scopes.isEmpty) {
      throw const T3Exception('invalid_pairing', 'A pairing credential and explicit scopes are required.');
    }
    await descriptor();
    final uri = baseUri.replace(path: '/oauth/token');
    final proof = await dpopSigner!.createProof(method: 'POST', url: uri);
    final fields = {
      'grant_type': 'urn:ietf:params:oauth:grant-type:token-exchange',
      'subject_token': credential.trim(),
      'subject_token_type': 'urn:t3:params:oauth:token-type:environment-bootstrap',
      'requested_token_type': 'urn:ietf:params:oauth:token-type:access_token',
      'scope': scopes.join(' '),
      'client_label': clientLabel,
      'client_device_type': 'mobile',
    };
    final value = await _http('POST', '/oauth/token',
        authenticated: false,
        mutation: true,
        dpopProof: proof,
        contentType: 'application/x-www-form-urlencoded',
        body: fields.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&'));
    if (value['token_type'] != 'DPoP') {
      throw const T3Exception('unsupported_auth', 'The environment did not issue a DPoP credential.');
    }
    final token = _tokenFromExchange(value, tokenType: 'DPoP');
    _token = token;
    await session();
    return _token!;
  }

  T3AccessToken _tokenFromExchange(T3Json value, {required String tokenType}) {
    final lifetime = value['expires_in'];
    if (lifetime is! num || !lifetime.isFinite || lifetime <= 0) {
      throw const T3Exception('invalid_response', 'T3 returned an invalid token expiry.');
    }
    return T3AccessToken(
      accessToken: t3String(value, 'access_token'),
      expiresAt: DateTime.now().toUtc().add(Duration(milliseconds: (lifetime * 1000).floor())),
      scopes: t3String(value, 'scope').split(RegExp(r'\s+')),
      tokenType: tokenType,
    );
  }

  Future<T3Json> session() async {
    final value = await _http('GET', '/api/auth/session');
    if (value['authenticated'] != true) {
      throw const T3Exception('auth_required', 'T3 did not accept the saved credential.');
    }
    final expectedMethod = _token!.tokenType == 'DPoP'
        ? 'dpop-access-token'
        : 'bearer-access-token';
    if (value['sessionMethod'] != expectedMethod ||
        t3Object(value['auth'])['policy'] == 'unsafe-no-auth') {
      throw const T3Exception('unsupported_auth', 'The environment returned an unsupported authentication session.');
    }
    final current = _token!;
    _token = T3AccessToken(
      accessToken: current.accessToken,
      expiresAt: value['expiresAt'] is String
          ? DateTime.parse(value['expiresAt'] as String).toUtc()
          : current.expiresAt,
      scopes: (value['scopes'] as List? ?? current.scopes).cast<String>(),
      permissions: (value['permissions'] as List?)?.cast<String>(),
      tokenType: current.tokenType,
    );
    return value;
  }

  Future<T3Json> projects() => _read('/api/projects');
  Future<T3Json> shellSnapshot() => _read('/api/orchestration/shell');

  Future<T3Json> threadSnapshot(String threadId, {bool bounded = true}) =>
      _read('/api/orchestration/threads', pathSegments: [
        'api', 'orchestration', 'threads', threadId, if (bounded) 'bounded',
      ]);

  Future<T3Json> threadHistory(String threadId, {required String cursor}) =>
      _read('/api/orchestration/threads',
          pathSegments: ['api', 'orchestration', 'threads', threadId, 'history'],
          query: {'cursor': cursor});

  Future<T3Json> _read(String path,
      {List<String>? pathSegments, Map<String, String>? query}) async {
    _requireScope('orchestration:read');
    return _http('GET', path, pathSegments: pathSegments, query: query);
  }

  /// Single connection attempt. App owns explicit reconnect and projection cursors.
  Future<void> connect() {
    if (_closed) return Future.error(const T3Exception('closed', 'The T3 client is closed.'));
    if (_connecting != null) return _connecting!;
    if (isConnected) return Future.value();
    return _connecting = _connect(_generation).whenComplete(() {
      _connecting = null;
    });
  }

  void _checkGeneration(int generation) {
    if (_closed || generation != _generation) {
      throw const T3Exception('connection_canceled', 'The T3 connection attempt was canceled.');
    }
  }

  Future<void> _connect(int generation) async {
    await _rpc?.close();
    _rpc = null;
    _serverConfig = null;
    await descriptor();
    _checkGeneration(generation);
    await session();
    _checkGeneration(generation);
    _requireScope('orchestration:read');
    T3Json ticket;
    try {
      ticket = await _http('POST', '/api/auth/websocket-ticket/rpc');
    } on T3Exception catch (error) {
      if (error.statusCode != 404) rethrow;
      // Official compatibility route for hosts predating ticket audiences.
      ticket = await _http('POST', '/api/auth/websocket-ticket');
    }
    _checkGeneration(generation);
    final socketOrigin = wsBaseUri ?? baseUri;
    final socketPath = socketOrigin.path.isEmpty || socketOrigin.path == '/' ? '/ws' : socketOrigin.path;
    var uri = socketOrigin.replace(
      scheme: socketOrigin.scheme == 'https' || socketOrigin.scheme == 'wss' ? 'wss' : 'ws',
      path: socketPath,
      queryParameters: {
        'wsTicket': t3String(ticket, 'ticket'),
        'orchestrationProtocol': '2',
        'clientSurface': 'mobile',
        'clientDeviceType': 'phone',
        'connectionMethod': connectionMethod,
      },
    );
    if (_token!.tokenType == 'DPoP') {
      final proofUrl = uri.replace(scheme: uri.scheme == 'wss' ? 'https' : 'http', query: null);
      final proof = await dpopSigner!.createProof(
          method: 'GET', url: proofUrl, accessToken: t3String(ticket, 'ticket'));
      uri = uri.replace(queryParameters: {...uri.queryParameters, 'dpop': proof});
    }
    T3Socket socket;
    try {
      socket = await _transport.connect(uri);
    } catch (_) {
      // WebSocketException may include the ticket-bearing URL; do not propagate it.
      throw const T3Exception('socket_open_failed', 'Could not open the T3 socket.');
    }
    if (_closed || generation != _generation) {
      await socket.close();
      _checkGeneration(generation);
    }
    final rpc = T3Rpc(socket, requestTimeout: requestTimeout);
    _rpc = rpc;
    try {
      final config = await rpc.call('server.getConfig', {});
      _checkConfig(config);
      _checkGeneration(generation);
      _serverConfig = config;
    } catch (_) {
      await rpc.close();
      if (identical(_rpc, rpc)) _rpc = null;
      rethrow;
    }
  }

  Stream<T3Json> subscribeShell({int? afterSequence}) =>
      _subscribe('orchestration.subscribeShell', {
        if (afterSequence != null) 'afterSequence': afterSequence,
        'requestCompletionMarker': true,
      });

  Stream<T3Json> subscribeThread(String threadId, {int? afterSequence}) =>
      _subscribe('orchestration.subscribeThread', {
        'threadId': threadId,
        if (afterSequence != null) 'afterSequence': afterSequence,
        'requestCompletionMarker': true,
        'acceptBoundedSnapshot': true,
      });

  Stream<T3Json> subscribeServerConfig() =>
      _subscribe('subscribeServerConfig', {'omitKeybindings': true}).map((event) {
        if (event['type'] == 'snapshot') {
          final config = t3Object(event['config']);
          try {
            _checkConfig(config);
          } on T3Exception {
            unawaited(disconnect());
            rethrow;
          }
          _serverConfig = config;
        }
        return event;
      });

  Stream<T3Json> _subscribe(String method, T3Json payload) {
    try {
      _requireScope('orchestration:read');
      return _connectedRpc().subscribe(method, payload);
    } on T3Exception catch (error) {
      return Stream.error(error);
    }
  }

  Future<T3Json> dispatchMessage({
    required String commandId,
    required String threadId,
    required String messageId,
    required String text,
    T3Json dispatchMode = const {'type': 'start_immediately'},
    T3Json? modelSelection,
  }) =>
      _dispatch({
        'type': 'message.dispatch',
        'commandId': commandId,
        'threadId': threadId,
        'messageId': messageId,
        'text': text,
        'attachments': <Object>[],
        'createdBy': 'user',
        'creationSource': 'mobile',
        'dispatchMode': dispatchMode,
        if (modelSelection != null) 'modelSelection': modelSelection,
      });

  Future<T3Json> interruptRun({
    required String commandId,
    required String threadId,
    required String runId,
  }) =>
      _dispatch({
        'type': 'run.interrupt',
        'commandId': commandId,
        'threadId': threadId,
        'runId': runId,
      });

  Future<T3Json> respondRuntimeRequest({
    required String commandId,
    required String threadId,
    required String requestId,
    String? decision,
    T3Json? answers,
    String? feedback,
  }) {
    const decisions = {'accept', 'acceptForSession', 'acceptAlways', 'decline', 'cancel'};
    if (decision != null && !decisions.contains(decision)) {
      return Future.error(const T3Exception('invalid_decision', 'Unsupported T3 approval decision.'));
    }
    return _dispatch({
      'type': 'runtime-request.respond',
      'commandId': commandId,
      'threadId': threadId,
      'requestId': requestId,
      if (decision != null) 'decision': decision,
      if (answers != null) 'answers': answers,
      if (feedback != null) 'feedback': feedback,
    });
  }

  Future<T3Json> _dispatch(T3Json command) async {
    _requireScope('orchestration:operate');
    return _connectedRpc().call('orchestration.dispatchCommand', command, mutation: true);
  }

  void _checkConfig(T3Json config) {
    final environment = t3Object(config['environment']);
    if (environment['environmentId'] != _descriptor?['environmentId']) {
      throw const T3Exception('environment_mismatch', 'The socket belongs to a different T3 environment.');
    }
    if (environment['orchestrationProtocolVersion'] != 2) {
      throw const T3Exception('unsupported_protocol', 'The socket does not use orchestration protocol 2.');
    }
  }

  T3Rpc _connectedRpc() {
    final rpc = _rpc;
    if (rpc == null || !isConnected) {
      throw const T3Exception('disconnected', 'Connect to T3 before using live operations.');
    }
    return rpc;
  }

  void _requireScope(String scope) {
    if (_token?.allows(scope) != true) {
      throw T3Exception('insufficient_scope', 'This T3 session does not grant $scope.', statusCode: 403);
    }
  }

  Future<T3Json> _http(String method, String path,
      {bool authenticated = true,
      bool mutation = false,
      String? dpopProof,
      List<String>? pathSegments,
      Map<String, String>? query,
      String? contentType,
      String? body}) async {
    if (_closed) throw const T3Exception('closed', 'The T3 client is closed.');
    final headers = <String, String>{
      'accept': 'application/json',
      'x-t3-orchestration-protocol': '2',
      if (contentType != null) 'content-type': contentType,
      if (dpopProof != null) 'dpop': dpopProof,
    };
    final uri = pathSegments == null
        ? baseUri.replace(path: path, queryParameters: query)
        : baseUri.replace(pathSegments: pathSegments, queryParameters: query);
    if (authenticated) {
      if (_descriptor == null) await descriptor();
      final credential = _token;
      if (credential == null || credential.isExpired) {
        throw const T3Exception('auth_required', 'Pair again with T3; the saved token is missing or expired.');
      }
      if (credential.tokenType == 'DPoP') {
        if (dpopSigner == null) {
          throw const T3Exception('unsupported_auth', 'A DPoP signer is required for this session.');
        }
        headers['authorization'] = 'DPoP ${credential.accessToken}';
        headers['dpop'] = dpopProof ?? await dpopSigner!.createProof(
            method: method, url: uri, accessToken: credential.accessToken);
      } else {
        headers['authorization'] = 'Bearer ${credential.accessToken}';
      }
    }
    T3HttpResponse response;
    try {
      response = await _transport.request(method, uri,
          headers: headers, body: body).timeout(requestTimeout);
    } catch (_) {
      if (mutation) throw const T3OutcomeUnknownException();
      throw const T3Exception('network_error', 'Could not reach the T3 environment.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      if (mutation && response.statusCode >= 500) {
        throw const T3OutcomeUnknownException();
      }
      String code = 'http_error';
      try {
        final error = t3Object(jsonDecode(response.body));
        code = t3ErrorCode(error, fallback: code);
      } catch (_) {
        // Never expose response bodies: proxies can reflect token-bearing requests.
      }
      throw T3Exception(code, 'T3 returned HTTP ${response.statusCode}.',
          statusCode: response.statusCode);
    }
    try {
      return t3Object(jsonDecode(response.body));
    } catch (_) {
      if (mutation) throw const T3OutcomeUnknownException();
      throw const T3Exception('invalid_response', 'T3 returned an invalid JSON response.');
    }
  }

  Future<void> disconnect() async {
    _generation++;
    final rpc = _rpc;
    _rpc = null;
    _serverConfig = null;
    await rpc?.close();
  }

  Future<void> close() async {
    _closed = true;
    await disconnect();
    await _transport.close();
  }
}
