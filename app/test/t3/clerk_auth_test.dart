import 'package:dsh_app/remote/t3/clerk_auth.dart';
import 'package:t3_client/t3_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dsh/t3-connect-clerk');
  tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  test('status and getToken expose native account and relay token', () async {
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'status') return {'account': {'id': 'acct', 'displayName': 'Ada'}};
      return {'accessToken': 'native-token', 'expiresAt': '2099-01-01T00:00:00Z',
        'accountId': 'acct', 'displayName': 'Ada'};
    });
    final client = NativeClerkAuthClient(channel: channel);
    expect((await client.currentAccount())?.id, 'acct');
    final token = await client.freshToken();
    expect(token.accessToken, 'native-token');
    expect(token.refreshToken, isNull);
    expect(calls, ['status', 'getToken']);
  });

  test('signIn and signOut use the Clerk channel without device flow', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'signIn') {
        return {'accessToken': 'signed-in', 'expiresAt': '2099-01-01T00:00:00Z',
          'accountId': 'acct', 'displayName': 'Ada'};
      }
      return null;
    });
    final client = NativeClerkAuthClient(channel: channel);
    expect((await client.signInNative()).accessToken, 'signed-in');
    await client.signOutNative();
    expect(calls.map((call) => call.method), ['signIn', 'signOut']);
  });

  test('native error details are hidden and unknown codes normalize', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async =>
            throw PlatformException(code: 'secret-native-code', message: 'token detail'));
    final client = NativeClerkAuthClient(channel: channel);
    await expectLater(client.currentAccount(), throwsA(
      isA<T3Exception>().having((e) => e.code, 'code', 'native_error')
        .having((e) => e.message, 'message', 'Cloud sign-in failed.')));
  });
}
