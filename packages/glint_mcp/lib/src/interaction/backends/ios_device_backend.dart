import 'dart:io';

import '../action.dart';
import '../backend.dart';
import 'flutter_input_backend.dart';
import '../device_hid.dart';
import '../image_size.dart';
import '../phone_prompts.dart';
import '../phone_status.dart';
import '../result.dart';
import '../screen_recording.dart';
import '../touch_path.dart';
import '../bounded_process.dart';

/// A paired physical iPhone driven like a hand would: real touches, keys and buttons through Xcode's Device Hub service, screenshots through `devicectl`.
class IosDeviceBackend extends InteractionBackend {
  IosDeviceBackend({
    required this.udid,
    required this.devicePixelRatio,
    required this.pixelWidth,
    required this.pixelHeight,
    DeviceHid? hid,
    this.run = boundedRun,
  }) : hid = hid ?? DeviceHid(udid: udid);

  final String udid;
  final double devicePixelRatio;
  final double pixelWidth;
  final double pixelHeight;
  final DeviceHid hid;
  final ProcessRunner run;

  @override
  String get label => 'ios-device($udid)';

  @override
  BackendCapabilities get capabilities => const BackendCapabilities(
        keys: true,
        record: true,
        hardwareButtons: {
          HardwareButton.home,
          HardwareButton.lock,
          HardwareButton.unlock,
          HardwareButton.back,
          HardwareButton.appSwitcher,
          HardwareButton.volumeUp,
          HardwareButton.volumeDown,
        },
      );

  String? _turned;

  List<int> _point(int x, int y, int ms) {
    if (_turned case final now?) {
      throw BackendFailure(
          GlintErrorKind.unsupportedBackendAction,
          'the iPhone screen turned since attach (the last capture is $now, attach measured '
          '${pixelWidth.round()}x${pixelHeight.round()}), so a touch would land in the wrong place; nothing was sent',
          nextSteps: const ['turn the phone back to the way it was at attach, then get_scene and retry']);
    }
    return [
      (x.clamp(0, pixelWidth) / pixelWidth * 65535).round(),
      (y.clamp(0, pixelHeight) / pixelHeight * 65535).round(),
      ms,
    ];
  }

  ScreenshotResult _noteOrientation(ScreenshotResult shot) {
    final width = shot.width, height = shot.height;
    if (width != null && height != null) {
      _turned = (width > height) == (pixelWidth > pixelHeight) ? null : '${width}x$height';
    }
    return shot;
  }

  Future<void> _call(Map<String, Object?> request, {int extraMs = 0}) async {
    try {
      await hid.call(request, timeout: Duration(milliseconds: 20000 + extraMs));
    } on DeviceHidError catch (e) {
      throw BackendFailure(e.failure.errorKind, '${request['cmd']} on the iPhone failed: ${e.detail}',
          nextSteps: e.nextSteps, data: {'deviceInput': e.failure.name});
    }
  }

  Future<void> _touch(List<List<int>> points) => _call({'cmd': 'touch', 'points': points}, extraMs: points.last[2]);

  @override
  Future<void> tap({required int physicalX, required int physicalY}) =>
      _touch([_point(physicalX, physicalY, 0), _point(physicalX, physicalY, 50)]);

  @override
  Future<void> longPress({required int physicalX, required int physicalY, required int durationMs}) =>
      _touch([_point(physicalX, physicalY, 0), _point(physicalX, physicalY, durationMs)]);

  @override
  Future<void> swipe({
    required int physicalX1,
    required int physicalY1,
    required int physicalX2,
    required int physicalY2,
    required int durationMs,
    int holdMs = 0,
  }) {
    return _touch([
      for (final p in dragPath(physicalX1, physicalY1, physicalX2, physicalY2, durationMs: durationMs, holdMs: holdMs))
        _point(p.x, p.y, p.ms),
    ]);
  }

  @override
  Future<void> tapSequence(List<({int x, int y})> points, {required int intervalMs}) => _call({
        'cmd': 'taps',
        'points': [for (final p in points) _point(p.x, p.y, 0).sublist(0, 2)],
        'intervalMs': intervalMs,
      }, extraMs: points.length * (intervalMs + 80));

