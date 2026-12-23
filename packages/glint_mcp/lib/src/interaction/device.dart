import 'abilities.dart';
import 'backend.dart';
import 'android_server.dart';
import 'backends/adb_backend.dart';
import 'backends/flutter_input_backend.dart';
import 'backends/ios_device_backend.dart';
import 'backends/ios_sim_backend.dart';
import 'backends/xctest_backend.dart';
import 'input_route.dart';
import 'ios_toolchain.dart';
import 'xctest_runner.dart';

/// One device glint can drive; hides the [AdbBackend] / [IosSimBackend] choice and the per-platform coordinate math.
sealed class DeviceTarget {
  const DeviceTarget();

  DevicePlatform get platform;

  /// iOS UDID or Android serial.
  String get id;

  /// Logical-coords→physical-pixels scale. Device mode passes screenshot
  /// pixels (1.0); Flutter mode passes logical points, so this is the real DPR.
  double get devicePixelRatio;

  /// Screen size for device-mode center anchoring, or null if unknown.
  ({double w, double h})? get screenSize;

  /// Where this device's gestures go; see [InputRoute].
  InputRoute get route;

  /// What this kind of device cannot do.
  DeviceAbilities get abilities => DeviceAbilities.none;

  InteractionBackend createBackend();
}

/// [native] behind the router, so every action reports how it was delivered and `app`/`auto` reach inside Flutter.
InteractionBackend _routed(InteractionBackend native, double devicePixelRatio, InputRoute route) =>
    FlutterInputBackend(native: native, devicePixelRatio: devicePixelRatio, route: route);

enum DevicePlatform { android, ios }

class AndroidDevice extends DeviceTarget {
  const AndroidDevice({
    required this.serial,
    this.adbPath = 'adb',
    this.screenWidth,
    this.screenHeight,
    this.devicePixelRatio = 1.0,
    this.server,
    this.route = InputRoute.device,
  });

  @override
  final InputRoute route;

  /// glint's resident server on this device, when attach could start it.
  final AndroidServer? server;

  /// adb `-s` serial, e.g. `emulator-5554`.
  final String serial;
  final String adbPath;

  /// Screen pixels, set in device mode (from a screenshot); null in Flutter mode.
  final double? screenWidth;
  final double? screenHeight;

  /// 1.0 in device mode (adb takes physical pixels); the real DPR in Flutter
  /// mode so logical-point coordinate gestures scale to physical pixels.
  @override
  final double devicePixelRatio;

  @override
  DevicePlatform get platform => DevicePlatform.android;

  @override
  String get id => serial;

  @override
  DeviceAbilities get abilities => androidAbilities;

  @override
  ({double w, double h})? get screenSize =>
      (screenWidth != null && screenHeight != null) ? (w: screenWidth!, h: screenHeight!) : null;

  @override
  InteractionBackend createBackend() =>
      _routed(AdbBackend(deviceSerial: serial, adbPath: adbPath, server: server), devicePixelRatio, route);
}

/// A paired physical iPhone: input inside the Flutter app where it can, real touches through Device Hub for everything else, screenshots through devicectl.
class IosDevice extends DeviceTarget {
  const IosDevice({
    required this.udid,
    required this.logicalWidth,
    required this.logicalHeight,
    required this.devicePixelRatio,
    this.route = InputRoute.auto,
  });

  final String udid;
  final double logicalWidth;
  final double logicalHeight;

  @override
  final InputRoute route;

  @override
  final double devicePixelRatio;

  @override
  DevicePlatform get platform => DevicePlatform.ios;

  @override
  String get id => udid;

  @override
  ({double w, double h})? get screenSize => (w: logicalWidth, h: logicalHeight);

  @override
  DeviceAbilities get abilities => iphoneAbilities;

  @override
  InteractionBackend createBackend() => _routed(
        IosDeviceBackend(
          udid: udid,
          devicePixelRatio: devicePixelRatio,
          pixelWidth: logicalWidth * devicePixelRatio,
          pixelHeight: logicalHeight * devicePixelRatio,
        ),
        devicePixelRatio,
        route,
      );
}

class IosSimulator extends DeviceTarget {
  const IosSimulator({
    required this.udid,
    required this.logicalWidth,
    required this.logicalHeight,
    required this.devicePixelRatio,
    required this.bridgePath,
    this.toolchain,
    this.hidMode = 'auto',
    this.runner,
    this.pixelsPerPoint,
    this.route = InputRoute.device,
  });

  @override
  final InputRoute route;

  final String udid;

  /// Logical size in points (Flutter mode) or screenshot pixels (device mode).
  final double logicalWidth;
  final double logicalHeight;

  @override
  final double devicePixelRatio;

  /// Path to the compiled `glint-iossim` Swift binary.
  final String bridgePath;

  final IosToolchain? toolchain;

  /// The bridge's input transport: `auto`, `dtuhid` or `indigo`.
  final String hidMode;

  /// When set, input goes through this XCUITest runner instead of the bridge.
  final XcTestRunner? runner;

  /// Device mode with a runner: screenshot pixels per point, so pixel coordinates reach the runner as points.
  final double? pixelsPerPoint;

  @override
  DevicePlatform get platform => DevicePlatform.ios;

  @override
  String get id => udid;

  @override
  ({double w, double h})? get screenSize => (w: logicalWidth, h: logicalHeight);

  @override
  InteractionBackend createBackend() {
    final sim = IosSimBackend(
      udid: udid,
      deviceLogicalWidth: logicalWidth,
      deviceLogicalHeight: logicalHeight,
      devicePixelRatio: devicePixelRatio,
      binaryPath: bridgePath,
      toolchain: toolchain,
      hidMode: hidMode,
    );
    final r = runner;
    return _routed(
        r == null ? sim : XcTestBackend(runner: r, sim: sim, pixelsPerPoint: pixelsPerPoint), devicePixelRatio, route);
  }
}
