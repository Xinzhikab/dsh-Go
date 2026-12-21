import 'dart:async';
import 'dart:convert';

import 'package:t3_client/t3_client.dart';
import 'package:test/test.dart';

class _Request {
  _Request(this.method, this.uri, this.headers, this.body);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;
}

class _Wire implements T3Transport {
  final requests = <_Request>[];
  final responses = <T3HttpResponse>[];
  Object? failure;

  @override
  Future<T3HttpResponse> request(String method, Uri uri,
      {Map<String, String> headers = const {}, String? body}) async {
    requests.add(_Request(method, uri, headers, body));
    if (failure != null) throw failure!;
    return responses.removeAt(0);
  }

  @override
  Future<T3Socket> connect(Uri uri) => throw UnimplementedError();

  @override
  Future<void> close() async {}
}

T3HttpResponse _json(Object body, [int status = 200]) =>
    T3HttpResponse(status, jsonEncode(body));

Map<String, Object> _device({int expiry = 120}) => {
      'device_code': 'device-secret',
      'user_code': 'ABCD-EFGH',
      'verification_uri': 'https://clerk.t3.codes/activate',
      'verification_uri_complete': 'https://clerk.t3.codes/activate?user_code=ABCD-EFGH',
      'expires_in': expiry,
      'interval': 5,
    };

const _issued = {
  'access_token': 'cloud-secret',
  'refresh_token': 'refresh-secret',
  'expires_in': 3600,
  'token_type': 'Bearer',
};

CloudToken _saved() => CloudToken(accessToken: 'cloud-secret',
    refreshToken: 'refresh-secret', expiresAt: DateTime.utc(2099), accountId: 'user:one');

