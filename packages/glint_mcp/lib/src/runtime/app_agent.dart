import 'dart:async';
import 'dart:io';

import 'flutter_runtime.dart';
import 'vm_service_runtime.dart';

/// The service extension the agent registers; the version suffix makes a newer glint install its own beside an older one.
const String kAgentExtension = 'ext.flutter.glintAgent16';

/// The Flutter library the agent is compiled in: it sees the binding, gestures, focus, editing and `characters`.
const String _agentLibrary = 'widgets/editable_text.dart';

/// Lifecycle changes the agent posts on the Extension stream.
const String kAgentLifecycleEvent = 'glint.lifecycle';

/// Errors the agent's chained `FlutterError.onError` and `PlatformDispatcher.onError` post on the Extension stream.
const String kAgentErrorEvent = 'glint.error';

/// The environment variable holding the user's own on-screen error phrases, separated by `|`.
const String errorTextEnv = 'GLINT_ERROR_TEXT';

/// The user's own on-screen error phrases, matched as plain text ignoring case.
final List<String> errorTextPhrases = parseErrorText(Platform.environment[errorTextEnv]);

/// The first 20 distinct phrases of [raw] that are 3 to 100 characters long once trimmed.
List<String> parseErrorText(String? raw) => (raw ?? '')
    .split('|')
    .map((s) => s.trim())
    .where((s) => s.length >= 3 && s.length <= 100)
    .toSet()
    .take(20)
    .toList();

/// glint's helper inside the app, installed once per isolate by one eval: input, settle and lifecycle each become one service-extension call with nothing to compile.
class AppAgent {
  AppAgent._(this.runtime);

  static final _agents = Expando<AppAgent>();

  /// The agent for [runtime]; null for runtimes that cannot call service extensions.
  static AppAgent? of(FlutterRuntime runtime) =>
      runtime is VmServiceRuntime ? (_agents[runtime] ??= AppAgent._(runtime)) : null;

  final VmServiceRuntime runtime;
  String? _installedIn;

  /// The app's clock minus glint's, from the time the install reply carries; null when it carried none.
  int? _clockOffsetMs;

  /// The app's clock minus glint's in milliseconds, or null before the first install reply.
  int? get clockOffsetMs => _clockOffsetMs;

  /// Whether the agent runs in the current isolate, which needs a debug build.
  bool get installed => _installedIn == runtime.flutterIsolateId;

  /// Whether the app draws each touch; put back whenever the agent installs into a fresh isolate (attach, hot restart).
  bool showTouches = false;

  /// Whether the overlay draws only the touches glint itself sends through the app, because the device already draws every real touch.
  bool ownTouchesOnly = false;

  /// Turns the touch overlay on or off: `{on}`, plus `reason` (`notDebug`) when it could not be drawn.
  Future<Map<String, Object?>> setTouches(bool on, {bool ownOnly = false}) {
    showTouches = on;
    ownTouchesOnly = ownOnly;
    return call({'op': 'touches', 'on': '$on', 'own': '$ownOnly'});
  }