  /// ASCII goes key by key; other text goes through the pasteboard, which the hardware keyboard cannot type.
  @override
  Future<void> typeText(String text, {int? keyDelayMs}) =>
      text.codeUnits.every((c) => c >= 0x20 && c < 0x7f || c == 0x0a || c == 0x09)
          ? _call({'cmd': 'type', 'text': text, if (keyDelayMs != null) 'keyDelayMs': keyDelayMs},
              extraMs: text.length * ((keyDelayMs ?? 12) + 20))
          : _paste(text);

  /// Pastes [text], allows the paste prompt iOS shows for text from another process, then puts the old pasteboard back.
  Future<void> _paste(String text) async {
    final Map<String, Object?> r;
    try {
      r = await hid.call({'cmd': 'paste', 'text': text});
    } on DeviceHidError catch (e) {
      throw BackendFailure(e.failure.errorKind, 'type on the iPhone failed: ${e.detail}', nextSteps: e.nextSteps);
    }
    for (var i = 0; i < 3; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (await answerPhonePrompt(hid, udid,
              question: RegExp('would like to paste', caseSensitive: false), button: 'Allow Paste') !=
          null) {
        break;
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (r['previous'] case final String previous) {
      try {
        await hid.call({'cmd': 'pasteboardSet', 'text': previous});
      } on DeviceHidError {
        // the typed text stays on the pasteboard; nothing else is lost
      }
    }
  }

  @override
  Future<void> pinch({required int physicalX, required int physicalY, required double scale, int durationMs = 400}) {
    final from = 120 * devicePixelRatio / pixelWidth * 65535;
    final center = _point(physicalX, physicalY, 0);
    return _call({
      'cmd': 'pinch',
      'cx': center[0],
      'cy': center[1],
      'fromSpan': from,
      'toSpan': (from * scale).clamp(800, 60000),
      'ms': durationMs,
    }, extraMs: durationMs);
  }

  @override
  Future<void> edgeSwipe(ScreenEdge edge) => switch (edge) {
        ScreenEdge.left => pressHardwareButton(HardwareButton.back),
        ScreenEdge.bottom => pressHardwareButton(HardwareButton.home),
        ScreenEdge.bottomHold => pressHardwareButton(HardwareButton.appSwitcher),
        ScreenEdge.topLeft => _edgeDrag(0.15, 0, 0.15, 0.5),
        ScreenEdge.topRight => _edgeDrag(0.85, 0, 0.85, 0.5),
      };

  @override
  Future<void> pressKey(KeyName key, {int count = 1, Set<KeyModifier> modifiers = const {}}) => _call({
        'cmd': 'key',
        'key': key.name,
        'count': count,
        'modifiers': [for (final m in modifiers) m.name],
      }, extraMs: count * 40);

  @override
  Future<void> selectAll() => _call({
        'cmd': 'key',
        'key': 'a',
        'modifiers': ['cmd']
      });

  /// A real drag between two fractions of the screen, [ms] long; a back swipe from x = 0 registers, a drag from the bottom edge does not.
  Future<void> _edgeDrag(double fx1, double fy1, double fx2, double fy2, {int ms = 300}) {
    int px(double f) => (f * pixelWidth).round();
    int py(double f) => (f * pixelHeight).round();
    return _touch(
        [for (final p in dragPath(px(fx1), py(fy1), px(fx2), py(fy2), durationMs: ms)) _point(p.x, p.y, p.ms)]);
  }

  @override
  Future<void> pressHardwareButton(HardwareButton button) async {
    switch (button) {
      case HardwareButton.home || HardwareButton.lock || HardwareButton.volumeUp || HardwareButton.volumeDown:
        await _call({'cmd': 'button', 'name': button.name});
      case HardwareButton.back:
        await _edgeDrag(0, 0.5, 0.62, 0.5);
      case HardwareButton.appSwitcher:
        await _call({'cmd': 'button', 'name': 'home'});
        await _call({'cmd': 'button', 'name': 'home'});
      case HardwareButton.unlock:
        final status = await phoneStatus(udid);
        if (status?['passcodeRequired'] == true) {
          throw BackendFailure(
              GlintErrorKind.notOnThisDevice, 'the iPhone has a passcode, which only its owner can enter',
              nextSteps: const ['ask the user to unlock the phone, then retry'], data: const {'ability': 'unlock'});
        }
        await _call({'cmd': 'button', 'name': 'lock'});
        await Future<void>.delayed(const Duration(milliseconds: 700));
        await _edgeDrag(0.5, 0.92, 0.5, 0.3, ms: 300);
    }
  }

  @override
  Future<ScreenRecording> startRecording(String path) async {
    final raw = '$path.h265';
    try {
      await hid.call({'cmd': 'recordStart', 'path': raw});
    } on DeviceHidError catch (e) {
      throw BackendFailure(e.failure.errorKind, 'recording the iPhone could not start: ${e.detail}',
          nextSteps: e.nextSteps);
    }
    return _DeviceHubRecording(hid, raw, path, run);
  }

  @override
  Future<void> close() => hid.stop();

  @override
  Future<void> warm() async {
    try {
      await hid.start();
    } on DeviceHidError {
      // reported on the first input that needs the helper
    }
  }

  @override
  Future<ScreenshotResult> screenshot(String path) async {
    try {
      await hid.call({'cmd': 'screenshot', 'path': path}, timeout: const Duration(seconds: 10));
      final size = pngSize(path);
      if (size != null) return _noteOrientation(ScreenshotResult(path: path, width: size.$1, height: size.$2));
    } on DeviceHidError {
      // devicectl below still works without the helper
    }
    final ProcessResult r;
    try {
      r = await runCapped(
        run,
        'xcrun',
        ['devicectl', 'device', 'capture', 'screenshot', '--device', udid, '--destination', path, '-q'],
        timeout: const Duration(seconds: 15),
        phase: 'devicectl screenshot',
      );
    } on Object catch (e) {
      return ScreenshotResult(error: 'could not run devicectl: $e');
    }
    final file = File(path);
    if (r.exitCode != 0 || !file.existsSync()) {
      return ScreenshotResult(error: 'devicectl could not capture the screen: ${'${r.stderr}'.trim()}');
    }
    final size = pngSize(path);
    return _noteOrientation(ScreenshotResult(path: path, width: size?.$1, height: size?.$2));
  }
}

/// A Device Hub recording: the display's HEVC written by the helper, wrapped as mp4 without re-encoding when it stops.
class _DeviceHubRecording implements ScreenRecording {
  _DeviceHubRecording(this.hid, this.raw, this.path, this.run);

  final DeviceHid hid;
  final String raw;
  final String path;
  final ProcessRunner run;

  @override
  final DateTime startedAt = DateTime.now();

  @override
  Future<String> stop() async {
    final r = await hid.call({'cmd': 'recordStop'});
    final frames = (r['frames'] as num?)?.toInt() ?? 0;
    final seconds = (r['seconds'] as num?)?.toDouble() ?? 0;
    final fps = seconds <= 0 || frames == 0 ? 30.0 : (frames / seconds).clamp(1, 120).toDouble();
    final mux = await runCapped(
      run,
      'ffmpeg',
      ['-v', 'error', '-y', '-r', fps.toStringAsFixed(2), '-i', raw, '-c', 'copy', '-tag:v', 'hvc1', path],
      timeout: const Duration(seconds: 60),
      phase: 'ffmpeg wrapping the recording',
    );
    if (mux.exitCode != 0) return raw;
    try {
      File(raw).deleteSync();
    } on Object {
      // the raw stream only takes space
    }
    return path;
  }
}

/// The Device Hub helper behind [backend], when it drives a physical iPhone.
DeviceHid? phoneHid(InteractionBackend backend) => switch (backend) {
      FlutterInputBackend(:final native) => phoneHid(native),
      IosDeviceBackend(:final hid) => hid,
      _ => null,
    };
