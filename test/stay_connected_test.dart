import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:terrax/state/core_providers.dart';
import 'package:terrax/state/device_controller.dart';
import 'package:terrax/state/stay_connected.dart';

void main() {
  Future<ProviderContainer> container() async {
    final prefs = await SharedPreferences.getInstance();
    return ProviderContainer(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)]);
  }

  test('stay connected is off by default and remembered per device', () async {
    SharedPreferences.setMockInitialValues({});
    final c = await container();
    expect(c.read(stayConnectedProvider), isEmpty);

    await c.read(stayConnectedProvider.notifier).set('AA:BB', true);
    expect(c.read(stayConnectedProvider.notifier).isOn('AA:BB'), isTrue);
    expect(c.read(stayConnectedProvider.notifier).isOn('CC:DD'), isFalse);

    // A fresh start reads it back.
    final again = await container();
    expect(again.read(stayConnectedProvider), {'AA:BB'});

    await again.read(stayConnectedProvider.notifier).set('AA:BB', false);
    expect((await container()).read(stayConnectedProvider), isEmpty);
  });

  test('reconnect waits grow from 2 s and stop at 15 s', () {
    expect(DeviceController.stayConnectedDelay(1), const Duration(seconds: 2));
    expect(DeviceController.stayConnectedDelay(3), const Duration(seconds: 6));
    expect(DeviceController.stayConnectedDelay(8), const Duration(seconds: 15));
    expect(DeviceController.stayConnectedDelay(100), const Duration(seconds: 15));
  });
}
