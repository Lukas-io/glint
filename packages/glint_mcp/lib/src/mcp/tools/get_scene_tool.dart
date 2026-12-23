import 'package:dart_mcp/server.dart';

import '../../../interaction.dart';
import '../../../observability.dart';
import '../../../perception.dart';
import '../../../semantic.dart';
import '../envelope.dart';
import '../error_report.dart';
import '../session.dart';
import '../tool.dart';
import '../tool_args.dart';

/// `get_scene` — the semantic scene for the current screen. Text by
/// default, JSON on request.
class GetSceneTool extends GlintTool {
  const GetSceneTool();

  @override
  bool changesDevice(Map<String, Object?> args) => false;

  @override
  Tool get definition => Tool(
        name: 'get_scene',
        description:
            'Read the screen as a compact scene, one node per line: `<marker> <role> <glintId> [label]`. Markers: `*` tappable, `>` typeable, `<>` scrollable, `-` static. Pass the glintId to tap/type/scroll. An open dialog comes first under `--- dialog ---`, the blocked screen after it. Long lists fold to the first row plus a digest naming the rest by label and #id. glintId: only that node\'s subtree; depth caps the levels below it. structuredContent: hasOverlay, overlayKind, keyboardVisible, route.name, state (loaded/loading/error, or device/native). Warnings name each app error since the last read (summary and file:line; format:json adds data.renderErrors) and an emptyViewport when a scrollable holds built children but painted none, which tells a crashed screen from an empty one.',
        inputSchema: ObjectSchema(
          properties: {
            'format': Schema.string(
              description: 'text (default). Leave unset.',
            ),
            'glintId': Schema.string(
              description: 'Only this node and its descendants. Use to drill into one '
                  'container or list instead of re-reading the whole screen.',
            ),
            'depth': Schema.int(
              description: 'With glintId: levels below it to include (0 = the node '
                  'only). Default: all, up to the renderer\'s cap.',
            ),
          },
        ),
      );

  @override
  Future<StructuredResponse> handle(GlintSession session, CallToolRequest request) async {
    final args = request.arguments ?? const {};
    final format = (args['format'] as String?) ?? 'text';
    final glintId = args['glintId'] as String?;
    final depth = argInt(args, 'depth');

    // Validate format up front — before the scene read + VM-eval enrichers,
    // so a bad arg fails cheaply instead of after the round-trips.
    if (format != 'text' && format != 'json') {
      return StructuredResponse.error(
        summary: 'unknown scene format: $format',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['use one of: text, json'],
      );
    }

    if (session.isDeviceMode) return _handleDeviceMode(session);

    if (session.sceneMode == SceneMode.native ||
        session.nativeReader is AndroidNativeReader ||
        session.nativeReader is RunnerNativeReader ||
        session.nativeReader is OcrNativeReader) {
      await session.active?.refreshSceneMode();
    }
    if (session.sceneMode == SceneMode.native) {
      return _handleNativeMode(session, format);
    }

    return _readFlutterScene(session, format, glintId: glintId, depth: depth);
  }

