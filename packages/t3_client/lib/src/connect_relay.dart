import 'dart:convert';

import 'connect_dpop.dart';
import 'models.dart';
import 'transport.dart';

const relayEnvironmentConnectScope = 'environment:connect';
const relayEnvironmentStatusScope = 'environment:status';
const relayMobileRegistrationScope = 'mobile:registration';
const relayDpopTokenExchangeGrantType = 'urn:ietf:params:oauth:grant-type:token-exchange';
const relayJwtSubjectTokenType = 'urn:ietf:params:oauth:token-type:jwt';
const relayAccessTokenType = 'urn:ietf:params:oauth:token-type:access_token';

class T3RelayEndpoint {
  const T3RelayEndpoint({required this.httpBaseUri, required this.wsBaseUri, required this.providerKind});
  final Uri httpBaseUri;
  final Uri wsBaseUri;
  final String providerKind;

  factory T3RelayEndpoint.fromJson(T3Json json) => T3RelayEndpoint(
        httpBaseUri: _uri(json, 'httpBaseUrl'),
        wsBaseUri: _uri(json, 'wsBaseUrl'),
        providerKind: _string(json, 'providerKind'),
      );

  T3Json toJson() => {
        'httpBaseUrl': httpBaseUri.toString(),
        'wsBaseUrl': wsBaseUri.toString(),
        'providerKind': providerKind,
      };
}

class T3RelayEnvironment {
  const T3RelayEnvironment({required this.environmentId, required this.label, required this.endpoint, required this.linkedAt});
  final String environmentId;
  final String label;
  final T3RelayEndpoint endpoint;
  final DateTime linkedAt;

  factory T3RelayEnvironment.fromJson(T3Json json) => T3RelayEnvironment(
        environmentId: _string(json, 'environmentId'),
        label: _string(json, 'label'),
        endpoint: T3RelayEndpoint.fromJson(_object(json, 'endpoint')),
        linkedAt: DateTime.parse(_string(json, 'linkedAt')).toUtc(),
      );
}

class T3RelayStatus {
  const T3RelayStatus({required this.environmentId, required this.endpoint, required this.status, required this.checkedAt, this.descriptor, this.error});
  final String environmentId;
  final T3RelayEndpoint endpoint;
  final String status;
  final DateTime checkedAt;
  final T3Json? descriptor;
  final String? error;

  factory T3RelayStatus.fromJson(T3Json json) => T3RelayStatus(
        environmentId: _string(json, 'environmentId'),
        endpoint: T3RelayEndpoint.fromJson(_object(json, 'endpoint')),
        status: _string(json, 'status'),
        checkedAt: DateTime.parse(_string(json, 'checkedAt')).toUtc(),
        descriptor: json['descriptor'] is Map ? Map<String, dynamic>.from(json['descriptor'] as Map) : null,
        error: json['error'] as String?,
      );
}

class T3RelayConnection {
  const T3RelayConnection({required this.environmentId, required this.endpoint, required this.credential, required this.expiresAt});
  final String environmentId;
  final T3RelayEndpoint endpoint;
  /// Environment credential. Keep in the app's secure credential store.
  final String credential;
  final DateTime expiresAt;

  factory T3RelayConnection.fromJson(T3Json json) => T3RelayConnection(
        environmentId: _string(json, 'environmentId'),
        endpoint: T3RelayEndpoint.fromJson(_object(json, 'endpoint')),
        credential: _string(json, 'credential'),
        expiresAt: DateTime.parse(_string(json, 'expiresAt')).toUtc(),
      );
}

class T3RelayToken {
  const T3RelayToken({required this.accessToken, required this.expiresAt, required this.scopes});
  final String accessToken;
  final DateTime expiresAt;
  final List<String> scopes;
}

/// Typed T3 Connect relay API. Every protected endpoint is DPoP authenticated.
class T3ConnectRelay {
  T3ConnectRelay({required Uri relayUri, required this.signer, T3Transport? transport, this.requestTimeout = const Duration(seconds: 15)})
      : relayUri = _validateRelayUri(relayUri),
        _transport = transport ?? T3IoTransport(timeout: requestTimeout);

