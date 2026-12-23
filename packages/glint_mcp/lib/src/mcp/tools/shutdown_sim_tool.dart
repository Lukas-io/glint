import 'package:dart_mcp/server.dart';

import '../../../interaction.dart';
import '../envelope.dart';
import '../session.dart';
import '../tool.dart';
import '../tool_args.dart';

/// `shutdown_sim` — shut down a simulator/emulator, or all booted ones.
class ShutdownSimTool extends GlintTool {
  const ShutdownSimTool();

  @override
  bool changesDevice(Map<String, Object?> args) => true;

  @override
  Tool get definition => Tool(
        name: 'shutdown_sim',
        description: 'Shut down a simulator/emulator. device: the one to stop (defaults '
            'to the attached device). all:true shuts down every booted device. '
            'Detaches first if glint is driving the device. A device this '
            'session never attached or launched on is refused unless force:true. '
            'iOS via simctl, Android via adb emu kill.',
        inputSchema: ObjectSchema(
          properties: {
            'device': Schema.string(
              description: 'Device id. Defaults to the attached device.',
            ),
            'all': Schema.bool(
              description: 'Shut down every booted device. Default false.',
            ),
            'force': Schema.bool(
              description: 'Also shut down devices this session never used. Default false.',
            ),
          },
        ),
      );

  @override
  Duration callCeiling(GlintSession session, Map<String, Object?> args) =>
      Duration(minutes: session.runs.recordingAny ? 15 : 2);

  @override
  Future<StructuredResponse> handle(GlintSession session, CallToolRequest request) async {
    final args = request.arguments ?? const {};
    final all = argBool(args, 'all') ?? false;
    final force = argBool(args, 'force') ?? false;
    final attachedDevice = session.active?.device;
    final adbPath = attachedDevice is AndroidDevice ? attachedDevice.adbPath : resolveAdbPath(null) ?? 'adb';
    const launcher = AppLauncher();
    final scan = await DeviceDiscovery(adbPath: adbPath).scan();

    if (all) {
      if (scan.devices.isEmpty) {
        return StructuredResponse(
          summary: 'no booted devices',
          data: const {'shutDown': []},
        );
      }
      final foreign = [
        for (final d in scan.devices)
          if (!session.ownsDevice(d.id)) d.id
      ];
      if (foreign.isNotEmpty && !force) return _notOwned(foreign);
      final done = <String>[];
      for (final app in session.apps) {
        app.expectExit();
      }
      await session.detachAll();
      for (final d in scan.devices) {
        final err = await launcher.shutdown(d.platform, d.id, adbPath: adbPath);
        done.add(err == null ? d.id : '${d.id} (failed: $err)');
      }
      return StructuredResponse(
        summary: 'shut down ${scan.devices.length} device(s)',
        data: {'shutDown': done},
      );
    }

    final deviceArg = args['device'] as String?;
    final deviceId = deviceArg ?? (session.isAttached ? session.device.id : null);
    if (deviceId == null) {
      return StructuredResponse.error(
        summary: 'no device — pass device, all:true, or attach first',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['pass device:"<udid/serial>" or all:true'],
      );
    }
    if (isPhysicalIosUdid(deviceId)) {
      return StructuredResponse.notOnThisDevice(Ability.shutdown, iphoneAbilities.gaps[Ability.shutdown]!);
    }
    if (!force && !session.ownsDevice(deviceId)) return _notOwned([deviceId]);
    final platform = _platformOf(deviceId, scan, session);
    final isThisDevice = session.hasApp(deviceId);
    if (isThisDevice) await session.detach(deviceId: deviceId);

    final err = await launcher.shutdown(platform, deviceId, adbPath: adbPath);
    if (err != null) {
      return StructuredResponse.error(
        summary: 'could not shut down $deviceId',
        errorKind: GlintErrorKind.backendToolError,
        detail: err,
      );
    }
    return StructuredResponse(
      summary: 'shut down $deviceId',
      data: {'device': deviceId, if (isThisDevice) 'detached': true},
    );
  }

  StructuredResponse _notOwned(List<String> ids) => StructuredResponse.error(
        summary: 'refused: this session never attached or launched on ${ids.join(", ")}',
        errorKind: GlintErrorKind.notOwned,
        detail: 'another project or agent may be using ${ids.length == 1 ? "it" : "them"}',
        nextSteps: const [
          'shut down only your own device: shutdown_sim with no args',
          'only if the user asked for it: pass force:true',
        ],
      );

  // Booted scan first; else the attached device; else infer from the id shape
  // (an iOS UDID is 36-char hyphenated hex).
  DevicePlatform _platformOf(String id, DiscoveryResult scan, GlintSession session) {
    for (final d in scan.devices) {
      if (d.id == id) return d.platform;
    }
    final pooled = session.appFor(id);
    if (pooled != null) return pooled.platform;
    return id.length == 36 && id.contains('-') ? DevicePlatform.ios : DevicePlatform.android;
  }
}
