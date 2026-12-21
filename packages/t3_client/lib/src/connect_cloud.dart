import 'dart:convert';

import 'connect_auth.dart';
import 'connect_relay.dart';
import 'models.dart';
import 'transport.dart';

class CloudEnvironment {
  const CloudEnvironment({
    required this.accountId,
    required this.environmentId,
    required this.label,
    required this.httpBaseUri,
    required this.wsBaseUri,
    required this.providerKind,
    required this.linkedAt,
  });

  final String accountId;
  final String environmentId;
  final String label;
  final Uri httpBaseUri;
  final Uri wsBaseUri;
  final String providerKind;
  final DateTime linkedAt;

  T3RelayEndpoint get relayEndpoint => T3RelayEndpoint(
        httpBaseUri: httpBaseUri,
        wsBaseUri: wsBaseUri,
        providerKind: providerKind,
      );
}

class CloudEnvironmentClient {
  CloudEnvironmentClient({
    Uri? relayUri,
    T3Transport? transport,
    Duration requestTimeout = const Duration(seconds: 10),
  })  : relayUri = _relayOrigin(relayUri ?? Uri.parse('https://relay.t3.codes')),
        _transport = transport ?? T3IoTransport(),
        _requestTimeout = requestTimeout;

  final Uri relayUri;
  final T3Transport _transport;
  final Duration _requestTimeout;
  bool _closed = false;

  Future<List<CloudEnvironment>> listEnvironments(CloudToken token) async {
    if (_closed) throw const T3Exception('closed', 'The cloud client is closed.');
    if (token.accessToken.isEmpty) {
      throw const T3Exception('auth_required', 'A cloud credential is required.');
    }
    if (token.accountId == null || token.accountId!.isEmpty) {
      throw const T3Exception('cloud_identity_required', 'Read the cloud account identity before listing environments.');
    }
    final uri = relayUri.replace(path: '/v1/environments');
    final T3HttpResponse response;
    try {
      response = await _transport.request('GET', uri, headers: {
        'accept': 'application/json',
        'authorization': 'Bearer ${token.accessToken}',
      }).timeout(_requestTimeout);
    } catch (_) {
      throw const T3Exception('cloud_network_error', 'Could not reach T3 Connect.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw T3Exception('cloud_http_error', 'Could not list T3 environments.',
          statusCode: response.statusCode);
    }
    final body = _jsonObject(response.body, response.statusCode);
    final raw = body['environments'];
    if (raw is! List) {
      throw T3Exception('invalid_response', 'T3 Connect returned an invalid environment list.',
          statusCode: response.statusCode);
    }
    final accountId = token.accountId!;
    return raw.map((item) => _environment(item, accountId, response.statusCode)).toList(growable: false);
  }

  Future<void> close() async {
    _closed = true;
    await _transport.close();
  }
}

CloudEnvironment _environment(dynamic value, String accountId, int statusCode) {
  if (value is! Map<String, dynamic>) throw _invalidEnvironment(statusCode);
  final endpoint = value['endpoint'];
  if (endpoint is! Map<String, dynamic>) throw _invalidEnvironment(statusCode);
  final id = _required(value, 'environmentId', statusCode);
  final label = _required(value, 'label', statusCode);
  final http = _httpsUri(endpoint['httpBaseUrl'], statusCode);
  final ws = _wsUri(endpoint['wsBaseUrl'], statusCode);
  final providerKind = _required(endpoint, 'providerKind', statusCode);
  final linked = DateTime.tryParse(_required(value, 'linkedAt', statusCode));
  if (linked == null) throw _invalidEnvironment(statusCode);
  return CloudEnvironment(
    accountId: accountId,
    environmentId: id,
    label: label,
    httpBaseUri: http,
    wsBaseUri: ws,
    providerKind: providerKind,
    linkedAt: linked.toUtc(),
  );
}

Uri _relayOrigin(Uri input) {
  if (input.scheme != 'https' || !input.hasAuthority || input.userInfo.isNotEmpty ||
      input.query.isNotEmpty || input.fragment.isNotEmpty ||
      (input.path.isNotEmpty && input.path != '/')) {
    throw const T3Exception('invalid_endpoint', 'T3 Connect relay requires an HTTPS origin.');
  }
  return input.replace(path: '');
}

Uri _httpsUri(dynamic value, int statusCode) {
  if (value is! String) throw _invalidEnvironment(statusCode);
  final uri = Uri.tryParse(value);
  if (uri == null || uri.scheme != 'https' || !uri.hasAuthority || uri.userInfo.isNotEmpty ||
      uri.hasQuery || uri.hasFragment) throw _invalidEnvironment(statusCode);
  return uri;
}

Uri _wsUri(dynamic value, int statusCode) {
  if (value is! String) throw _invalidEnvironment(statusCode);
  final uri = Uri.tryParse(value);
  if (uri == null || uri.scheme != 'wss' || !uri.hasAuthority || uri.userInfo.isNotEmpty ||
      uri.hasQuery || uri.hasFragment) throw _invalidEnvironment(statusCode);
  return uri;
}

String _required(Map<String, dynamic> value, String key, int statusCode) {
  final result = value[key];
  if (result is! String || result.trim().isEmpty) throw _invalidEnvironment(statusCode);
  return result;
}

T3Exception _invalidEnvironment(int statusCode) =>
    T3Exception('invalid_response', 'T3 Connect returned invalid environment metadata.', statusCode: statusCode);

Map<String, dynamic> _jsonObject(String body, int statusCode) {
  try {
    final value = jsonDecode(body);
    if (value is Map<String, dynamic>) return value;
  } catch (_) {
    // Do not expose a relay response body; it can contain credential echoes.
  }
  throw T3Exception('invalid_response', 'T3 Connect returned invalid JSON.', statusCode: statusCode);
}
