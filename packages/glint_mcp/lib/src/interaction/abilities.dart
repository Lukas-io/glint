/// A tool capability that depends on the kind of device, named as attach lists it.
enum Ability {
  notifications('notifications'),
  sensors('sensors'),
  record('record'),
  flowRecording('flow recording'),
  media('media (pick works)'),
  locationPermission('location permission'),
  deviceStatus('device status'),
  deviceAppearance('device appearance'),
  deviceOpenUrl('device openurl'),
  devicePrivacy('device privacy'),
  deviceBiometric('device biometric'),
  shutdown('shutdown_sim');

  const Ability(this.label);
  final String label;
}

/// Why a device lacks an ability, and what to do instead.
typedef AbilityGap = ({String reason, String? instead});

/// What one device cannot do, declared once so attach lists it and every tool refuses it with the same words.
class DeviceAbilities {
  const DeviceAbilities(this.gaps);

  /// No gaps: everything a tool offers on this platform works.
  static const none = DeviceAbilities({});

  final Map<Ability, AbilityGap> gaps;

  bool can(Ability a) => !gaps.containsKey(a);

  /// The compact list attach prints, or null when nothing is missing.
  String? get line => gaps.isEmpty ? null : gaps.keys.map((a) => a.label).join(', ');

  Map<String, Object?> toJson() => {
        for (final e in gaps.entries)
          e.key.name: {'reason': e.value.reason, if (e.value.instead != null) 'instead': e.value.instead},
      };
}

/// A paired physical iPhone: what glint cannot reach on it yet.
const iphoneAbilities = DeviceAbilities({
  Ability.flowRecording: (
    reason: 'flow clips record iOS simulators only, not a physical iPhone',
    instead: 'record steps:[…] touches:true captures a short sequence'
  ),
  Ability.notifications: (
    reason: 'a physical iPhone gives glint no notification list',
    instead: 'test notifications on the iOS simulator'
  ),
  Ability.media: (
    reason: 'a phone has no simctl or adb to seed photos or set media permissions',
    instead: 'choose in the open photo picker with get_scene and tap'
  ),
  Ability.locationPermission: (
    reason: 'devicectl has no privacy setting; only the person holding the phone can change it',
    instead: 'answer the prompt with tap text:"Allow"'
  ),
  Ability.deviceAppearance: (reason: 'dark mode and text size are set in the phone\'s Settings', instead: null),
  Ability.devicePrivacy: (
    reason: 'devicectl has no privacy setting',
    instead: 'answer the app\'s prompt with tap text:"Allow"'
  ),
  Ability.deviceBiometric: (reason: 'Face ID on a phone needs its owner', instead: null),
  Ability.shutdown: (reason: 'glint does not power off a phone', instead: 'kill_app to stop the app'),
});

/// An Android emulator or phone: what glint cannot do on it yet.
const androidAbilities = DeviceAbilities({
  Ability.flowRecording: (
    reason: 'flow clips record iOS simulators only, not Android',
    instead: 'record steps:[…] touches:true captures a short sequence'
  ),
});
