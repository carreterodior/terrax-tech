import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ble/detection.dart';
import '../ble/device_driver.dart';
import '../models/rgb.dart';
import 'core_providers.dart';
import 'light_group.dart';
import 'saved_devices.dart';
import 'stay_connected.dart';

enum ConnectionStatus { disconnected, connecting, connected, error }

/// Shown when the light connects but does not answer the way its saved
/// settings expect - usually it was added as the wrong type. The control
/// screen offers "Find the right settings for this light" when it sees this.
const kWrongSettingsError =
    "The light connected but didn't answer the way we expected. "
    'Tap "Find the right settings for this light" to fix it.';

/// True when a raw BLE/driver error means the saved entry is bound to the
/// wrong protocol family (a characteristic or service it expects is missing).
bool looksLikeWrongSettings(String raw) {
  final e = raw.toLowerCase();
  return e.contains('characteristic') && e.contains('found') ||
      e.contains('service') && e.contains('not found');
}

/// Turns a raw exception into words a car owner understands. The technical
/// text goes to the debug log only.
String friendlyDeviceError(Object error, {bool whileConnecting = false}) {
  final raw = error.toString();
  debugPrint('TERRAX device error: $raw');
  if (looksLikeWrongSettings(raw)) return kWrongSettingsError;
  // Input the user typed that the light rejected: its message is the help.
  if (error is ArgumentError && error.message is String) return error.message as String;
  return whileConnecting
      ? "Couldn't connect to the light. Make sure it is switched on, close by, "
          'and not connected to another phone or app.'
      : "That didn't work. Make sure the light is switched on and close by, "
          'then try again.';
}

class DeviceControllerState {
  final ConnectionStatus status;

  /// Human-readable error from the last failed connect/command, if any.
  final String? error;
  final DeviceState deviceState;

  /// True when the UI should offer to protect this device with a PIN (see
  /// [DeviceSecurity.shouldOfferPin]); cleared once the offer has been shown.
  final bool offerPinSetup;

  const DeviceControllerState({
    this.status = ConnectionStatus.disconnected,
    this.error,
    this.deviceState = const DeviceState(),
    this.offerPinSetup = false,
  });

  DeviceControllerState copyWith({
    ConnectionStatus? status,
    String? error,
    bool clearError = false,
    DeviceState? deviceState,
    bool? offerPinSetup,
  }) =>
      DeviceControllerState(
        status: status ?? this.status,
        error: clearError ? null : (error ?? this.error),
        deviceState: deviceState ?? this.deviceState,
        offerPinSetup: offerPinSetup ?? this.offerPinSetup,
      );
}

/// Trailing-edge throttler used to cap slider/color-wheel drags at ~10
/// writes/sec (rule 4). The last value always gets sent.
class _Throttler {
  static const interval = Duration(milliseconds: 100);
  Timer? _timer;
  DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);
  void Function()? _pending;

  void run(void Function() action) {
    final now = DateTime.now();
    final elapsed = now.difference(_last);
    if (elapsed >= interval) {
      _last = now;
      action();
      return;
    }
    _pending = action;
    _timer ??= Timer(interval - elapsed, () {
      _timer = null;
      _last = DateTime.now();
      final pending = _pending;
      _pending = null;
      pending?.call();
    });
  }

  void dispose() => _timer?.cancel();
}

