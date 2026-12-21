import 'dart:convert';

import 'package:t3_client/t3_client.dart';
import 'package:test/test.dart';

class MemoryKeyStore implements T3DpopKeyStore {
  String? value;
  @override Future<String?> load() async => value;
  @override Future<void> save(String privateJwkJson) async => value = privateJwkJson;
}

class RelayTransport implements T3Transport {
  final requests = <T3HttpResponse>[];
  @override Future<T3HttpResponse> request(String method, Uri uri, {Map<String, String> headers = const {}, String? body}) async {
    final requestedScope = body == null
        ? 'environment:connect environment:status'
        : Uri.splitQueryString(body)['scope'] ?? 'environment:connect';
    requests.add(T3HttpResponse(200, jsonEncode(switch (uri.path) {
      '/v1/client/dpop-token' => {'access_token':'a','issued_token_type':relayAccessTokenType,'token_type':'DPoP','expires_in':3600,'scope':requestedScope},
      '/v1/environments/e/status' => {'environmentId':'e','endpoint': {'httpBaseUrl':'https://host','wsBaseUrl':'wss://host','providerKind':'t3_relay'},'status':'online','checkedAt':'2026-01-01T00:00:00Z'},
      '/v1/environments/e/connect' => {'environmentId':'e','endpoint': {'httpBaseUrl':'https://host','wsBaseUrl':'wss://host','providerKind':'t3_relay'},'credential':'secret','expiresAt':'2026-01-01T01:00:00Z'},
      _ => <String,dynamic>{},
    }), headers: const {}));
    return requests.last;
  }
  @override Future<T3Socket> connect(Uri uri) => throw UnimplementedError();
  @override Future<void> close() async {}
}

void main() {
  test('relay status and connect use DPoP authorization', () async {
    final signer = await T3DpopSigner.loadOrCreate(MemoryKeyStore());
    final transport = RelayTransport();
    final relay = T3ConnectRelay(relayUri: Uri.parse('https://relay.example'), signer: signer, transport: transport);
    final expected = T3RelayEndpoint(httpBaseUri: Uri.parse('https://host'), wsBaseUri: Uri.parse('wss://host'), providerKind: 't3_relay');
    final status = await relay.getEnvironmentStatus(clerkToken: 'clerk', environmentId: 'e', expectedEndpoint: expected);
    expect(status.status, 'online');
    final connection = await relay.connectEnvironment(clerkToken: 'clerk', environmentId: 'e', expectedEndpoint: expected);
    expect(connection.credential, 'secret');
    expect(transport.requests.length, 4);
    await relay.close();
  });
}