  Future<StructuredResponse> _readFlutterScene(
    GlintSession session,
    String format, {
    String? glintId,
    int? depth,
  }) async {
    return session.withScene((semantic) async {
      SemanticNode? subtree;
      if (glintId != null) {
        subtree = semantic.findByGlintId(glintId) ??
            semantic.overlayLayers
                .expand((l) => l.nodes)
                .expand((n) => n.walk())
                .cast<SemanticNode?>()
                .firstWhere((n) => n!.glintId == glintId, orElse: () => null);
        if (subtree == null) {
          final ids = [
            for (final n in semantic.root.walk())
              if (n.glintId != null) n.glintId!,
          ];
          final hint = didYouMean(suggestIds(ids, glintId));
          return StructuredResponse.error(
            summary: 'no node with glintId "$glintId" on this screen',
            errorKind: GlintErrorKind.unresolvedTarget,
            nextSteps: [
              if (hint != null) hint,
              'call get_scene without glintId to read the current ids',
            ],
          );
        }
      }

      if (subtree == null && session.active != null) session.explore.noteScene(session.active!, semantic);

      final budget = session.config.sceneLineBudget;
      final trailerBits = <String>[];
      final dataBits = <String, Object?>{};
      final warnings = <String>[
        if (semantic.sourceScene.root.walk().any((n) => _cameraWidgets.contains(n.baseLabel)) &&
            await _cameraStarved(session))
          emulatorCameraStarvedWarning,
        if (session.active?.nativeRunnerNote case final note?) note,
      ];
      if (semantic.sourceScene.degenerate) {
        warnings.add(
          'the inspector returned no widgets created by this project, so the '
          'scene is only framework scaffolding. Usual causes: the app is not a '
          'debug build (widget creation tracking is off), or its source path is '
          'one the pub-root heuristic misreads. Try a debug run; if it persists, '
          'report_issue with the app path.',
        );
      }
      final app = session.active;
      final errorsFrom = app?.news.cursor ?? 0;
      final renderErrors = [
        for (final e in app?.news.untold() ?? const <FlutterErrorEntry>[])
          if (e.kind != AlertKind.screen) e,
      ];
      final checkViewports = subtree == null && (renderErrors.isNotEmpty || (app?.recheckViewports ?? false));
      final blankScrollables = checkViewports ? await emptyViewportCount(session.runtime) ?? 0 : 0;
      warnings.addAll([
        for (final e in renderErrors) errorWarning(e, errorsFrom),
        if (blankScrollables > 0) emptyViewportWarning(blankScrollables),
      ]);
      if (renderErrors.isNotEmpty) {
        dataBits['renderErrors'] = [for (final e in renderErrors) e.toJson(since: errorsFrom)];
      }
      if (blankScrollables > 0) dataBits['emptyViewports'] = blankScrollables;
      final String rendered;
      if (subtree != null) {
        rendered = format == 'json'
            ? const JsonSceneRenderer().encode(const JsonSceneRenderer().nodeMap(subtree, fold: false, maxDepth: depth))
            : const PlainTextSceneRenderer().renderSubtree(subtree, maxDepth: depth);
      } else if (format == 'json') {
        const jr = JsonSceneRenderer();
        var map = jr.toMap(semantic);
        var text = jr.encode(map);
        var lines = text.split('\n').length;
        final original = lines;
        var used = PlainTextSceneRenderer.defaultMaxDepth;
        while (lines > budget && used > 2) {
          used--;
          map = jr.toMap(semantic, maxDepth: used);
          text = jr.encode(map);
          lines = text.split('\n').length;
        }
        if (used < PlainTextSceneRenderer.defaultMaxDepth) {
          dataBits['abridged'] = {'depth': used, 'fromLines': original, 'toLines': lines};
        }
        rendered = text;
      } else {
        const tr = PlainTextSceneRenderer();
        var r = tr.renderDetailed(semantic);
        final original = r.lineCount;
        var used = PlainTextSceneRenderer.defaultMaxDepth;
        while (r.lineCount > budget && used > 2) {
          used--;
          r = tr.renderDetailed(semantic, maxDepth: used);
        }
        if (r.runs.isNotEmpty) {
          final wheres = {
            for (final run in r.runs)
              if ((run.parentId ?? run.listId) case final w?) w,
          }.take(3).map((w) => 'glintId:"$w"').join(' or ');
          trailerBits.add('folded: ${r.runs.length} run(s), ${r.foldedItems} rows'
              '${wheres.isEmpty ? "" : " · get_scene $wheres for all rows"}');
          dataBits['folded'] = [for (final run in r.runs) run.toJson()];
          warnings.addAll(await _eagerListFindings(session, semantic, r.runs));
        }
        if (used < PlainTextSceneRenderer.defaultMaxDepth) {
          trailerBits.add('abridged to depth $used ($original → ${r.lineCount} lines)'
              ' · get_scene glintId:<id> for any part');
          dataBits['abridged'] = {'depth': used, 'fromLines': original, 'toLines': r.lineCount};
        }
        rendered = r.text;
      }

      final state = const StateObserver().observe(semantic);
      final lifecycle = await session.lifecycleState();
      final ui = await session.uiState();
      final route = semantic.routeStack.isEmpty ? null : semantic.routeStack.first;
      final overlay = semantic.overlayLayers.isEmpty ? null : semantic.overlayLayers.first.kind;
      final nextSteps = [if (subtree == null && _needsPerson(semantic)) _handoffStep];
      final trailer = [
        'state: ${state.name}',
        if (lifecycle != null && lifecycle != 'resumed') 'lifecycle: $lifecycle',
        if (route != null) 'route: ${route.name}',
        if (overlay != null) 'overlay: $overlay',
        if (ui.focusedType != null) 'focused: ${ui.focusedType}',
        if (ui.keyboardBottomPx > 0) 'keyboard: visible',
        if (ui.orientation != null && ui.orientation != 'portrait') 'orientation: ${ui.orientation}',
        if (ui.brightness != null && ui.brightness != 'light') 'brightness: ${ui.brightness}',
        if (subtree != null) 'subtree: $glintId',
        ...trailerBits,
      ].join(' · ');

      final StructuredResponse reply;
      if (format == 'json') {
        reply = StructuredResponse(
          summary: rendered,
          warnings: warnings,
          nextSteps: nextSteps,
          data: {
            'format': format,
            'state': state.name,
            if (lifecycle != null && lifecycle != 'resumed') 'lifecycle': lifecycle,
            if (ui.focusedType != null) 'focusedType': ui.focusedType,
            if (ui.keyboardBottomPx > 0) 'keyboardVisible': true,
            if (ui.orientation != null && ui.orientation != 'portrait') 'orientation': ui.orientation,
            if (ui.brightness != null && ui.brightness != 'light') 'brightness': ui.brightness,
            if (route != null) 'route': route.toJson(),
            if (overlay != null) ...{'hasOverlay': true, 'overlayKind': overlay},
            if (subtree != null) 'subtree': glintId,
            ...dataBits,
          },
        );
      } else {
        reply = StructuredResponse(
          summary: '${rendered.trimRight()}\n$trailer',
          warnings: warnings,
          nextSteps: nextSteps,
          textOnly: true,
        );
      }
      if (app != null && !(CallProgress.current?.abandoned ?? false)) {
        app.news.markTold(renderErrors);
        app.recheckViewports = subtree != null && (app.recheckViewports || renderErrors.isNotEmpty);
      }
      return reply;
    });
  }

