import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'demo/demo_mode.dart';
import 'state/core_providers.dart';
import 'billing/billing_config.dart';
import 'state/pro_providers.dart';
import 'state/stay_connected.dart';
import 'ui/home_screen.dart';
import 'ui/splash.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kDebugMode) {
    // Log every scan result / GATT operation to logcat while debugging.
    await FlutterBluePlus.setLogLevel(LogLevel.verbose);
  }
  final demo = isDemoMode;
  if (demo) {
    // Web preview demo (?demo=1): session-only storage, simulated devices.
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
  }
  final prefs = await SharedPreferences.getInstance();
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      if (demo) ...demoOverrides(),
    ],
  );
  if (demo) seedDemoDevices(container);
  // Ask StoreKit for products and any existing entitlement before first paint;
  // failures here must never block the app, which works offline by design.
  // Skipped entirely while the app is free, so no billing connection is ever
  // opened and nothing is queried from the store.
  if (kSubscriptionsEnabled) {
    unawaited(container.read(proServiceProvider).init().catchError((_) {}));
  }
  runApp(UncontrolledProviderScope(
    container: container,
    child: const TerraxApp(),
  ));
}

class TerraxApp extends StatelessWidget {
  const TerraxApp({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = terraxTheme();
    return MaterialApp(
      title: 'TERRAX TECH',
      debugShowCheckedModeBanner: false,
      // TERRAX is a dark brand (see TOS): one theme, no light variant, so the
      // app looks the same whatever the phone is set to.
      theme: theme,
      darkTheme: theme,
      themeMode: ThemeMode.dark,
      home: const SplashGate(child: StayConnectedKeeper(child: HomeScreen())),
      builder: isDemoMode
          ? (context, child) => Banner(
                message: 'DEMO',
                location: BannerLocation.topEnd,
                child: child!,
              )
          : null,
    );
  }
}