  final Uri relayUri;
  final T3DpopSigner signer;
  final T3Transport _transport;
  final Duration requestTimeout;

  Future<T3RelayToken> exchangeAccessToken({required String clerkToken, List<String> scopes = const [relayEnvironmentConnectScope, relayEnvironmentStatusScope]}) async {
    final uri = relayUri.replace(path: '/v1/client/dpop-token');
    final body = <String, String>{
      'grant_type': relayDpopTokenExchangeGrantType,
      'subject_token': clerkToken,
      'subject_token_type': relayJwtSubjectTokenType,
      'requested_token_type': relayAccessTokenType,
      'resource': relayUri.toString(),
      'scope': scopes.join(' '),
      'client_id': 't3-mobile',
    };
    final response = await _proofRequest('POST', uri,
        body: _form(body), contentType: 'application/x-www-form-urlencoded');
    if (response['token_type'] != 'DPoP' || response['issued_token_type'] != relayAccessTokenType) {
      throw const T3Exception('unsupported_auth', 'Relay must issue a DPoP-bound access token.');
    }
    final granted = _string(response, 'scope').split(RegExp(r'\s+'));
    if (granted.toSet().length != scopes.toSet().length || !scopes.every(granted.contains)) {
      throw const T3Exception('unexpected_scope', 'Relay granted scopes different from those requested.');
    }
    final lifetime = response['expires_in'];
    if (lifetime is! num || !lifetime.isFinite || lifetime <= 0) throw const T3Exception('invalid_response', 'Relay returned an invalid token expiry.');
    return T3RelayToken(accessToken: _string(response, 'access_token'), expiresAt: DateTime.now().toUtc().add(Duration(milliseconds: (lifetime * 1000).floor())), scopes: granted);
  }

  Future<T3RelayStatus> getEnvironmentStatus({required String clerkToken, required String environmentId, required T3RelayEndpoint expectedEndpoint, List<String> scopes = const [relayEnvironmentConnectScope, relayEnvironmentStatusScope]}) async {
    _requireScope(scopes, relayEnvironmentStatusScope);
    final token = await exchangeAccessToken(clerkToken: clerkToken, scopes: scopes);
    final uri = relayUri.replace(pathSegments: ['v1', 'environments', environmentId, 'status']);
    final response = await _proofRequest('POST', uri, accessToken: token.accessToken);
    final status = _parse(() => T3RelayStatus.fromJson(response));
    _checkEnvironment(status.environmentId, environmentId, status.endpoint, expectedEndpoint);
    if (status.descriptor != null && status.descriptor!['environmentId'] != environmentId) {
      throw const T3Exception('environment_mismatch', 'Relay returned a descriptor for a different environment.');
    }
    if (status.status != 'online' && status.status != 'offline') {
      throw const T3Exception('invalid_response', 'Relay returned an invalid environment status.');
    }
    return status;
  }

  Future<T3RelayConnection> connectEnvironment({required String clerkToken, required String environmentId, required T3RelayEndpoint expectedEndpoint, String? deviceId, List<String> scopes = const [relayEnvironmentConnectScope]}) async {
    _requireScope(scopes, relayEnvironmentConnectScope);
    final token = await exchangeAccessToken(clerkToken: clerkToken, scopes: scopes);
    final uri = relayUri.replace(pathSegments: ['v1', 'environments', environmentId, 'connect']);
    final response = await _proofRequest('POST', uri, accessToken: token.accessToken, contentType: 'application/json', body: jsonEncode({
      if (deviceId != null) 'deviceId': deviceId,
      'clientProofKeyThumbprint': signer.thumbprint,
    }));
    final connection = _parse(() => T3RelayConnection.fromJson(response));
    _checkEnvironment(connection.environmentId, environmentId, connection.endpoint, expectedEndpoint);
    return connection;
  }

