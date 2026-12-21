import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';

import 'models.dart';

/// App-provided secret storage for the installation's DPoP private JWK.
/// Implementations must use platform secure storage; this package never writes it to disk.
abstract interface class T3DpopKeyStore {
  Future<String?> load();
  Future<void> save(String privateJwkJson);
}

class T3DpopKeyException extends T3Exception {
  const T3DpopKeyException(super.code, super.message);
}

class T3DpopSigner {
  T3DpopSigner._(this._private, Map<String, String> jwk)
      : publicJwk = Map.unmodifiable(jwk);

  static final _loading = Expando<Future<T3DpopSigner>>();

  final ECPrivateKey _private;
  final Map<String, String> publicJwk;

  String get thumbprint {
    final canonical = jsonEncode({
      'crv': publicJwk['crv'],
      'kty': publicJwk['kty'],
      'x': publicJwk['x'],
      'y': publicJwk['y'],
    });
    return _base64Url(crypto.sha256.convert(utf8.encode(canonical)).bytes);
  }

  /// Creates a fresh proof for exactly one HTTP request. Never reuse the result.
  Future<String> createProof({
    required String method,
    required Uri url,
    String? accessToken,
    String? nonce,
    DateTime Function()? clock,
  }) async {
    if (url.scheme != 'https' || !url.hasAuthority || url.userInfo.isNotEmpty) {
      throw const T3Exception('invalid_endpoint', 'DPoP requires an HTTPS target.');
    }
    final htu = Uri(scheme: url.scheme, host: url.host,
        port: url.hasPort ? url.port : null,
        path: url.path.isEmpty ? '/' : url.path).toString();
    final header = _segment({
      'typ': 'dpop+jwt',
      'alg': 'ES256',
      'jwk': publicJwk,
    });
    final payload = <String, Object>{
      'htm': method.toUpperCase(),
      'htu': htu,
      'jti': _uuidV4(Random.secure()),
      'iat': (clock ?? () => DateTime.now().toUtc())().millisecondsSinceEpoch ~/ 1000,
      if (accessToken != null) 'ath': _base64Url(crypto.sha256.convert(utf8.encode(accessToken)).bytes),
      if (nonce != null) 'nonce': nonce,
    };
    final input = '$header.${_segment(payload)}';
    final signer = ECDSASigner(SHA256Digest());
    signer.init(true, ParametersWithRandom(PrivateKeyParameter<ECPrivateKey>(_private), _random()));
    final signature = signer.generateSignature(Uint8List.fromList(utf8.encode(input))) as ECSignature;
    final order = ECCurve_secp256r1().n;
    // The official verifier rejects high-S signatures by default.
    final canonicalS = signature.s > order ~/ BigInt.from(2)
        ? order - signature.s
        : signature.s;
    return '$input.${_base64Url(_fixed(signature.r, 32) + _fixed(canonicalS, 32))}';
  }

  static Future<T3DpopSigner> loadOrCreate(T3DpopKeyStore store) {
    return _loading[store] ??= _loadOrCreate(store).catchError((Object _) {
      _loading[store] = null;
      throw const T3DpopKeyException('dpop_key_unavailable', 'Could not load or store the DPoP key.');
    });
  }

  static Future<T3DpopSigner> _loadOrCreate(T3DpopKeyStore store) async {
    final stored = await store.load();
    if (stored != null && stored.trim().isNotEmpty) {
      try {
        final value = jsonDecode(stored);
        if (value is! Map) throw const FormatException();
        final d = _decodeCoordinate(value['d']);
        final x = _decodeCoordinate(value['x']);
        final y = _decodeCoordinate(value['y']);
        if (value['kty'] != 'EC' || value['crv'] != 'P-256') throw const FormatException();
        final curve = ECCurve_secp256r1();
        if (_bigInt(d) <= BigInt.zero || _bigInt(d) >= curve.n) throw const FormatException();
        final privateKey = ECPrivateKey(_bigInt(d), curve);
        final q = curve.G * _bigInt(d);
        if (q == null || q.x!.toBigInteger() != _bigInt(x) || q.y!.toBigInteger() != _bigInt(y)) {
          throw const FormatException();
        }
        return T3DpopSigner._(privateKey, {
          'kty': 'EC', 'crv': 'P-256', 'x': _base64Url(x), 'y': _base64Url(y),
        });
      } catch (_) {
        throw const T3DpopKeyException('invalid_dpop_key', 'The saved DPoP key is invalid.');
      }
    }
    final curve = ECCurve_secp256r1();
    final generator = ECKeyGenerator()
      ..init(ParametersWithRandom(ECKeyGeneratorParameters(curve), _random()));
    final pair = generator.generateKeyPair();
    final privateKey = pair.privateKey as ECPrivateKey;
    final q = (pair.publicKey as ECPublicKey).Q;
    final d = _fixed(privateKey.d!, 32);
    final x = _fixed(q!.x!.toBigInteger()!, 32);
    final y = _fixed(q.y!.toBigInteger()!, 32);
    final publicJwk = {'kty': 'EC', 'crv': 'P-256', 'x': _base64Url(x), 'y': _base64Url(y)};
    await store.save(jsonEncode({...publicJwk, 'd': _base64Url(d)}));
    return T3DpopSigner._(privateKey, publicJwk);
  }
}

FortunaRandom _random() => FortunaRandom()..seed(KeyParameter(_secureBytes(32)));
Uint8List _secureBytes(int n) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => random.nextInt(256)));
}

String _uuidV4(Random random) {
  final bytes = List.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

String _segment(Object value) => _base64Url(utf8.encode(jsonEncode(value)));
String _base64Url(List<int> value) => base64Url.encode(value).replaceAll('=', '');
Uint8List _fixed(BigInt value, int length) {
  final out = Uint8List(length);
  var n = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (n & BigInt.from(255)).toInt();
    n >>= 8;
  }
  return out;
}
BigInt _bigInt(List<int> bytes) => BigInt.parse(bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join(), radix: 16);
List<int> _decodeCoordinate(Object? value) {
  if (value is! String) throw const FormatException();
  final decoded = base64Url.decode(base64Url.normalize(value));
  if (decoded.length != 32 || _base64Url(decoded) != value) throw const FormatException();
  return decoded;
}
