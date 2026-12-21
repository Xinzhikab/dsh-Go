import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';
import 'package:t3_client/t3_client.dart';
import 'package:test/test.dart';

class MemoryKeyStore implements T3DpopKeyStore {
  String? value;
  @override Future<String?> load() async => value;
  @override Future<void> save(String privateJwkJson) async => value = privateJwkJson;
}

void main() {
  test('ES256 DPoP proof has canonical header, claims and unique jti', () async {
    final store = MemoryKeyStore();
    final signer = await T3DpopSigner.loadOrCreate(store);
    final uri = Uri.parse('https://relay.example/v1/client/dpop-token?ignored=1');
    final first = await signer.createProof(method: 'POST', url: uri, clock: () => DateTime.utc(2026, 1, 1));
    final second = await signer.createProof(method: 'POST', url: uri, clock: () => DateTime.utc(2026, 1, 1));
    final h1 = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(first.split('.')[0])))) as Map;
    final p1 = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(first.split('.')[1])))) as Map;
    final p2 = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(second.split('.')[1])))) as Map;
    expect(h1, containsPair('typ', 'dpop+jwt'));
    expect(h1, containsPair('alg', 'ES256'));
    expect(h1['jwk']['kty'], 'EC');
    expect(h1['jwk']['crv'], 'P-256');
    expect(p1['htm'], 'POST');
    expect(p1['htu'], 'https://relay.example/v1/client/dpop-token');
    expect(p1['iat'], 1767225600);
    expect(p1['jti'], isNot(p2['jti']));
    expect(first.split('.'), hasLength(3));
    expect(store.value, isNotNull);
  });

  test('stored key reloads same thumbprint', () async {
    final store = MemoryKeyStore();
    final first = await T3DpopSigner.loadOrCreate(store);
    final second = await T3DpopSigner.loadOrCreate(MemoryKeyStore()..value = store.value);
    expect(second.thumbprint, first.thumbprint);
  });

  test('ES256 proofs verify as compact low-S signatures', () async {
    final signer = await T3DpopSigner.loadOrCreate(MemoryKeyStore());
    final curve = ECCurve_secp256r1();
    BigInt coordinate(String value) => BigInt.parse(
      base64Url.decode(base64Url.normalize(value))
          .map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
      radix: 16,
    );
    final publicKey = ECPublicKey(curve.curve.createPoint(
      coordinate(signer.publicJwk['x']!), coordinate(signer.publicJwk['y']!),
    ), curve);
    final verifier = ECDSASigner(SHA256Digest())
      ..init(false, PublicKeyParameter<ECPublicKey>(publicKey));
    for (var i = 0; i < 16; i++) {
      final proof = await signer.createProof(
        method: 'POST', url: Uri.parse('https://relay.example/status'),
      );
      final parts = proof.split('.');
      final bytes = base64Url.decode(base64Url.normalize(parts[2]));
      expect(bytes, hasLength(64));
      final signature = ECSignature(
        coordinate(base64Url.encode(bytes.sublist(0, 32))),
        coordinate(base64Url.encode(bytes.sublist(32))),
      );
      expect(signature.s <= curve.n ~/ BigInt.from(2), isTrue);
      expect(verifier.verifySignature(
        Uint8List.fromList(utf8.encode('${parts[0]}.${parts[1]}')), signature,
      ), isTrue);
    }
  });

  test('DPoP htu strips query and fragment', () async {
    final signer = await T3DpopSigner.loadOrCreate(MemoryKeyStore());
    final proof = await signer.createProof(
      method: 'GET',
      url: Uri.parse('https://relay.example/status?ticket=secret#fragment'),
      clock: () => DateTime.utc(2026, 1, 1),
    );
    final payload = jsonDecode(utf8.decode(
      base64Url.decode(base64Url.normalize(proof.split('.')[1])),
    )) as Map;
    expect(payload['htu'], 'https://relay.example/status');
  });
}