  static const _handoffStep =
      'if a person must enter this (PIN, password, 2FA), hand off with watch: register the next screen, then ask them';

  static final _singleDigit = RegExp(r'^[0-9]$');

  /// A password field, or a PIN pad: buttons labelled with every digit 0-9.
  static bool _needsPerson(SemanticScene semantic) {
    final digits = <String>{};
    for (final n in semantic.allNodes()) {
      if (n is SemanticInput && n.obscured) return true;
      final label = n is SemanticButton ? n.label?.trim() : null;
      if (label != null && _singleDigit.hasMatch(label)) digits.add(label);
    }
    return digits.length == 10;
  }

  static const _eagerListLabels = {
    'ListView',
    'SingleChildScrollView',
    'CustomScrollView',
  };

  /// A folded run of more than ten rows whose last row is laid out far below
  /// the viewport means the list builds everything up front. Reported once per
  /// screen, as advice for whoever owns the app.
  Future<List<String>> _eagerListFindings(GlintSession session, SemanticScene semantic, List<FoldedRun> runs) async {
    if (!session.config.devHints) return const [];
    final app = session.active;
    final signature = semantic.sourceScene.contentSignature();
    if (app == null || app.lastHintSignature == signature) return const [];
    final out = <String>[];
    for (final run in runs) {
      if (run.count <= 10 || run.listId == null || run.lastItemId == null) continue;
      final label = semantic.sourceFor(run.listId!)?.baseLabel;
      if (label == null || !_eagerListLabels.contains(label)) continue;
      try {
        final last = await session.resolver.resolve(semantic.sourceScene, run.lastItemId!);
        final vh = last.logicalViewSize.h;
        if (vh <= 0 || last.logicalCenter.y < vh * 2) continue;
        int? fit;
        if (run.firstItemId != null && run.count > 1) {
          final first = await session.resolver.resolve(semantic.sourceScene, run.firstItemId!);
          final pitch = (last.logicalCenter.y - first.logicalCenter.y) / (run.count - 1);
          if (pitch > 0) fit = (vh / pitch).floor();
        }
        out.add('list ${run.listId} has ${run.count} rows built'
            '${fit != null ? ", about $fit fit on screen" : ", far more than fit on screen"}'
            '; it is not lazy. If this is your app, consider ListView.builder');
      } on GeometryResolveError {
        continue;
      }
    }
    if (out.isNotEmpty) app.lastHintSignature = signature;
    return out;
  }

  /// Flutter widgets that show the camera's live preview.
  static const _cameraWidgets = {'CameraPreview', 'MobileScanner', 'ReaderWidget'};

