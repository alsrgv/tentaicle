import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tentaicle_mobile/console_connection.dart';
import 'package:tentaicle_mobile/registry.dart';

void main() {
  test('checks Ed25519 grants with the coordinator signature domain', () async {
    final algorithm = Ed25519();
    final keyPair = await algorithm.newKeyPair();
    final key = await keyPair.extractPublicKey();
    final origin = registryOrigin('https://registry.example.com:43817/');
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final claims = {
      'kind': 'grant',
      'key_id': 'current',
      'issuer': origin.toString(),
      'action': 'terminal',
      'issued_at': now,
      'expires_at': now + 90,
      'connection': 'example-connection',
    };
    String rawEncode(List<int> bytes) =>
        base64UrlEncode(bytes).replaceAll('=', '');
    final payload = rawEncode(utf8.encode(jsonEncode(claims)));
    final signature = await algorithm.sign(
      utf8.encode('tentaicle-grant-v1.$payload'),
      keyPair: keyPair,
    );
    final encodedSignature = rawEncode(signature.bytes);
    final token = '$payload.$encodedSignature';
    final keys = {'current': rawEncode(key.bytes)};

    expect(await verifyPermission(token, keys, origin), claims);
    await expectLater(
      verifyPermission(token, keys, Uri.parse('https://other.example.com')),
      throwsA(isA<RegistryException>()),
    );
    final modified = rawEncode(
      utf8.encode(jsonEncode({...claims, 'kind': 'lease'})),
    );
    await expectLater(
      verifyPermission('$modified.$encodedSignature', keys, origin),
      throwsA(isA<RegistryException>()),
    );
  });

  test('accepts only HTTPS registry origins', () {
    expect(
      registryOrigin(' https://registry.example.com:43817/ ').toString(),
      'https://registry.example.com:43817',
    );
    for (final invalid in [
      'http://registry.example.com',
      'https://user@registry.example.com',
      'https://registry.example.com/sign-in',
      'https://registry.example.com/?code=x',
      'https://registry.example.com/#fragment',
    ]) {
      expect(() => registryOrigin(invalid), throwsA(isA<RegistryException>()));
    }
  });
}
