import '../../interaction.dart';
import '../interaction/siminject.dart';
import '../media/sim_camera.dart';

final _unavailable = RegExp(
  r'no (available )?cameras? ((is|are|was|were) )?(available|found|detected|present)'
  r'|no available cameras?\b'
  r'|cameras? ((is|are|was) )?((not|un) ?(available|found|supported))'
  r'|camera_?not_?(found|available)'
  r"|(could ?n[o']t|cannot|can't|unable to|failed to) (find|open) (a |the |any )?camera"
  r'|would like to access (the |your )?camera',
  caseSensitive: false,
);

/// Tells the agent, once per attach, that a simulator with no glint feed has no camera, after the app showed it wants one.
class CameraHint {
  static const step = 'this simulator has no camera until you feed one: media op:camera source:"testcard" '
      '(or an image or video path, or "webcam"; lens:"back"|"front"), then reopen the camera screen; '
      'if the app cached an empty camera list at startup, hot_reload restart:true first';

  bool _missing = false;
  bool _said = false;

  /// Notes screen text, log lines or errors that say no camera is there, or ask for access to one.
  void see(Iterable<String> texts) {
    if (!_said && !_missing) _missing = texts.any(_unavailable.hasMatch);
  }

  /// The step to add to a reply about [device], or null when there is nothing to say.
  String? take(DeviceTarget device) {
    if (_said || !_missing || device is! IosSimulator) return null;
    _missing = false;
    if (SimCamera(SimInjector(device.udid)).current().isNotEmpty) return null;
    _said = true;
    return step;
  }
}