  /// Calls the agent with [args], installing it first in a fresh isolate (after attach or a hot restart); with [dropLate] the app skips the call if it only runs after [timeout], so input glint gave up on never lands later.
  Future<Map<String, Object?>> call(Map<String, String> args, {Duration? timeout, bool dropLate = false}) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      if (_installedIn != runtime.flutterIsolateId) await _install();
      final offset = _clockOffsetMs;
      final sent = dropLate && timeout != null && offset != null
          ? {...args, 'expires': '${DateTime.now().millisecondsSinceEpoch + offset + timeout.inMilliseconds}'}
          : args;
      final reply = await runtime.callExtensionOrNull(kAgentExtension, sent, timeout: timeout);
      if (reply != null) return reply;
      _installedIn = null;
    }
    throw RuntimeEvalError(kAgentExtension, 'the in-app agent did not register');
  }

  /// Installs the agent and puts back [showTouches]; an agent already present may still draw touches for an earlier glint, so it hears the setting too.
  Future<void> _install() async {
    final isolateBefore = runtime.flutterIsolateId;
    final r = await VmServiceRuntime.withCallLimit(
        null, () => runtime.evaluateIn(_source.replaceAll('\n', ' '), librarySuffix: _agentLibrary));
    final received = DateTime.now().millisecondsSinceEpoch;
    final reply = (r.valueAsString ?? '').split(' ');
    final status = reply.first;
    if (status != 'installed' && status != 'present') {
      throw RuntimeEvalError(kAgentExtension, 'install replied ${r.valueAsString ?? r.kind}');
    }
    final isolateAfter = runtime.flutterIsolateId;
    _installedIn = isolateBefore == isolateAfter ? isolateAfter : null;
    final appNow = reply.length > 1 ? int.tryParse(reply[1]) : null;
    _clockOffsetMs = appNow == null ? null : appNow - received;
    final present = status == 'present';
    if (errorTextPhrases.isNotEmpty || present) {
      await _restore({'op': 'errorText', 'phrases': errorTextPhrases.join('|')});
    }
    if (showTouches || present) {
      await _restore({'op': 'touches', 'on': '$showTouches', 'own': '$ownTouchesOnly'});
    }
  }

  /// Sends a setting to a freshly installed agent; a failure never blocks input or settle.
  Future<void> _restore(Map<String, String> args) async {
    try {
      await runtime.callExtensionOrNull(kAgentExtension, args);
    } on Object {
      return;
    }
  }

  /// Lifecycle states the agent posts, as the app sees them (`resumed`, `inactive`, ...).
  Stream<String> get lifecycle => runtime.extensionEvents
      .where((e) => e.extensionKind == kAgentLifecycleEvent)
      .map((e) => '${e.extensionData?.data['state']}');

  /// Errors the app raised, as posted by the agent's chained error handlers.
  Stream<Map<String, Object?>> get errors => runtime.extensionEvents
      .where((e) => e.extensionKind == kAgentErrorEvent)
      .map((e) => (e.extensionData?.data ?? const <String, Object?>{}).cast<String, Object?>());
}

