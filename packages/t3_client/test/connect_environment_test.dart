import 'dart:convert';

import 'package:t3_client/t3_client.dart';
import 'package:test/test.dart';

import 'rpc_test.dart' show FakeSocket;

class _Store implements T3DpopKeyStore {
  String? value;
  @override
  Future<String?> load() async => value;
  @override
  Future<void> save(String privateJwkJson) async => value = privateJwkJson;
}

class _Wire implements T3Transport {
  final requests = <({String method, Uri uri, Map<String, String> headers, String? body})>[];
  final socket = FakeSocket();
  @override
  Future<T3HttpResponse> request(String method, Uri uri,
      {Map<String, String> headers = const {}, String? body}) async {
    requests.add((method: method, uri: uri, headers: headers, body: body));
    final value = switch (uri.path) {
      '/.well-known/t3/environment' => {
          'environmentId': 'environment:test', 'label': 'test', 'serverVersion': 'test',
          'orchestrationProtocolVersion': 2, 'capabilities': <String, dynamic>{},
        },
      '/oauth/token' => {
          'access_token': 'dpop-token', 'token_type': 'DPoP', 'expires_in': 3600,
          'scope': 'orchestration:read orchestration:operate',
        },
      '/api/auth/session' => {
          'authenticated': true, 'auth': {'policy': 'remote-reachable'},
          'sessionMethod': 'dpop-access-token',
          'scopes': ['orchestration:read', 'orchestration:operate'],
        },
      _ => <String, dynamic>{},
    };
    return T3HttpResponse(200, jsonEncode(value));
  }

  @override
  Future<T3Socket> connect(Uri uri) async => socket;
  @override
  Future<void> close() => socket.close();
}

void main() {
  test('DPoP pairing signs token exchange and all authenticated HTTP', () async {
    final wire = _Wire();
    final signer = await T3DpopSigner.loadOrCreate(_Store());
    final client = T3Client(
      baseUri: Uri.parse('https://environment.example'),
      expectedEnvironmentId: 'environment:test',
      dpopSigner: signer,
      transport: wire,
    );
    addTearDown(client.close);

    await client.pairDpop(credential: 'bootstrap');
    final exchange = wire.requests.firstWhere((r) => r.uri.path == '/oauth/token');
    expect(exchange.headers['authorization'], isNull);
    expect(exchange.headers['dpop'], isNotEmpty);
    expect(wire.requests.last.headers['authorization'], 'DPoP dpop-token');
    expect(wire.requests.last.headers['dpop'], isNotEmpty);

    await client.projects();
    expect(wire.requests.last.headers['authorization'], 'DPoP dpop-token');
    expect(wire.requests.last.headers['dpop'], isNotEmpty);
  });

  test('token JSON without type remains Bearer-compatible', () {
    final token = T3AccessToken.fromJson({
      'accessToken': 'legacy',
      'expiresAt': '2099-01-01T00:00:00Z',
      'scopes': ['orchestration:read'],
    });
    expect(token.tokenType, 'Bearer');
    expect(token.toJson()['type'], 'Bearer');
  });
}