  /// An Android emulator whose camera reports no frames lately; false on anything else.
  Future<bool> _cameraStarved(GlintSession session) async {
    final device = session.device;
    if (device is! AndroidDevice || !device.serial.startsWith('emulator-')) return false;
    return emulatorCameraStarved(device.adbPath, device.serial);
  }

  Future<String?> _safeLifecycle(GlintSession session) async {
    try {
      return await session.lifecycleState();
    } on Object {
      return null;
    }
  }

  /// Device mode has no Flutter tree: the runner's or a phone's text read of the screen when there is one, else a plain statement of what cannot be read.
  Future<StructuredResponse> _handleDeviceMode(GlintSession session) async {
    final reader = session.nativeReader;
    if (reader is! RunnerNativeReader && reader is! OcrNativeReader) {
      final simulator = session.device is IosSimulator;
      final note = session.active?.nativeRunnerNote;
      return StructuredResponse(
        summary: 'device mode: no Flutter widget tree.\n'
            '${simulator ? 'glint cannot read system alerts or native screens yet, so it cannot tap them by text.\n' : ''}'
            'Use `device op:screenshot` to see the screen, then tap / swipe '
            'with x,y in screenshot pixels.',
        warnings: [if (note != null) note],
        nextSteps: [
          if (simulator && note != null)
            'get_scene again once the XCTest runner is up; detach and attach again retries a failed start'
          else if (simulator)
            'config op:set key:iosNativeRunner value:true, then attach again, to read and tap system alerts and native screens by text',
          'device op:screenshot shows the screen; tap with x,y in screenshot pixels',
        ],
        data: {'mode': 'device', 'state': 'device', 'nativeRead': false},
      );
    }
    final scene = reader is RunnerNativeReader ? await reader.readFresh() : await reader!.readSnapshot();
    final surface = reader is RunnerNativeReader ? reader.lastSurfaceName : null;
    final problem = switch (reader) {
      RunnerNativeReader() => reader.lastReadProblem,
      OcrNativeReader() => reader.lastReadProblem,
      _ => null,
    };
    final ocr = reader is OcrNativeReader;
    final listed = scene.root.children.isNotEmpty;
    final wholeScreen = surface == null ||
        surface == 'the home screen' ||
        surface.startsWith('app "') ||
        surface.startsWith('native screen "');
    final read = listed && !wholeScreen ? classifySurface(scene, owner: surface) : null;
    final shown = listed ? NativeSceneReader.renderAsText(scene).trimRight() : null;
    if (shown != null) session.active?.cameraHint.see(shown.split('\n'));
    return StructuredResponse(
      summary: [
        '--- device mode: ${surface ?? (ocr && listed ? 'text read off the screen' : 'nothing readable')} ---',
        if (shown != null) shown,
      ].join('\n'),
      warnings: [if (problem != null) problem],
      nextSteps: [
        if (listed) 'tap an element above by its text or glintId (tap text:"OK"); x,y also works, in screenshot pixels',
        if (!listed) '`device op:screenshot inline:true` to see the screen, then tap with x,y in screenshot pixels',
        if (listed && ocr) 'these are the text lines read off the screen; a button is the line with its label',
        if (!listed && !ocr && problem != null) 'attach mode:"device" again to restart the runner',
      ],
      data: {
        'mode': 'device',
        'state': 'device',
        'nativeRead': true,
        'nativeScene': true,
        if (surface != null) 'nativeSurface': surface,
        if (read != null) 'surface': read.toJson(),
        'coordinates': 'screenshot pixels',
      },
    );
  }

