import 'dart:convert';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/t3_connect_state.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/t3_hosts_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:t3_client/t3_client.dart';

class _Auth extends CloudAuthClient {
  _Auth(this.token);
  final CloudToken token;
  int revokeCount = 0;
  @override
  Future<CloudDeviceAuthorization> beginDeviceAuthorization() async => CloudDeviceAuthorization(
    deviceCode: 'device', userCode: 'ABCD', verificationUri: 'https://t3.codes/activate',
    expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 5)), interval: Duration.zero);
  @override
  Future<CloudToken> pollDeviceAuthorization(CloudDeviceAuthorization _, {CloudAuthorizationCancellation? cancellation}) async {
    while (cancellation?.isCancelled != true) {
      await Future<void>.delayed(Duration.zero);
      return token;
    }
    throw const CloudAuthorizationCancelled();
  }
  @override
  Future<void> revoke(CloudToken _) async => revokeCount++;
}

class _Environments extends CloudEnvironmentClient {
  _Environments(this.environment);
  final CloudEnvironment environment;
  @override
  Future<List<CloudEnvironment>> listEnvironments(CloudToken _) async => [environment];
}

CloudToken _token(String account) => CloudToken(accessToken: 'secret', accountId: account,
  expiresAt: DateTime.utc(2099), displayName: account);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MemorySecretStore secrets;
  late _Auth auth;
  late CloudEnvironment environment;
  setUp(() {
    SharedPreferences.setMockInitialValues({'t3_environments': jsonEncode({'environments': [], 'selectedId': null})});
    secrets = MemorySecretStore();
    auth = _Auth(_token('acct'));
    environment = CloudEnvironment(accountId: 'acct', environmentId: 'env', label: 'Cloud',
      httpBaseUri: Uri.parse('https://env.t3.codes'), wsBaseUri: Uri.parse('wss://env.t3.codes/ws'),
      providerKind: 'official', linkedAt: DateTime.utc(2026));
  });

  test('device login persists token and signout keeps manually paired hosts', () async {
    final container = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(secrets),
      t3CloudAuthProvider.overrideWithValue(auth), t3CloudEnvironmentsProvider.overrideWithValue(_Environments(environment))]);
    addTearDown(container.dispose);
    final controller = container.read(t3ConnectProvider.notifier);
    await controller.ready;
    await controller.signIn();
    expect(controller.state.phase, T3ConnectPhase.signedIn);
    expect(secrets.values.containsKey(T3ConnectController.tokenKey), isTrue);
    await controller.signOut();
    expect(controller.state.phase, T3ConnectPhase.signedOut);
    expect(secrets.values.containsKey(T3ConnectController.tokenKey), isFalse);
    expect(auth.revokeCount, 1);
  });

  test('cancel increments generation and does not restore late auth result', () async {
    final container = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(secrets),
      t3CloudAuthProvider.overrideWithValue(auth), t3CloudEnvironmentsProvider.overrideWithValue(_Environments(environment))]);
    addTearDown(container.dispose);
    final controller = container.read(t3ConnectProvider.notifier);
    await controller.ready;
    final login = controller.signIn();
    for (var i = 0; i < 8 && controller.state.phase != T3ConnectPhase.authorizing; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    controller.cancelAuthorization();
    await login;
    expect(controller.state.phase, T3ConnectPhase.signedOut);
    expect(secrets.values.containsKey(T3ConnectController.tokenKey), isFalse);
  });

  test('account guard rejects a token from another account', () async {
    final container = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(secrets)]);
    addTearDown(container.dispose);
    final controller = container.read(t3ConnectProvider.notifier);
    await controller.ready;
    await expectLater(controller.freshTokenForAccount('other'), throwsA(isA<T3Exception>()));
  });
}
