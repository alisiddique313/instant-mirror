import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:instant_mirror/features/network/connection_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('keeps a stable device identity between app launches', () async {
    final first = await ConnectionService.create();
    final firstId = first.deviceId;
    await first.dispose();

    final second = await ConnectionService.create();
    expect(second.deviceId, firstId);
    await second.dispose();
  });

  test('uses the documented local discovery and signaling ports', () {
    expect(ConnectionService.discoveryPort, 47831);
    expect(ConnectionService.signalingPort, 47832);
  });
}
