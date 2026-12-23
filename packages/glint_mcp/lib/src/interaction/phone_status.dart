import 'dart:convert';
import 'dart:io';

import 'bounded_process.dart';

/// What `devicectl` reports about a paired iPhone: name, model, iOS, connection, developer readiness and passcode state; null when the phone does not answer.
Future<Map<String, Object?>?> phoneStatus(String udid) async {
  final tmp = await Directory.systemTemp.createTemp('glint-phone-');
  try {
    final details = '${tmp.path}/details.json';
    final lock = '${tmp.path}/lock.json';
    await runBounded(
      'xcrun',
      ['devicectl', 'device', 'info', 'details', '--device', udid, '--json-output', details, '-q'],
      timeout: const Duration(seconds: 30),
      phase: 'devicectl device details',
    );
    await runBounded(
      'xcrun',
      ['devicectl', 'device', 'info', 'lockState', '--device', udid, '--json-output', lock, '-q'],
      timeout: const Duration(seconds: 30),
      phase: 'devicectl lock state',
    );
    final d = ((jsonDecode(File(details).readAsStringSync()) as Map)['result'] as Map?)?.cast<String, Object?>();
    if (d == null) return null;
    Map<String, Object?> part(String key) => (d[key] as Map?)?.cast<String, Object?>() ?? const {};
    final dp = part('deviceProperties');
    final hp = part('hardwareProperties');
    final cp = part('connectionProperties');
    Map<String, Object?>? l;
    try {
      l = ((jsonDecode(File(lock).readAsStringSync()) as Map)['result'] as Map?)?.cast<String, Object?>();
    } on Object {
      l = null;
    }
    return {
      'name': dp['name'],
      'model': hp['marketingName'],
      'os': 'iOS ${dp['osVersionNumber']}',
      'build': dp['osBuildUpdate'],
      'developerMode': dp['developerModeStatus'],
      'developerImage': dp['ddiServicesAvailable'],
      'connection': cp['transportType'],
      'tunnel': cp['tunnelState'],
      if (l != null) 'passcodeRequired': l['passcodeRequired'],
      if (l != null) 'unlockedSinceBoot': l['unlockedSinceBoot'],
    };
  } on Object {
    return null;
  } finally {
    await tmp.delete(recursive: true);
  }
}

/// How the iPhone reaches this Mac (`wired` or `localNetwork`), from `devicectl`; null when it does not answer.
Future<String?> phoneTransport(String udid) async {
  final tmp = await Directory.systemTemp.createTemp('glint-phone-');
  try {
    final details = '${tmp.path}/details.json';
    await runBounded(
      'xcrun',
      ['devicectl', 'device', 'info', 'details', '--device', udid, '--json-output', details, '-q'],
      timeout: const Duration(seconds: 30),
      phase: 'devicectl device details',
    );
    final d = (jsonDecode(File(details).readAsStringSync()) as Map)['result'] as Map?;
    return (d?['connectionProperties'] as Map?)?['transportType'] as String?;
  } on Object {
    return null;
  } finally {
    await tmp.delete(recursive: true);
  }
}

/// Why an iPhone cannot be used.
typedef PhoneProblem = ({String detail, List<String> nextSteps});

/// Opens the CoreDevice tunnel to [udid] and returns the transport it uses, or why the phone cannot be driven.
Future<({String? transport, PhoneProblem? problem})> wakePhone(String udid) async {
  final tmp = await Directory.systemTemp.createTemp('glint-phone-');
  Future<({Map<String, Object?>? result, String error})> query(String what) async {
    final path = '${tmp.path}/$what.json';
    final run = await runBounded(
      'xcrun',
      ['devicectl', 'device', 'info', what, '--device', udid, '--json-output', path, '-q'],
      timeout: const Duration(seconds: 60),
      phase: 'devicectl waking the iPhone ($what)',
    );
    Map<String, Object?>? result;
    if (run.exitCode == 0 && File(path).existsSync()) {
      result = ((jsonDecode(File(path).readAsStringSync()) as Map)['result'] as Map?)?.cast<String, Object?>();
    }
    return (result: result, error: '${run.stderr}'.trim());
  }

  try {
    final details = await query('details');
    final found = details.result;
    if (found == null) return (transport: null, problem: _unreachable(details.error));
    final transport = (found['connectionProperties'] as Map?)?['transportType'] as String?;
    final problem = phoneProblem(found);
    if (problem != null) return (transport: transport, problem: problem);
    Map<String, Object?>? lock;
    try {
      lock = (await query('lockState')).result;
    } on Object {
      lock = null;
    }
    return (transport: transport, problem: lock?['passcodeRequired'] == true ? _locked : null);
  } on Object catch (e) {
    return (transport: null, problem: _unreachable('$e'));
  } finally {
    await tmp.delete(recursive: true);
  }
}

/// What in a `devicectl device info details` result stops the phone being driven.
PhoneProblem? phoneProblem(Map<String, Object?> details) {
  final connection = details['connectionProperties'] as Map?;
  if (connection?['pairingState'] != 'paired') {
    return (
      detail: 'the iPhone is not paired with this Mac (pairingState ${connection?['pairingState']})',
      nextSteps: const [
        'connect it by cable, unlock it and tap "Trust This Computer", then retry',
        'if no Trust prompt shows, run `xcrun devicectl manage pair --device <udid>`',
      ],
    );
  }
  if ((details['deviceProperties'] as Map?)?['developerModeStatus'] == 'disabled') {
    return (
      detail: 'Developer Mode is off on the iPhone',
      nextSteps: const ['turn on Settings > Privacy & Security > Developer Mode, restart the phone, then retry'],
    );
  }
  if (connection?['tunnelState'] != 'connected') {
    return (
      detail: 'this Mac could not open a tunnel to the iPhone (tunnelState ${connection?['tunnelState']})',
      nextSteps: const [
        'unlock the iPhone, then plug it in by cable or put it on the same Wi-Fi as this Mac, and retry'
      ],
    );
  }
  return null;
}

PhoneProblem _unreachable(String error) => (
      detail: error.isEmpty ? 'devicectl did not answer for this iPhone' : error,
      nextSteps: const [
        'connect the iPhone by cable, unlock it and tap "Trust This Computer" if asked, then retry',
        '`xcrun devicectl list devices` shows the phones this Mac knows',
      ],
    );

const PhoneProblem _locked = (
  detail: 'the iPhone is locked and needs its passcode',
  nextSteps: ['unlock the iPhone and keep its screen on, then retry'],
);