/// One controller per saved device (family keyed by BLE remote id). Owns the
/// driver instance, connection lifecycle (incl. auto-reconnect on drop) and
/// throttles high-frequency commands.
class DeviceController extends FamilyNotifier<DeviceControllerState, String>
    implements LightCommands {
  DeviceDriver? _driver;
  BluetoothDevice? _device;
  DetectionRule? _rule;
  StreamSubscription<DeviceState>? _stateSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  bool _wantConnected = false;
  int _reconnectAttempts = 0;
  static const _maxReconnectAttempts = 3;

  /// True after the owner tapped Disconnect; "stay connected" leaves the
  /// device alone until they connect it again.
  bool _disconnectedByUser = false;
  bool get disconnectedByUser => _disconnectedByUser;

  /// The owner asked to stay connected to this device (see
  /// [StayConnectedNotifier]): reconnect for as long as it takes.
  bool get _stayConnected => ref.read(stayConnectedProvider).contains(arg);

  /// Wait before reconnect attempt [attempt] (1-based) when staying
  /// connected: 2 s, 4 s, 6 s … capped at 15 s.
  @visibleForTesting
  static Duration stayConnectedDelay(int attempt) =>
      Duration(seconds: (attempt * 2).clamp(2, 15));

  /// True once this connect intent has been counted, so auto-reconnects after
  /// a drop do not inflate the ownership signal (see [DeviceSecurity]).
  bool _connectionRecorded = false;

  /// Non-null while a connect sequence is running, so it can never overlap.
  Future<void>? _connectInFlight;

  final _colorThrottle = _Throttler();
  final _brightnessThrottle = _Throttler();
  final _whiteThrottle = _Throttler();

  @override
  DeviceControllerState build(String deviceId) {
    ref.onDispose(_cleanup);
    return const DeviceControllerState();
  }

  /// Exposed so the UI can render [DeviceDriver.caps], effects and settings.
  DeviceDriver? get driver => _driver;

  void _cleanup() {
    _wantConnected = false;
    _stateSub?.cancel();
    _connSub?.cancel();
    _colorThrottle.dispose();
    _brightnessThrottle.dispose();
    _whiteThrottle.dispose();
  }

  Future<void> connect() async {
    if (state.status == ConnectionStatus.connecting ||
        state.status == ConnectionStatus.connected) {
      return;
    }
    final saved = ref.read(savedDevicesProvider.notifier).byId(arg);
    if (saved == null) {
      state = state.copyWith(
          status: ConnectionStatus.error, error: 'This device is no longer saved. Add it again from the home screen.');
      return;
    }
    _rule = ruleForDriverId(saved.driverId);
    if (_rule == null) {
      state = state.copyWith(
          status: ConnectionStatus.error,
          error: "This app version can't control this type of light yet. "
              'Please update the TERRAX TECH app.');
      return;
    }
    _wantConnected = true;
    _disconnectedByUser = false;
    _reconnectAttempts = 0;
    _connectionRecorded = false;
    await _doConnect();
  }

  Future<void> _doConnect() async {
    // Never run two connect sequences at once: drivers may perform a stateful
    // handshake, and duplicated commands are harmful (a doubled motor toggle
    // moves a running board out and straight back).
    final inFlight = _connectInFlight;
    if (inFlight != null) return inFlight;
    final done = Completer<void>();
    _connectInFlight = done.future;
    try {
      await _connectOnce();
    } finally {
      _connectInFlight = null;
      done.complete();
    }
  }

  Future<void> _connectOnce() async {
    final ble = ref.read(bleServiceProvider);
    state = state.copyWith(status: ConnectionStatus.connecting, clearError: true);
    try {
      _device ??= ble.deviceById(arg);
      await ble.connect(_device!);
      // Subscribe only after connecting: the stream replays the current state
      // on listen, so subscribing earlier delivers a spurious `disconnected`
      // that would kick off a competing reconnect.
      _connSub ??= _device!.connectionState.listen(_onConnectionState);
      _driver ??= _rule!.createDriver(
          ble,
          _device!,
          ref.read(sharedPreferencesProvider),
          ref.read(savedDevicesProvider.notifier).byId(arg)?.advertisedName ??
              '');
      await _driver!.connect();
      await _stateSub?.cancel();
      _stateSub = _driver!.stateStream.listen((deviceState) {
        state = state.copyWith(deviceState: deviceState);
      });
      _reconnectAttempts = 0;
      var offerPin = state.offerPinSetup;
      if (!_connectionRecorded) {
        _connectionRecorded = true;
        final security = ref.read(deviceSecurityProvider);
        await security.recordConnection(arg);
        offerPin = security.shouldOfferPin(
          deviceId: arg,
          supportsPin: _driver!.supportsDevicePin,
          pinAlreadySet: _driver!.devicePin.isNotEmpty,
        );
      }
      state = state.copyWith(
          status: ConnectionStatus.connected, offerPinSetup: offerPin);
    } catch (e) {
      state = state.copyWith(
          status: ConnectionStatus.error,
          error: friendlyDeviceError(e, whileConnecting: true));
      _retryIfStayingConnected();
    }
  }

  /// "Stay connected": a failed attempt (light out of range, or another phone
  /// holding it) is retried in the background until it works or the owner
  /// switches the option off / taps Disconnect.
  void _retryIfStayingConnected() {
    if (!_wantConnected || !_stayConnected) return;
    _reconnectAttempts++;
    Future<void>.delayed(stayConnectedDelay(_reconnectAttempts), () {
      if (_wantConnected &&
          _stayConnected &&
          state.status == ConnectionStatus.error) {
        _doConnect();
      }
    });
  }

  /// Re-runs detection against a live advertisement and repoints the saved
  /// device at whatever family it actually belongs to.
  ///
  /// A device added from a nameless advertisement, or picked by hand under
  /// "Add as...", ends up bound to the wrong driver. It then connects fine and
  /// fails on the first write, because the characteristic that driver expects
  /// is not there. Re-detecting fixes the entry in place instead of making the
  /// user work out that they have to delete and re-add it.
  Future<void> redetect() async {
    final saved = ref.read(savedDevicesProvider.notifier).byId(arg);
    if (saved == null) return;

    await disconnect();
    state = state.copyWith(status: ConnectionStatus.connecting, error: null);

    final ble = ref.read(bleServiceProvider);
    DetectionRule? found;
    StreamSubscription<List<ScanResult>>? sub;
    try {
      final done = Completer<void>();
      sub = ble.scanResults.listen((results) {
        for (final r in results) {
          if (r.device.remoteId.str != arg) continue;
          found = detect(r);
          if (!done.isCompleted) done.complete();
        }
      });
      await ble.startScan(timeout: const Duration(seconds: 8));
      await done.future.timeout(const Duration(seconds: 9),
          onTimeout: () => null);
    } catch (_) {
      // Fall through to the not-found message below.
    } finally {
      await sub?.cancel();
      await ble.stopScan();
    }

    final rule = found;
    if (rule == null) {
      state = state.copyWith(
        status: ConnectionStatus.error,
        error: "Couldn't find this light nearby. Make sure it is switched on, "
            'close by, and not connected to another phone or app.',
      );
      return;
    }
    if (rule.driverId != saved.driverId) {
      ref.read(savedDevicesProvider.notifier).setDriver(arg, rule.driverId);
      // The old driver is bound to the previous protocol family.
      _driver = null;
      _rule = null;
    }
    await connect();
  }

  void _onConnectionState(BluetoothConnectionState connectionState) {
    if (connectionState != BluetoothConnectionState.disconnected) return;
    if (!_wantConnected) return;
    // A connect attempt is already running (or starting); let it report the
    // outcome instead of racing it with a reconnect.
    if (_connectInFlight != null) return;
    if (state.status == ConnectionStatus.connecting) return;
    // Unexpected drop: release stale characteristics, then auto-reconnect.
    _driver?.disconnect();
    if (_stayConnected) {
      _reconnectAttempts++;
      state = state.copyWith(status: ConnectionStatus.connecting);
      Future<void>.delayed(stayConnectedDelay(_reconnectAttempts), () {
        if (_wantConnected) _doConnect();
      });
      return;
    }
    if (_reconnectAttempts >= _maxReconnectAttempts) {
      _wantConnected = false;
      state = state.copyWith(
          status: ConnectionStatus.error,
          error: 'Lost the connection to the light and could not reconnect. '
              'Move closer and tap Try again.');
      return;
    }
    _reconnectAttempts++;
    state = state.copyWith(status: ConnectionStatus.connecting);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (_wantConnected) _doConnect();
    });
  }

  /// Marks the PIN offer as shown so it is not raised twice for one connect.
  /// The offer will still come back on later connects unless declined.
  void consumePinOffer() {
    if (state.offerPinSetup) state = state.copyWith(offerPinSetup: false);
  }

  /// Records that the user said "don't ask again" — the offer never returns
  /// for this device unless they set a PIN through the settings sheet.
  Future<void> declinePinOffer() =>
      ref.read(deviceSecurityProvider).declinePinPrompt(arg);

  /// Disconnect chosen by the owner (the menu item), as opposed to the
  /// internal disconnects of re-detect and remove.
  Future<void> disconnectByUser() async {
    _disconnectedByUser = true;
    await disconnect();
  }

  Future<void> disconnect() async {
    _wantConnected = false;
    final ble = ref.read(bleServiceProvider);
    await _stateSub?.cancel();
    _stateSub = null;
    await _driver?.disconnect();
    if (_device != null) {
      try {
        await ble.disconnect(_device!);
      } catch (_) {}
    }
    state = state.copyWith(status: ConnectionStatus.disconnected, clearError: true);
  }

  /// Runs a driver command, surfacing failures in [DeviceControllerState.error]
  /// without tearing down the connection.
  Future<void> _guard(Future<void> Function() command) async {
    final driver = _driver;
    if (driver == null || state.status != ConnectionStatus.connected) return;
    try {
      await command();
      if (state.error != null) state = state.copyWith(clearError: true);
    } catch (e) {
      state = state.copyWith(error: friendlyDeviceError(e));
    }
  }

  // ---- Lighting ----

  @override
  void setColor(Rgb color) =>
      _colorThrottle.run(() => _guard(() => _driver!.setColor(color)));

  @override
  void setBrightness(int percent) => _brightnessThrottle
      .run(() => _guard(() => _driver!.setBrightness(percent)));

  @override
  void setWhite(int value) =>
      _whiteThrottle.run(() => _guard(() => _driver!.setWhite(value)));

  @override
  Future<void> setPower(bool on) => _guard(() => _driver!.setPower(on));

  @override
  Future<void> setEffect(int id, int speed) =>
      _guard(() => _driver!.setEffect(id, speed));

  // ---- Automotive ----

  Future<void> extend() => _guard(() => _driver!.extend());

  Future<void> retract() => _guard(() => _driver!.retract());

  Future<void> stop() => _guard(() => _driver!.stop());

  Future<void> setDeviceLight(bool on) =>
      _guard(() => _driver!.setDeviceLight(on));

  // ---- Auxiliary lamps ----

  Future<void> setHighBeam(bool on) => _guard(() => _driver!.setHighBeam(on));

  Future<void> setLampMode(int index) => _guard(() => _driver!.setLampMode(index));

  Future<void> selectLampGroup(int index) => _guard(() => _driver!.selectLampGroup(index));
}

final deviceControllerProvider = NotifierProvider.family<DeviceController,
    DeviceControllerState, String>(DeviceController.new);

/// Removes a saved device AND tears down its live controller.
///
/// Removing must release the BLE link: the controller otherwise keeps the
/// accessory connected (auto-reconnecting after drops), and these devices
/// stop advertising while connected - so a removed-but-still-connected
/// device never shows up on the Add screen again and cannot be re-added
/// until the app is killed. Always remove through here, never through
/// [SavedDevicesNotifier.remove] directly.
Future<void> removeSavedDevice(ProviderContainer container, String id) async {
  await container.read(deviceControllerProvider(id).notifier).disconnect();
  container.read(savedDevicesProvider.notifier).remove(id);
  container.invalidate(deviceControllerProvider(id));
}
