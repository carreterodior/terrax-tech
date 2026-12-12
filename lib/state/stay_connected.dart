import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core_providers.dart';
import 'device_controller.dart';
import 'saved_devices.dart';

/// Devices the owner asked to "stay connected" to.
///
/// Most light controllers (the CAR-LIGHTS rock and wheel lights among them)
/// have no password of their own and accept only one phone at a time. Keeping
/// the owner's phone connected is the only thing an app can do to stop other
/// phones taking over while the owner is nearby. It is not a lock: once the
/// phone is out of range or the app is closed, anyone can connect again.
class StayConnectedNotifier extends Notifier<Set<String>> {
  static const _prefsKey = 'stayConnected.ids';

  @override
  Set<String> build() =>
      (ref.read(sharedPreferencesProvider).getStringList(_prefsKey) ?? const [])
          .toSet();

  bool isOn(String deviceId) => state.contains(deviceId);

  Future<void> set(String deviceId, bool on) async {
    final next = {...state};
    if (on) {
      next.add(deviceId);
    } else {
      next.remove(deviceId);
    }
    state = next;
    await ref
        .read(sharedPreferencesProvider)
        .setStringList(_prefsKey, next.toList()..sort());
  }
}

final stayConnectedProvider =
    NotifierProvider<StayConnectedNotifier, Set<String>>(StayConnectedNotifier.new);

/// Connects every "stay connected" device when the app starts and whenever it
/// comes back to the foreground. A device the owner disconnected by hand is
/// left alone until they connect it again.
class StayConnectedKeeper extends ConsumerStatefulWidget {
  final Widget child;
  const StayConnectedKeeper({super.key, required this.child});

  @override
  ConsumerState<StayConnectedKeeper> createState() => _StayConnectedKeeperState();
}

class _StayConnectedKeeperState extends ConsumerState<StayConnectedKeeper>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Future.microtask(_connectAll);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _connectAll();
  }

  void _connectAll() {
    if (!mounted) return;
    final saved = ref.read(savedDevicesProvider).map((d) => d.id).toSet();
    for (final id in ref.read(stayConnectedProvider)) {
      if (!saved.contains(id)) continue;
      final controller = ref.read(deviceControllerProvider(id).notifier);
      if (controller.disconnectedByUser) continue;
      final status = ref.read(deviceControllerProvider(id)).status;
      if (status == ConnectionStatus.disconnected || status == ConnectionStatus.error) {
        controller.connect();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // A device switched on while the app is open connects straight away.
    ref.listen<Set<String>>(stayConnectedProvider, (previous, next) {
      if (next.difference(previous ?? const {}).isNotEmpty) _connectAll();
    });
    return widget.child;
  }
}
