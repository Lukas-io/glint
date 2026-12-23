import '../../interaction.dart';
import '../interaction/siminject.dart';
import '../media/sim_camera.dart';

const _lens = r'(?:(?:back|front|rear)(?:[- ]facing)? )?';
const _camera = '${_lens}cameras?\\b(?![ -]?roll\\b)';

final _unavailable = RegExp(
  '\\bno (?:available )?$_camera (?:(?:is|are|was|were) )?(?:available|found|detected|present|on|here)\\b'
  '|\\bno available $_camera'
  '|\\b$_camera (?:(?:is|are|was|were) )?(?:not |un)(?:available|found|supported|detected)\\b'
  "|\\b$_camera (?:is|are|was|were)n['’]t (?:available|found|supported|detected)\\b"
  '|camera_?not_?(?:found|available)'
  "|\\b(?:could ?n[o'’]t|cannot|can['’]t|unable to|failed to) (?:find|open) (?:a |the |any )?$_camera"
  '|\\bwould like to access (?:the |your )?$_camera',
  caseSensitive: false,
);

/// Tells the agent, once per attach, that a simulator with no glint feed has no camera, after the app showed it wants one.
class CameraHint {
  static String stepFor(String? bundleId) =>
      'this simulator has no camera until you feed one: media op:camera source:"testcard" (or an image or video '
      'path, or "webcam"; lens:"back"|"front"), then reopen the camera screen and check it; if still none, kill_app '
      'and attach launch:"${bundleId ?? '<bundle id>'}" so the app starts with the camera there';

  bool _missing = false;
  bool _said = false;

  /// Notes screen text, log lines or errors that say no camera is there, or ask for access to one.
  void see(Iterable<String> texts) {
    if (!_said && !_missing) _missing = texts.any(_unavailable.hasMatch);
  }

  /// The step to add to a reply about [device], or null when there is nothing to say.
  String? take(DeviceTarget device, {String? bundleId}) {
    if (_said || !_missing || device is! IosSimulator) return null;
    _missing = false;
    if (_fed(device.udid, bundleId)) return null;
    _said = true;
    return stepFor(bundleId);
  }

  /// A feed counts only while a running app holds the library, since the feed's config outlives a simulator reboot.
  static bool _fed(String udid, String? bundleId) {
    try {
      final injector = SimInjector(udid);
      return SimCamera(injector).current().isNotEmpty &&
          injector.loaded().any((a) => (bundleId == null || a.bundleId == bundleId) && a.modules.contains('camera'));
    } on Object {
      return false;
    }
  }
}