  Future<StructuredResponse> _handleNativeMode(GlintSession session, String format) async {
    final nativeReader = session.nativeReader;
    if (nativeReader == null) {
      return StructuredResponse.error(
        summary: 'native scene mode is not available on this platform',
        errorKind: GlintErrorKind.unsupportedBackendAction,
      );
    }
    final app = session.active;
    final lifecycle = app?.lastLifecycle ?? await _safeLifecycle(session);
    final overlay = lifecycleIsOverlay(lifecycle);
    final locked = overlay ? null : await _lockState(session);
    final capture = await app?.captureNow('scene') ?? app?.captures.newest;
    final nativeScene = await nativeReader.readSnapshot();
    final isSentinel = nativeScene.root.glintId == '_native_surface';
    final dpr = session.device.devicePixelRatio;
    final surface = app?.nativeSurfaceName;
    final ocr = nativeReader is OcrNativeReader;
    final front = nativeReader is RunnerNativeReader ? nativeReader.lastFrontName : null;
    final simulatorBundle = session.device is IosSimulator ? app?.bundleId : null;
    final listed = (surface != null || front != null || ocr) && !isSentinel && nativeScene.root.children.isNotEmpty;
    final read = isSentinel ? null : classifySurface(nativeScene, owner: surface);
    if (read != null) app?.cameraHint.see([if (read.title != null) read.title!, ...read.texts]);
    final sent = capture == null || listed ? null : await session.modelImage(capture.path);
    final starved = (surface?.toLowerCase().contains('camera') ?? false) && await _cameraStarved(session);
    final readProblem = switch (nativeReader) {
      AndroidNativeReader() => nativeReader.lastReadProblem,
      OcrNativeReader() => nativeReader.lastReadProblem,
      _ => null,
    };
    return StructuredResponse(
      summary: [
        '--- native surface active ---',
        if (surface != null && nativeReader is AndroidNativeReader)
          '${surface.split('/').last.split('.').last} (${surface.split('/').first}) is in front of your app'
        else if (surface != null)
          '$surface is in front of your app'
        else if (front != null)
          '$front is in front of your app, which is in the background (lifecycle: ${lifecycle ?? "unknown"})'
        else if (locked == true)
          'the device is locked, so your app is suspended (lifecycle: ${lifecycle ?? "unknown"})'
        else
          '${describeLifecycle(lifecycle)} (lifecycle: ${lifecycle ?? "unknown"})',
        if (capture != null) 'screenshot: ${capture.path} (${capture.describe()})',
        if (sent != null) sent.coordinates,
        if (!isSentinel) NativeSceneReader.renderAsText(nativeScene),
      ].join('\n'),
      warnings: [
        if (capture != null && capture.trigger != 'scene')
          'fresh screenshot failed; this one is ${capture.describe()}, so the screen may have changed',
        if (readProblem != null) readProblem,
        if (app?.nativeRunnerNote case final note?) note,
        if (starved) emulatorCameraStarvedWarning,
      ],
      nextSteps: [
        if ((surface != null || front != null || ocr) && !isSentinel)
          'tap an element above by its text or glintId (tap text:"Allow"); x,y also works, in logical points',
        if (ocr && !isSentinel) 'these are the text lines read off the screen; a button is the line with its label',
        if (surface != null && nativeReader is AndroidNativeReader) 'hardware_button back closes it without choosing',
        if (surface != null && nativeReader is RunnerNativeReader)
          'to close it without choosing, tap its Cancel or Close element, or tap outside a menu',
        if (sent != null) 'the screenshot is attached: look at it to see what is on top',
        if (capture == null && !listed) '`device op:screenshot inline:true` to see what is on top',
        if (overlay && surface == null)
          'tap its button with tap x,y in logical points (see the image line above for the scale)',
        if (overlay && surface == null) 'or wait: some sheets dismiss on their own, then get_scene again',
        if (locked == true) 'hardware_button unlock, then get_scene',
        if (!overlay && locked != true && surface == null)
          '`hardware_button home` then reopen the app, or `device op:openurl` its deep link',
        if (!overlay && locked != true && surface == null)
          simulatorBundle != null
              ? 'attach device:"${app!.id}" launch:"$simulatorBundle" brings the app back to the front, or relaunches it if it was killed'
              : 'a relaunch via attach device:"${app?.id ?? ""}" brings it back if it was killed',
      ],
      data: {
        'format': format,
        'state': 'native',
        'nativeScene': true,
        'sceneMode': 'native',
        if (read != null) 'surface': read.toJson(),
        if (lifecycle != null) 'lifecycle': lifecycle,
        'overlay': overlay,
        if (surface != null) 'nativeSurface': surface,
        if (locked != null) 'locked': locked,
        if (capture != null) 'screenshot': capture.toJson(),
        if (sent != null) 'coordinates': sent.coordinates,
        'devicePixelRatio': dpr,
      },
      imagePaths: [if (sent != null) sent.image.path],
    );
  }

  Future<bool?> _lockState(GlintSession session) async {
    try {
      return await session.backend.lockState();
    } on Object {
      return null;
    }
  }
}