void main() {
  late _Wire wire;
  late CloudAuthClient client;
  late DateTime now;
  late List<Duration> delays;
  setUp(() {
    wire = _Wire();
    now = DateTime.utc(2026);
    delays = [];
    client = CloudAuthClient(transport: wire, now: () => now, sleep: (delay) async {
      delays.add(delay);
      now = now.add(delay);
    });
  });

  test('official public device grant handles pending and slow_down, identifies account', () async {
    wire.responses.addAll([
      _json(_device()),
      _json({'error': 'authorization_pending'}, 400),
      _json({'error': 'slow_down'}, 400),
      _json(_issued),
      _json({'sub': 'user:one', 'email': 'person@example.test'}),
    ]);
    final auth = await client.beginDeviceAuthorization();
    expect(auth.userCode, 'ABCD-EFGH');
    expect(auth.toString(), isNot(contains('device-secret')));
    final token = await client.pollDeviceAuthorization(auth);
    expect(token.accountId, 'user:one');
    expect(token.displayName, 'person@example.test');
    expect(delays, [const Duration(seconds: 5), const Duration(seconds: 5), const Duration(seconds: 10)]);
    final initial = Uri.splitQueryString(wire.requests.first.body!);
    expect(initial['client_id'], 'hzxSgY2cH10sDU2r');
    expect(initial['scope'], 'openid profile email offline_access');
    final exchange = Uri.splitQueryString(wire.requests[1].body!);
    expect(exchange['grant_type'], 'urn:ietf:params:oauth:grant-type:device_code');
    expect(exchange['device_code'], 'device-secret');
    expect(wire.requests[1].headers['authorization'], isNull);
    expect(wire.requests.last.uri.path, '/oauth/userinfo');
    expect(wire.requests.last.headers['authorization'], 'Bearer cloud-secret');
    expect(CloudToken.fromJson(token.toJson()).toJson(), token.toJson());
    expect(token.toString(), isNot(contains('cloud-secret')));
  });

  test('expiry stops before another poll and cancellation never publishes token', () async {
    wire.responses.add(_json(_device(expiry: 5)));
    final auth = await client.beginDeviceAuthorization();
    await expectLater(client.pollDeviceAuthorization(auth),
        throwsA(isA<T3Exception>().having((e) => e.code, 'code', 'authorization_expired')));
    expect(wire.requests.length, 1);
    final cancel = CloudAuthCancellation()..cancel();
    await expectLater(client.pollDeviceAuthorization(auth, cancellation: cancel),
        throwsA(isA<CloudAuthorizationCancelled>()));
    expect(wire.requests.length, 1);
  });

  test('cancel interrupts the interval without sending the poll', () async {
    final waiting = Completer<void>();
    client = CloudAuthClient(transport: wire, now: () => now, sleep: (_) => waiting.future);
    wire.responses.add(_json(_device()));
    final auth = await client.beginDeviceAuthorization();
    final cancel = CloudAuthCancellation();
    final result = client.pollDeviceAuthorization(auth, cancellation: cancel);
    cancel.cancel();
    await expectLater(result, throwsA(isA<CloudAuthorizationCancelled>()));
    expect(wire.requests.length, 1);
    waiting.complete();
  });

  test('refresh rotates, preserves omitted refresh token, and rejects account switches', () async {
    wire.responses.addAll([
      _json({..._issued, 'refresh_token': 'rotated'}),
      _json({'sub': 'user:one'}),
      _json({..._issued}..remove('refresh_token')),
      _json({'sub': 'user:one'}),
      _json(_issued),
      _json({'sub': 'user:other'}),
    ]);
    final first = await client.refresh(_saved());
    expect(first.refreshToken, 'rotated');
    final form = Uri.splitQueryString(wire.requests.first.body!);
    expect(form['grant_type'], 'refresh_token');
    expect(form['refresh_token'], 'refresh-secret');
    expect((await client.refresh(first)).refreshToken, 'rotated');
    await expectLater(client.refresh(first), throwsA(isA<T3Exception>()
        .having((e) => e.code, 'code', 'cloud_account_mismatch')));
  });

  test('refresh rejection, revoke and redirects do not expose reflected credentials', () async {
    wire.responses.addAll([
      const T3HttpResponse(400, '{"error":"invalid_grant","error_description":"refresh-secret"}'),
      const T3HttpResponse(302, 'refresh-secret', headers: {'location': 'https://evil.example'}),
      const T3HttpResponse(200, ''),
    ]);
    await expectLater(client.refresh(_saved()), throwsA(isA<T3Exception>()
        .having((e) => e.code, 'code', 'cloud_login_required')
        .having((e) => e.toString(), 'redacted', isNot(contains('refresh-secret')))));
    await expectLater(client.revoke(_saved()), throwsA(isA<T3Exception>()));
    expect(wire.requests.length, 2);
    await client.revoke(_saved());
    expect(wire.requests.last.uri.path, '/oauth/token/revoke');
    expect(Uri.splitQueryString(wire.requests.last.body!)['token'], 'refresh-secret');
  });

  test('HTTP configuration rejected before any credential request; network errors sanitized', () async {
    client = CloudAuthClient(transport: wire, config: const CloudOAuthConfig(
      tokenEndpoint: 'http://localhost/token', deviceAuthorizationEndpoint: 'http://localhost/device',
      revocationEndpoint: 'http://localhost/revoke', userInfoEndpoint: 'http://localhost/user', clientId: 'public'));
    await expectLater(client.beginDeviceAuthorization(), throwsA(isA<T3Exception>()));
    expect(wire.requests, isEmpty);
    client = CloudAuthClient(transport: wire);
    wire.failure = StateError('refresh-secret');
    await expectLater(client.refresh(_saved()), throwsA(isA<T3Exception>()
        .having((e) => e.toString(), 'redacted', isNot(contains('refresh-secret')))));
  });

  test('environment metadata remains account-associated; list uses cloud bearer only', () async {
    final cloud = CloudEnvironmentClient(transport: wire);
    wire.responses.add(_json({'environments': [{
      'environmentId': 'environment:one', 'label': 'Laptop', 'linkedAt': '2026-01-01T00:00:00Z',
      'endpoint': {'httpBaseUrl': 'https://one.example', 'wsBaseUrl': 'wss://one.example', 'providerKind': 'cloudflare_tunnel'},
    }]}));
    final environment = (await cloud.listEnvironments(_saved())).single;
    expect(environment.accountId, 'user:one');
    expect(environment.environmentId, 'environment:one');
    expect(environment.relayEndpoint.httpBaseUri, Uri.parse('https://one.example'));
    expect(wire.requests.single.uri.toString(), 'https://relay.t3.codes/v1/environments');
    expect(wire.requests.single.headers['authorization'], 'Bearer cloud-secret');
    expect(wire.requests.single.headers.containsKey('dpop'), false);
  });
}