/// The agent's source. Returns `installed`, or `present` when this isolate already has it.
const String _source = r'''
(() {
  final b = WidgetsBinding.instance;
  var lastBuild = DateTime.now().millisecondsSinceEpoch;
  var buildCount = 0;
  bool routeMoving() {
    var moving = false;
    void visit(Element e) {
      if (moving) return;
      if (e.widget.runtimeType.toString().startsWith('_ModalScope')) {
        final route = (e.widget as dynamic).route;
        for (final a in [route.animation, route.secondaryAnimation]) {
          final status = a?.status.toString() ?? '';
          if (status.endsWith('forward') || status.endsWith('reverse')) moving = true;
        }
      }
      e.visitChildren(visit);
    }
    b.rootElement?.visitChildren(visit);
    return moving;
  }
  int signature() {
    var h = 0;
    void mix(Object? v) { h = (h * 31 + v.hashCode) & 0x3fffffff; }
    void visit(Element e) {
      mix(e.widget.runtimeType);
      if (e is RenderObjectElement) {
        final ro = e.renderObject;
        if (ro is RenderParagraph) mix(ro.text.toPlainText());
        try {
          final c = SemanticsConfiguration();
          ro.describeSemanticsConfiguration(c);
          mix(c.label);
          mix(c.value);
          mix(c.isChecked);
          mix(c.isToggled);
          mix(c.isSelected);
          mix(c.isEnabled);
        } catch (_) {}
      }
      e.debugVisitOnstageChildren(visit);
    }
    b.rootElement?.debugVisitOnstageChildren(visit);
    return h;
  }
  bool covered() { final l = b.lifecycleState; return l != null && l != AppLifecycleState.resumed; }
  EditableTextState? field() => FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>();
  String? editable() {
    if (covered()) return 'systemSurface';
    final s = field();
    if (s == null) return 'noFocus';
    if (s.widget.readOnly) return 'readOnly';
    return null;
  }
  void later<T>(T value, void Function(T) into) { Future<T>.value(value).then(into); }
  Future<void> ran() => Future<void>.delayed(Duration.zero);
  void put(String c) {
    final s = field();
    if (s == null) throw 'focus left the field';
    final v = s.textEditingValue;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    if (c == '\n' && s.widget.maxLines == 1) { later(s.widget.textInputAction ?? TextInputAction.done, s.performAction); return; }
    later(TextEditingValue(text: v.text.replaceRange(sel.start, sel.end, c), selection: TextSelection.collapsed(offset: sel.start + c.length)), s.updateEditingValue);
  }
  void edit(String key) {
    final s = field();
    if (s == null) throw 'focus left the field';
    final v = s.textEditingValue;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    final before = v.text.substring(0, sel.start).characters;
    final after = v.text.substring(sel.end).characters;
    switch (key) {
      case 'backspace':
        final cut = sel.isCollapsed ? before.skipLast(1).toString().length : sel.start;
        later(TextEditingValue(text: v.text.replaceRange(cut, sel.end, ''), selection: TextSelection.collapsed(offset: cut)), s.updateEditingValue);
      case 'delete':
        final end = sel.isCollapsed ? sel.end + (after.isEmpty ? 0 : after.first.length) : sel.end;
        later(TextEditingValue(text: v.text.replaceRange(sel.start, end, ''), selection: TextSelection.collapsed(offset: sel.start)), s.updateEditingValue);
      case 'left':
        later(v.copyWith(selection: TextSelection.collapsed(offset: sel.isCollapsed ? before.skipLast(1).toString().length : sel.start)), s.updateEditingValue);
      case 'right':
        later(v.copyWith(selection: TextSelection.collapsed(offset: sel.isCollapsed ? sel.end + (after.isEmpty ? 0 : after.first.length) : sel.end)), s.updateEditingValue);
      case 'space':
        put(' ');
      case 'enter':
        put('\n');
    }
  }
  var touchesOn = false;
  var ownOnly = false;
  final own = <int>{};
  var ticking = false;
  final clock = Stopwatch()..start();
  final fingers = <int, List<List<double>>>{};
  final fingerViews = <int, int>{};
  final ripples = <List<double>>[];
  const ringMs = 280.0;
  const trailMs = 140.0;
  const radius = 15.0;
  void repaint() { for (final v in b.renderViews) { v.markNeedsPaint(); } }
  void tick(Duration _) {
    ticking = false;
    if (!touchesOn) return;
    final now = clock.elapsedMilliseconds.toDouble();
    ripples.removeWhere((r) => now - r[2] >= ringMs);
    for (final t in fingers.values) {
      while (t.length > 1 && now - t.first[2] > trailMs) { t.removeAt(0); }
    }
    repaint();
    if (ripples.isNotEmpty || fingers.values.any((t) => t.length > 1)) { ticking = true; SchedulerBinding.instance.scheduleFrameCallback(tick); }
  }
  void onPointer(PointerEvent e) {
    if (ownOnly && !own.contains(e.pointer)) return;
    final now = clock.elapsedMilliseconds.toDouble();
    final at = [e.position.dx, e.position.dy, now];
    if (e is PointerDownEvent) {
      fingers[e.pointer] = [at];
      fingerViews[e.pointer] = e.viewId;
    } else if (e is PointerMoveEvent) {
      final t = fingers[e.pointer];
      if (t == null) return;
      t.add(at);
      if (t.length > 40) t.removeAt(0);
    } else if (e is PointerUpEvent || e is PointerCancelEvent) {
      final view = fingerViews.remove(e.pointer);
      if (fingers.remove(e.pointer) == null) return;
      if (e is PointerUpEvent) ripples.add([e.position.dx, e.position.dy, now, (view ?? e.viewId).toDouble()]);
    } else {
      return;
    }
    repaint();
    if (!ticking) { ticking = true; SchedulerBinding.instance.scheduleFrameCallback(tick); }
  }
  void finger(Canvas c, Offset at, double a, double scale) {
    final r = radius * scale;
    c.drawCircle(at, r + 2, Paint()..color = Color.fromRGBO(4, 102, 200, 0.28 * a)..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
    c.drawCircle(at, r, Paint()..color = Color.fromRGBO(255, 255, 255, 0.85 * a));
    c.drawCircle(at, r, Paint()..style = PaintingStyle.stroke..strokeWidth = 2.5..color = Color.fromRGBO(4, 102, 200, a));
  }
  void paintTouches(PaintingContext context, Offset offset, RenderView view) {
    if (fingers.isEmpty && ripples.isEmpty) return;
    final id = view.flutterView.viewId.toDouble();
    final c = context.canvas;
    final now = clock.elapsedMilliseconds.toDouble();
    for (final r in ripples) {
      if (r[3] != id) continue;
      final k = ((now - r[2]) / ringMs).clamp(0.0, 1.0);
      final grow = 1 - (1 - k) * (1 - k) * (1 - k);
      final at = offset + Offset(r[0], r[1]);
      c.drawCircle(at, radius * (1 + 1.6 * grow), Paint()..style = PaintingStyle.stroke..strokeWidth = 2.5..color = Color.fromRGBO(4, 102, 200, 0.9 * (1 - k)));
      finger(c, at, 1 - k, 1);
    }
    for (final f in fingers.entries) {
      if (fingerViews[f.key] != view.flutterView.viewId) continue;
      final t = f.value;
      if (t.length > 1) {
        final path = Path()..moveTo(offset.dx + t.first[0], offset.dy + t.first[1]);
        for (final q in t.skip(1)) { path.lineTo(offset.dx + q[0], offset.dy + q[1]); }
        c.drawPath(path, Paint()..style = PaintingStyle.stroke..strokeWidth = radius * 1.1..strokeCap = StrokeCap.round..strokeJoin = StrokeJoin.round..color = Color.fromRGBO(4, 102, 200, 0.4));
      }
      finger(c, offset + Offset(t.last[0], t.last[1]), 1, 0.92);
    }
  }
  var ownPhrases = <String>[];
  Future<Map<String, dynamic>> handle(Map<String, String> p) async {
    final op = p['op'];
    final expires = int.tryParse(p['expires'] ?? '');
    if (expires != null && DateTime.now().millisecondsSinceEpoch > expires) return {'status': 'expired'};
    if (op == 'lifecycle') return {'state': b.lifecycleState?.name ?? 'resumed'};
    if (op == 'errorText') {
      ownPhrases = (p['phrases'] ?? '').toLowerCase().split('|').where((s) => s.isNotEmpty).toList();
      return {'status': 'ok'};
    }
    if (op == 'settle') {
      final quietMs = int.parse(p['quietMs'] ?? '100');
      final floorMs = int.parse(p['floorMs'] ?? '300');
      final ceilingMs = int.parse(p['ceilingMs'] ?? '1500');
      final start = DateTime.now().millisecondsSinceEpoch;
      while (true) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final elapsed = now - start;
        final sinceBuild = now - (lastBuild > start ? lastBuild : start);
        final calm = b.schedulerPhase == SchedulerPhase.idle && (sinceBuild >= quietMs || elapsed >= floorMs);
        if (calm && !routeMoving()) return {'status': 'settled', 'ms': elapsed};
        if (elapsed >= ceilingMs) return {'status': 'animating', 'ms': elapsed};
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
    }
    if (op == 'touch') {
      if (covered()) return {'status': 'systemSurface'};
      final view = b.platformDispatcher.implicitView;
      if (view == null) return {'status': 'outside'};
      final pts = [for (final s in p['pts']!.split(';')) [for (final v in s.split(',')) double.parse(v)]];
      final dpr = view.devicePixelRatio;
      final size = view.physicalSize / dpr;
      final first = Offset(pts[0][0], pts[0][1]);
      if (first.dx < 0 || first.dy < 0 || first.dx > size.width || first.dy > size.height) return {'status': 'outside'};
      if (view.viewInsets.bottom > 0 && first.dy > size.height - view.viewInsets.bottom / dpr) return {'status': 'keyboard'};
      final hit = HitTestResult();
      b.hitTestInView(hit, first, view.viewId);
      if (hit.path.any((e) { final t = e.target.runtimeType.toString(); return t.contains('UiKitView') || t.contains('AppKitView') || t.contains('AndroidView') || t.contains('PlatformView'); })) return {'status': 'platformView'};
      final pointer = int.parse(p['pointer']!);
      own.add(pointer);
      final t0 = DateTime.now().microsecondsSinceEpoch;
      final clock = Stopwatch()..start();
      Duration at(double ms) => Duration(microseconds: t0 + (ms * 1000).round());
      var travelled = false;
      for (var i = 0; i < pts.length; i++) {
        final q = pts[i];
        final wait = q[2] - clock.elapsedMicroseconds / 1000;
        if (wait > 0) await Future<void>.delayed(Duration(microseconds: (wait * 1000).round()));
        final pos = Offset(q[0], q[1]);
        if (i == 0) {
          later(PointerDownEvent(viewId: view.viewId, pointer: pointer, kind: PointerDeviceKind.touch, position: pos, timeStamp: at(0)), b.handlePointerEvent);
        } else {
          final prev = Offset(pts[i - 1][0], pts[i - 1][1]);
          if (pos != prev) travelled = true;
          if (travelled) later(PointerMoveEvent(viewId: view.viewId, pointer: pointer, kind: PointerDeviceKind.touch, position: pos, delta: pos - prev, timeStamp: at(q[2])), b.handlePointerEvent);
        }
        if (i == pts.length - 1) later(PointerUpEvent(viewId: view.viewId, pointer: pointer, kind: PointerDeviceKind.touch, position: pos, timeStamp: at(q[2])), b.handlePointerEvent);
      }
      await ran();
      own.remove(pointer);
      return {'status': 'ok'};
    }
    if (op == 'pinch') {
      if (covered()) return {'status': 'systemSurface'};
      final view = b.platformDispatcher.implicitView;
      if (view == null) return {'status': 'outside'};
      final cx = double.parse(p['cx']!);
      final cy = double.parse(p['cy']!);
      final from = double.parse(p['from']!);
      final to = double.parse(p['to']!);
      final ms = int.parse(p['ms'] ?? '400');
      final base = int.parse(p['pointer']!);
      own.addAll([base, base + 1]);
      final steps = ms ~/ 16 < 3 ? 3 : ms ~/ 16;
      final t0 = DateTime.now().microsecondsSinceEpoch;
      Offset at(int finger, double span) => Offset(cx + (finger == 0 ? -span / 2 : span / 2), cy);
      for (var finger = 0; finger < 2; finger++) {
        later(PointerDownEvent(viewId: view.viewId, pointer: base + finger, kind: PointerDeviceKind.touch, position: at(finger, from), timeStamp: Duration(microseconds: t0)), b.handlePointerEvent);
      }
      var prev = from;
      for (var i = 1; i <= steps; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 16));
        final span = from + (to - from) * i / steps;
        final stamp = Duration(microseconds: DateTime.now().microsecondsSinceEpoch);
        for (var finger = 0; finger < 2; finger++) {
          final pos = at(finger, span);
          later(PointerMoveEvent(viewId: view.viewId, pointer: base + finger, kind: PointerDeviceKind.touch, position: pos, delta: pos - at(finger, prev), timeStamp: stamp), b.handlePointerEvent);
        }
        prev = span;
      }
      final end = Duration(microseconds: DateTime.now().microsecondsSinceEpoch);
      for (var finger = 0; finger < 2; finger++) {
        later(PointerUpEvent(viewId: view.viewId, pointer: base + finger, kind: PointerDeviceKind.touch, position: at(finger, to), timeStamp: end), b.handlePointerEvent);
      }
      await ran();
      own.removeAll([base, base + 1]);
      return {'status': 'ok'};
    }
    if (op == 'touches') {
      final want = p['on'] == 'true';
      ownOnly = p['own'] == 'true';
      if (want == touchesOn) return {'on': touchesOn};
      if (want) {
        var asserts = false;
        assert(() { asserts = true; return true; }());
        if (!asserts) return {'on': false, 'reason': 'notDebug'};
        b.pointerRouter.addGlobalRoute(onPointer);
        RenderView.debugAddPaintCallback(paintTouches);
        touchesOn = true;
      } else {
        b.pointerRouter.removeGlobalRoute(onPointer);
        RenderView.debugRemovePaintCallback(paintTouches);
        touchesOn = false;
        fingers.clear();
        fingerViews.clear();
        ripples.clear();
      }
      repaint();
      return {'on': touchesOn};
    }
    if (op == 'mark') {
      final animating = b.transientCallbackCount > 0;
      final timer = Stopwatch()..start();
      final sig = animating ? signature() : -1;
      return {'builds': buildCount, 'sig': sig, 'at': DateTime.now().millisecondsSinceEpoch, 'walkMs': timer.elapsedMicroseconds / 1000};
    }
    if (op == 'awaitBuild') {
      final windowMs = int.parse(p['ms'] ?? '1500');
      final since = int.parse(p['since'] ?? '$buildCount');
      final given = int.parse(p['sig'] ?? '-1');
      final baseline = given == -1 ? signature() : given;
      final base = int.parse(p['at'] ?? '${DateTime.now().millisecondsSinceEpoch}');
      final start = DateTime.now().millisecondsSinceEpoch;
      var seen = since;
      var dirty = buildCount > since;
      var firstDirtyAt = dirty ? base : 0;
      var lastWalkAt = 0;
      var walkEvery = 250;
      var walks = 0;
      Map<String, Object?> changed(int at) => {'built': true, 'ms': at - base, 'builds': buildCount - since};
      if (dirty && b.transientCallbackCount == 0) return changed(base);
      bool walkChanged() {
        final timer = Stopwatch()..start();
        final differs = signature() != baseline;
        if (timer.elapsedMicroseconds > 8000) walkEvery *= 2;
        return differs;
      }
      while (DateTime.now().millisecondsSinceEpoch - start < windowMs) {
        final now = DateTime.now().millisecondsSinceEpoch;
        if (buildCount > seen) {
          seen = buildCount;
          if (!dirty) { dirty = true; firstDirtyAt = now; }
          if (b.transientCallbackCount == 0) return changed(now);
        }
        if (dirty && walks < 16 && now - lastWalkAt >= walkEvery && now - firstDirtyAt >= 40) {
          lastWalkAt = now;
          walks++;
          if (walkChanged()) return changed(firstDirtyAt);
          dirty = false;
        }
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
      if (dirty && walkChanged()) return changed(firstDirtyAt);
      return {'built': false, 'ms': lastBuild - base, 'builds': buildCount - since};
    }
    final miss = editable();
    if (miss != null) return {'status': miss};
    if (op == 'type') {
      final cs = p['text']!.characters.toList();
      final gap = int.parse(p['gapMs'] ?? '0');
      for (var i = 0; i < cs.length; i++) {
        try {
          put(cs[i]);
        } catch (e) {
          return {'status': 'partial', 'delivered': i, 'of': cs.length, 'error': '$e'};
        }
        await ran();
        if (gap > 0 && i < cs.length - 1) await Future<void>.delayed(Duration(milliseconds: gap));
      }
      return {'status': 'ok'};
    }
    if (op == 'key') {
      final count = int.parse(p['count'] ?? '1');
      for (var i = 0; i < count; i++) {
        try {
          edit(p['key']!);
        } catch (e) {
          return {'status': 'partial', 'delivered': i, 'of': count, 'error': '$e'};
        }
        await ran();
      }
      return {'status': 'ok'};
    }
    if (op == 'selectAll') {
      later(SelectionChangedCause.keyboard, field()!.selectAll);
      await ran();
      return {'status': 'ok'};
    }
    return {'status': 'unknownOp'};
  }
  try {
    b.registerServiceExtension(name: 'glintAgent16', callback: handle);
  } catch (e) {
    return 'present ' + DateTime.now().millisecondsSinceEpoch.toString();
  }
  final owner = b.buildOwner!;
  final scheduled = owner.onBuildScheduled;
  owner.onBuildScheduled = () { lastBuild = DateTime.now().millisecondsSinceEpoch; buildCount++; scheduled?.call(); };
  AppLifecycleListener(onStateChange: (s) => b.postEvent('glint.lifecycle', {'state': s.name}));
  final errorWording = RegExp(r"something went wrong|an error (has )?occurred|unexpected error|failed to load|(couldn.?t|could not) load|unable to connect", caseSensitive: false);
  final errorRaw = RegExp(r"SocketException|Exception:|is not a subtype of");
  final shownErrors = <String>{};
  var scanEvery = 1000;
  var lastScanAt = 0;
  var scanArmed = false;
  bool onScreen(RenderObject ro) {
    final view = b.platformDispatcher.implicitView;
    if (view == null || ro is! RenderBox || !ro.attached || !ro.hasSize || ro.size.isEmpty) return false;
    RenderObject? up = ro;
    while (up != null) {
      if (up is RenderOpacity && up.opacity == 0) return false;
      if (up is RenderAnimatedOpacity && up.opacity.value == 0) return false;
      up = up.parent as RenderObject?;
    }
    final box = ro as RenderBox;
    return (box.localToGlobal(Offset.zero) & box.size).overlaps(Offset.zero & (view.physicalSize / view.devicePixelRatio));
  }
  var leftover = <MapEntry<Element, String>>[];
  final seenErrors = <String>{};
  final waitingErrors = <String, List<String>>{};
  bool walk(List<MapEntry<Element, String>> stack, Map<String, List<String>> found) {
    final timer = Stopwatch()..start();
    var nodes = 0;
    while (stack.isNotEmpty) {
      if (nodes >= 3000 || (nodes % 64 == 63 && timer.elapsedMicroseconds > 4000)) return false;
      nodes++;
      final next = stack.removeLast();
      final e = next.key;
      if (!e.mounted) continue;
      var here = next.value;
      if (e is StatefulElement && e.widget.runtimeType.toString().startsWith('_ModalScope')) {
        try { here = (e.widget as dynamic).route.settings.name ?? here; } catch (_) {}
      }
      if (e is RenderObjectElement) {
        final ro = e.renderObject;
        if (ro is RenderParagraph) {
          final text = ro.text.toPlainText().trim();
          if (text.length <= 200 && (errorWording.hasMatch(text) || errorRaw.hasMatch(text) || ownPhrases.any(text.toLowerCase().contains)) && onScreen(ro)) found[text.replaceAll(RegExp(r"[0-9]+"), '#')] = [text, here];
        }
      }
      e.debugVisitOnstageChildren((c) => stack.add(MapEntry(c, here)));
    }
    return true;
  }
  void scanScreen() {
    final root = b.rootElement;
    if (covered() || root == null) return;
    final timer = Stopwatch()..start();
    final found = <String, List<String>>{};
    final top = [MapEntry<Element, String>(root, '')];
    var complete = walk(top, found);
    if (complete) {
      leftover = [];
      seenErrors.clear();
    } else if (leftover.isEmpty) {
      leftover = top;
    } else {
      complete = walk(leftover, found);
    }
    seenErrors.addAll(found.keys);
    for (final entry in found.entries) {
      if (!shownErrors.contains(entry.key)) waitingErrors[entry.key] = entry.value;
    }
    if (complete) {
      shownErrors.retainAll(seenErrors);
      waitingErrors.removeWhere((key, _) => !seenErrors.contains(key));
      seenErrors.clear();
    }
    for (final key in waitingErrors.keys.take(3).toList()) {
      final entry = waitingErrors.remove(key)!;
      shownErrors.add(key);
      b.postEvent('glint.error', {'source': 'screen', 'summary': entry[0], 'route': entry[1]});
    }
    final slower = scanEvery * 2 > 8000 ? 8000 : scanEvery * 2;
    scanEvery = timer.elapsedMicroseconds > 4000 ? slower : 1000;
  }
  void armScan(int ms) {
    if (scanArmed) return;
    scanArmed = true;
    Future<void>.delayed(Duration(milliseconds: ms), () {
      scanArmed = false;
      final now = DateTime.now().millisecondsSinceEpoch;
      final due = lastScanAt + scanEvery - now;
      if (due > 0) { armScan(due); return; }
      lastScanAt = now;
      try { scanScreen(); } catch (_) {}
      if (!covered() && (leftover.isNotEmpty || waitingErrors.isNotEmpty)) armScan(scanEvery);
    });
  }
  b.addPersistentFrameCallback((_) => armScan(300));
  armScan(1500);
  var lastReportedError;
  String clipped(String s, int n) => s.length > n ? s.substring(0, n) : s;
  void reportFlutterError(FlutterErrorDetails d) {
    if (d.silent || identical(lastReportedError, d)) return;
    lastReportedError = d;
    var summary = '';
    try { summary = d.summary.toString(); } catch (_) { summary = d.exceptionAsString().split('\n').first; }
    var text = '';
    try { text = clipped(TextTreeRenderer(wrapWidthProperties: FlutterError.wrapWidth, maxDescendentsTruncatableNode: 5).render(d.toDiagnosticsNode(style: DiagnosticsTreeStyle.error)).trimRight(), 6000); } catch (_) {}
    var stack = '';
    try { stack = (d.stack ?? StackTrace.empty).toString().split('\n').take(40).join('\n'); } catch (_) {}
    b.postEvent('glint.error', {'source': 'flutter', 'summary': clipped(summary, 400), 'library': d.library ?? '', 'silent': d.silent, 'text': text, 'stack': stack});
  }
  void reportUncaughtError(Object error, StackTrace stack, bool handled) {
    b.postEvent('glint.error', {'source': 'uncaught', 'summary': clipped(error.toString().split('\n').first, 400), 'type': error.runtimeType.toString(), 'stack': stack.toString().split('\n').take(40).join('\n'), 'handled': handled});
  }
  final previousFlutterOnError = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails d) {
    try {
      previousFlutterOnError?.call(d);
    } finally {
      try { reportFlutterError(d); } catch (_) {}
    }
  };
  final dispatcher = b.platformDispatcher;
  final previousPlatformOnError = dispatcher.onError;
  dispatcher.onError = (Object error, StackTrace stack) {
    var handled = false;
    try {
      handled = previousPlatformOnError?.call(error, stack) ?? false;
      return handled;
    } finally {
      try { reportUncaughtError(error, stack, handled); } catch (_) {}
    }
  };
  return 'installed ' + DateTime.now().millisecondsSinceEpoch.toString();
})()
''';
