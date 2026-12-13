import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tentaicle_mobile/registry.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'reopens a pending approval and replaces it when sign-in completes',
    () async {
      final origin = Uri.parse('https://registry.example.com');
      final time = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      FlutterSecureStorage.setMockInitialValues({
        'tentaicle.account': jsonEncode({
          'origin': origin.toString(),
          'approval': {
            'code': 'TEST1234',
            'poll_token': 'test-poll-token',
            'expires_at': time + 600,
          },
        }),
      });

      final restarted = Registry();
      expect(await restarted.restore(), isNull);
      final approval = await restarted.restoreApproval();
      expect(approval?.code, 'TEST1234');
      expect(approval?.origin, origin);
      await restarted.signIn(approval!, {
        'access_token': 'test-access-token',
        'refresh_token': 'test-refresh-token',
        'device_id': 'test-device',
        'user_id': 'test-user',
        'expires_at': time + 300,
      });

      final signedIn = Registry();
      expect(await signedIn.restore(), origin);
      expect(await signedIn.restoreApproval(), isNull);
    },
  );
}