  Future<T3Json> _proofRequest(String method, Uri uri, {String? accessToken, String? body, String? contentType}) async {
    String? nonce;
    for (var attempt = 0; attempt < 2; attempt++) {
      final proof = await signer.createProof(method: method, url: uri, accessToken: accessToken, nonce: nonce);
      final response = await _send(method, uri, headers: {
        'accept': 'application/json',
        if (accessToken != null) 'authorization': 'DPoP $accessToken',
        'dpop': proof,
        if (contentType != null) 'content-type': contentType,
      }, body: body);
      if (attempt == 0 && _nonceChallenge(response)) {
        nonce = response.headers['dpop-nonce'];
        continue;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) _throwHttp(response);
      return _decode(response.body);
    }
    throw const T3Exception('nonce_required', 'Relay rejected the DPoP proof nonce.');
  }

  Future<T3HttpResponse> _send(String method, Uri uri, {required Map<String, String> headers, String? body}) async {
    try {
      return await _transport.request(method, uri, headers: headers, body: body).timeout(requestTimeout);
    } catch (_) {
      throw const T3Exception('network_error', 'Could not reach T3 Connect.');
    }
  }

  bool _nonceChallenge(T3HttpResponse response) =>
      (response.statusCode == 400 || response.statusCode == 401) &&
      (response.headers['dpop-nonce']?.isNotEmpty ?? false);

  void _requireScope(List<String> scopes, String required) {
    if (!scopes.contains(required)) {
      throw T3Exception('insufficient_scope', 'The request requires $required.', statusCode: 403);
    }
  }

  T _parse<T>(T Function() decode) {
    try {
      return decode();
    } on T3Exception {
      rethrow;
    } catch (_) {
      throw const T3Exception('invalid_response', 'Relay returned an invalid response.');
    }
  }

  void _throwHttp(T3HttpResponse response) {
    String code = 'http_error';
    try { code = t3ErrorCode(_decode(response.body), fallback: code); } catch (_) {}
    throw T3Exception(code, 'T3 Connect returned HTTP ${response.statusCode}.', statusCode: response.statusCode);
  }

  T3Json _decode(String body) {
    try { return t3Object(jsonDecode(body)); } catch (_) { throw const T3Exception('invalid_response', 'T3 Connect returned invalid JSON.'); }
  }

  Future<void> close() => _transport.close();
}

void _checkEnvironment(String actual, String expected, T3RelayEndpoint actualEndpoint, T3RelayEndpoint expectedEndpoint) {
  if (actual != expected || actualEndpoint.httpBaseUri != expectedEndpoint.httpBaseUri || actualEndpoint.wsBaseUri != expectedEndpoint.wsBaseUri || actualEndpoint.providerKind != expectedEndpoint.providerKind) {
    throw const T3Exception('environment_mismatch', 'Relay returned a different T3 environment endpoint.');
  }
}

Uri _validateRelayUri(Uri uri) {
  if (uri.scheme != 'https' || !uri.hasAuthority || uri.path.isNotEmpty && uri.path != '/' || uri.query.isNotEmpty || uri.fragment.isNotEmpty || uri.userInfo.isNotEmpty) throw const T3Exception('invalid_endpoint', 'Relay URL must be an HTTPS origin without credentials or path.');
  return uri.replace(path: '');
}
String _string(T3Json value, String key) { final item = value[key]; if (item is! String || item.trim().isEmpty) throw const T3Exception('invalid_response', 'Relay omitted a required field.'); return item; }
T3Json _object(T3Json value, String key) => t3Object(value[key]);
Uri _uri(T3Json value, String key) {
  final uri = Uri.tryParse(_string(value, key));
  final scheme = key == 'httpBaseUrl' ? 'https' : 'wss';
  if (uri == null || uri.scheme != scheme || !uri.hasAuthority ||
      uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
    throw const T3Exception('invalid_response', 'Relay returned an invalid URL.');
  }
  return uri;
}
String _form(Map<String, String> values) => values.entries.map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}').join('&');
