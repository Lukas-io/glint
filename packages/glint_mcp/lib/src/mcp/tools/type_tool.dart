import 'dart:math' show max;

import 'package:dart_mcp/server.dart';

import '../../../interaction.dart';
import '../../../perception.dart' show Scene;
import '../armed.dart';
import '../coordinate.dart' show withCoordinateChange;
import '../envelope.dart';
import '../focus_through_parent.dart';
import '../post_action.dart';
import '../session.dart';
import '../tool.dart';
import '../tool_args.dart';
import '../../observability/flutter_error_feed.dart';

class TypeTool extends GlintTool {
  const TypeTool();

  @override
  bool changesDevice(Map<String, Object?> args) => true;

  @override
  Tool get definition => Tool(
        name: 'type',
        description:
            'Type printable ASCII into the focused field. focus: <glintId> (a `>` node) taps it first; clear: true empties it first. errorKind: unresolvedTarget (focus id not found), targetNeverReady (focus field never hittable). Device mode: types into whatever has OS focus, with no change signal.',
        inputSchema: ObjectSchema(
          properties: {
            'text': Schema.string(description: 'Printable-ASCII text to type.'),
            'keyDelayMs': Schema.int(
              description: 'Gap between keys, 0-1000 ms. Default 18. Raise it '
                  '(e.g. 80) when a formatted field (phone, card, amount) '
                  'drops characters.',
            ),
            'clear': Schema.bool(
              description: 'Empty the focused field before typing (select-all + '
                  'backspace, then a per-char backspace fallback). Default false.',
            ),
            'focus': Schema.string(
              description: 'Optional glintId of an input to tap before typing.',
            ),
            'awaitReady': Schema.bool(
              description: 'With focus: wait until that field is hittable. Default false.',
            ),
            'readyTimeoutMs': Schema.int(
              description: 'Ceiling for awaitReady. Default 5000.',
            ),
            'returnScene': Schema.bool(
              description: 'Settle, then report changed and changeCategory. Default true.',
            ),
            'detail': Schema.bool(
              description: 'Include geometry (painted, hittable, logicalCenter). Default false.',
            ),
            'fetchScene': Schema.bool(
              description: 'Also return the new scene text as postScene. Default false.',
            ),
          },
          required: ['text'],
        ),
      );

  @override
  Duration callCeiling(GlintSession session, Map<String, Object?> args) {
    final length = (args['text'] as String?)?.runes.length ?? 0;
    return GlintTool.actionCeiling(session, args, extraMs: length * (40 + (argInt(args, 'keyDelayMs') ?? 0)));
  }

  @override
  Future<StructuredResponse> handle(GlintSession session, CallToolRequest request) async {
    final args = request.arguments ?? const {};
    final text = args['text']! as String;
    rememberTyped(text);
    final focus = args['focus'] as String?;
    final clear = argBool(args, 'clear') ?? false;
    final keyDelayMs = argInt(args, 'keyDelayMs');
    if (keyDelayMs != null && (keyDelayMs < 0 || keyDelayMs > 1000)) {
      return StructuredResponse.error(
        summary: 'keyDelayMs must be between 0 and 1000',
        errorKind: GlintErrorKind.invalidArgument,
        nextSteps: const ['try keyDelayMs:80 for a field that drops characters'],
      );
    }
    final t = readTargetedArgs(args, session.config);
    if (session.isDeviceMode) {
      return _typeInDeviceMode(session, text, focus, clear, keyDelayMs);
    }

    if (focus == null && session.sceneMode == SceneMode.native && session.active?.nativeReader != null) {
      await session.active?.refreshSceneMode();
      if (session.sceneMode == SceneMode.native) {
        final verdict = await _coveredTypeVerdict(session);
        if (verdict.refusal != null) return verdict.refusal!;
        if (verdict.typeNow) {
          return _typeWhileCovered(session, text, clear, keyDelayMs, t.returnScene, t.fetchScene);
        }
      }
    }

    final warnings = <String>[];
    ArmingReady? focusArming;
    String? focusedThrough;

    if (focus != null) {
      final arming = await maybeAwaitReady(
        session: session,
        glintId: focus,
        awaitReady: t.awaitReady,
        ceilingMs: t.readyTimeoutMs,
        toolLabel: 'type:focus',
      );
      if (arming is ArmingFailed) return arming.envelope;
      if (arming is ArmingReady) focusArming = arming;
    }

    final action = await openActionScene(session, snapshot: t.returnScene);
    final scene = action.scene;
    final pre = action.pre;
    try {
      if (focus != null) {
        var focusResult = await session.interactor.run(
          scene,
          Tap(SymbolicTarget(focus)),
        );
        final parent = visibleParentOf(focusResult);
        if (parent != null) {
          focusResult = await focusThroughParent(session, scene, focus, parent);
          if (focusResult.ok) focusedThrough = focusResult.summary;
        }
        if (!focusResult.ok) {
          return StructuredResponse.error(
            summary: 'failed to focus $focus before typing',
            errorKind: focusResult.errorKind ?? GlintErrorKind.internal,
            detail: focusResult.error,
            nextSteps: focusResult.nextSteps,
          );
        }
        warnings.addAll(focusResult.warnings);
        if (focusedThrough == null && !await awaitReadyToType(session)) {
          warnings.add('$focus did not report focus within 2s after the tap; '
              'typed anyway');
        }
        // Android rebinds the keyboard to a newly focused field after the inset is already steady; keys sent in that gap are lost.
        if (session.device.platform == DevicePlatform.android) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      }

      _ClearOutcome? cleared;
      if (clear) {
        cleared = await _clearField(session, scene);
        warnings.addAll(cleared.warnings);
      }

      final before = await _fieldInfo(session);
      var result = await session.interactor.run(scene, TypeText(text, keyDelayMs: keyDelayMs));
      var retyped = false;
      if (result.ok) {
        final first = await _check(session, before, text);
        if (first.problem != null && first.retryable) {
          await _clearField(session, scene);
          result =
              await session.interactor.run(scene, TypeText(text, keyDelayMs: max(keyDelayMs ?? 0, _retypeDelayMs)));
          retyped = true;
          final second = await _check(session, before, text);
          warnings.add(second.problem == null
              ? '${first.problem} on the first attempt; cleared it and retyped once at '
                  '${_retypeDelayMs}ms a key, and the field now holds exactly what was typed'
              : second.got == first.got
                  ? 'the field rewrites what is typed (it held ${first.got} chars both times, '
                      'for ${text.length} typed): the app formats this field, nothing was lost'
                  : '${second.problem} even after a slower retype; read the field and retype '
                      'the missing part, or ask the user to check the device');
        } else if (first.problem != null) {
          warnings.add('${first.problem}. Retype with clear:true and keyDelayMs:$_retypeDelayMs');
        }
      }
      var response = StructuredResponse.fromActionResult(result, detail: t.detail).addWarnings(warnings);
      if (retyped) response = response.mergeData(const {'retyped': true});
      if (cleared != null) {
        response = response.mergeData(cleared.data);
        if (cleared.summaryPrefix != null) {
          response = response.copyWith(summary: '${cleared.summaryPrefix}${response.summary}');
        }
      }
      if (focusArming != null) response = withArmedMetadata(response, focusArming);
      if (focusedThrough != null) response = response.copyWith(summary: '$focusedThrough, ${response.summary}');

      if (t.returnScene && !response.isError) {
        final post = await readPostActionState(session, pre, includeSceneText: t.fetchScene);
        if (post != null) {
          // A successful type always changes the field's value → contentChanged.
          // 'nothing' with no `focus` means the text landed nowhere — call it
          // out instead of reporting a silent success.
          final wentNowhere = post.changeCategory == 'nothing' && focus == null;
          response = response.mergeData(post.toData()).addWarnings([
            if (wentNowhere)
              'no field changed — is an input focused? pass '
                  'focus:<glintId> to tap one first',
          ]);
        }
      }
      return response;
    } finally {
      await action.dispose();
    }
  }

  static const _retypeDelayMs = 40;

  Future<({String text, bool formatted})?> _fieldInfo(GlintSession session) async {
    try {
      return await session.focusedFieldInfo();
    } on Object {
      return null;
    }
  }

  /// Whether the focused field holds what was typed. A field without its own formatters must be [before] with [typed] inserted at one place; one with formatters only has to keep the typed letters and digits. Lengths only, so no password leaves the app.
  Future<({String? problem, bool retryable, int got})> _check(
      GlintSession session, ({String text, bool formatted})? before, String typed) async {
    final after = await _fieldInfo(session);
    if (before == null || after == null) return (problem: null, retryable: false, got: 0);
    final got = after.text.length;
    final exact = !before.formatted && !after.formatted && !typed.contains(RegExp('[\n\t]'));
    if (!exact) {
      String core(String v) => v.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (core(after.text).contains(core(typed))) return (problem: null, retryable: false, got: got);
      return (
        problem:
            'the field does not hold what was typed (${typed.length} chars typed, the field has $got): keys were dropped',
        retryable: false,
        got: got,
      );
    }
    if (holdsTyped(before.text, after.text, typed)) return (problem: null, retryable: false, got: got);
    final want = before.text.length + typed.length;
    final why = got > want
        ? 'keys repeated (a key held too long repeats, and iOS turns a repeated space into ". ")'
        : got < want
            ? 'keys were dropped'
            : 'different characters landed';
    return (
      problem: 'the field holds $got chars where $want were expected: $why',
      retryable: before.text.isEmpty,
      got: got,
    );
  }

  /// Device mode has no widget tree: focus cannot be resolved and there is no change signal, but the keys still land wherever the OS has focused. clear does a blind select-all + backspace first.
  Future<StructuredResponse> _typeInDeviceMode(
      GlintSession session, String text, String? focus, bool clear, int? keyDelayMs) async {
    if (focus != null) {
      return StructuredResponse.error(
        summary: 'focus:$focus needs a Flutter app; this session is in device mode',
        errorKind: GlintErrorKind.invalidArgument,
        detail: 'device mode has no widget tree to resolve a glintId against',
        nextSteps: const [
          'tap x,y on the field first (screenshot pixels), then type without focus',
        ],
      );
    }
    final failed = await _sendKeys(session, text, clear, keyDelayMs, 'in device mode');
    if (failed != null) return failed;
    return StructuredResponse(
      summary: '${clear ? "cleared blind, " : ""}typed ${text.length} chars '
          '(device mode: no change signal)',
      data: {'ok': true, 'mode': 'device', 'chars': text.length},
      nextSteps: const ['device op:screenshot to confirm the text landed'],
    );
  }

  /// Whether keys may go to the surface in front: only an app that is `inactive` behind a native surface with a keyboard or focused field showing; a paused, hidden or silent app is refused as not resumed, and a surface with no field is refused.
  Future<({bool typeNow, StructuredResponse? refusal})> _coveredTypeVerdict(GlintSession session) async {
    final app = session.active;
    String? lifecycle;
    try {
      lifecycle = await session.lifecycleState().timeout(AppSession.lifecycleProbeTimeout);
    } on Object {
      lifecycle = null;
    }
    if (app == null || lifecycle == 'resumed') return (typeNow: false, refusal: null);
    final surface = app.nativeSurfaceName ?? 'a native surface';
    if (lifecycle != 'inactive') {
      return (
        typeNow: false,
        refusal: StructuredResponse.error(
          summary: lifecycle == null
              ? 'not typed: the app does not answer with $surface in front, so it is suspended'
              : 'not typed: the app is "$lifecycle", not resumed, with $surface in front',
          errorKind: GlintErrorKind.appNotResumed,
          nextSteps: const [
            'call get_scene to read what is in front, then tap its buttons by text or glintId',
            'or `hardware_button home` and reopen the app',
          ],
        ),
      );
    }
    var inputShowing = false;
    try {
      final ui = await session.uiState().timeout(AppSession.lifecycleProbeTimeout);
      inputShowing =
          ui.keyboardBottomPx > 0 || await session.focusedFieldText().timeout(AppSession.lifecycleProbeTimeout) != null;
    } on Object {
      inputShowing = false;
    }
    if (inputShowing) return (typeNow: true, refusal: null);
    return (
      typeNow: false,
      refusal: StructuredResponse.error(
        summary: 'not typed: $surface covers the app and no keyboard or text field is showing',
        errorKind: GlintErrorKind.appNotResumed,
        detail: 'the app is inactive behind a native surface, and typed keys would land on nothing',
        nextSteps: const [
          'get_scene reads the surface in front; tap its field first, then type again',
          'or answer the surface by tapping one of its choices',
        ],
      ),
    );
  }

  /// A native surface covers the app, so its widget tree is not read: the keys go to the device and the change is read from the surface.
  Future<StructuredResponse> _typeWhileCovered(
          GlintSession session, String text, bool clear, int? keyDelayMs, bool returnScene, bool fetchScene) =>
      withCoordinateChange(session, () async {
        final failed = await _sendKeys(session, text, clear, keyDelayMs, 'while a surface covers the app');
        if (failed != null) {
          return failed.copyWith(nextSteps: [
            ...failed.nextSteps,
            'get_scene reads the surface in front; tap its field first, then type again',
          ]);
        }
        final input = session.backend.takeInput();
        return StructuredResponse(
          summary: 'typed ${text.length} chars into the surface in front of the app'
              '${input == null ? '' : ' · ${input.label}'}',
          data: {'ok': true, 'chars': text.length, if (input != null) 'input': input.toJson()},
        );
      }, returnScene: returnScene, fetchScene: fetchScene);

  /// Sends [text] (after a blind clear when asked) through the backend; the failure reply, or null when delivered. [where] completes "typing failed ...".
  Future<StructuredResponse?> _sendKeys(
      GlintSession session, String text, bool clear, int? keyDelayMs, String where) async {
    try {
      if (clear) {
        await session.backend.selectAll();
        await session.backend.pressKey(KeyName.backspace);
      }
      await session.backend.typeText(text, keyDelayMs: keyDelayMs);
      return null;
    } on IosToolchainBlocked catch (e) {
      return StructuredResponse.toolchainBlocked(e);
    } on BackendFailure catch (e) {
      return StructuredResponse.backendError('typing failed $where', e);
    } on UnsupportedBackendAction catch (e) {
      return StructuredResponse.error(
        summary: '${session.backend.label}: typing not supported',
        errorKind: GlintErrorKind.unsupportedBackendAction,
        detail: e.detail,
      );
    } on Object catch (e) {
      return StructuredResponse.error(
        summary: 'typing failed $where',
        errorKind: GlintErrorKind.backendToolError,
        detail: withoutTyped('$e', text),
      );
    }
  }

  /// Empties the focused field: select-all + backspace, then per-char backspace and forward delete when text remains. Reads the field before and after in flutter mode; device mode clears blind.
  Future<_ClearOutcome> _clearField(GlintSession session, Scene scene) async {
    if (session.isDeviceMode) {
      try {
        await session.backend.selectAll();
        await session.backend.pressKey(KeyName.backspace);
      } on Object catch (e) {
        return _ClearOutcome(
          warnings: ['clear failed in device mode: $e'],
          data: const {'clearBlind': true},
        );
      }
      return _ClearOutcome(
        summaryPrefix: 'cleared blind (device mode), ',
        data: const {'clearBlind': true},
      );
    }
    final before = await session.focusedFieldText();
    await session.interactor.run(scene, const ClearField());
    var after = await session.focusedFieldText();
    if (after != null && after.isNotEmpty) {
      await session.interactor.run(scene, PressKey(KeyName.backspace, count: after.length));
      after = await session.focusedFieldText();
    }
    // Backspace stops at the cursor, which a tap leaves mid-text; forward delete takes the rest.
    if (after != null && after.isNotEmpty) {
      await session.interactor.run(scene, PressKey(KeyName.delete, count: after.length));
      after = await session.focusedFieldText();
    }
    final removed = before?.length ?? 0;
    final remaining = after?.length ?? 0;
    return _ClearOutcome(
      summaryPrefix: before == null ? null : 'cleared $removed chars, ',
      warnings: [
        if (before == null) 'no focused text field found to clear; cleared blind',
        if (remaining > 0) 'field still holds $remaining chars after clear',
      ],
      data: {
        if (before != null) 'cleared': removed,
        'remaining': remaining,
      },
    );
  }
}

/// Whether [after] is [before] with [typed] inserted at one place, once iOS smart quotes and dashes are undone.
bool holdsTyped(String before, String after, String typed) {
  String plain(String v) => v
      .replaceAll(RegExp('[\u2018\u2019]'), "'")
      .replaceAll(RegExp('[\u201C\u201D]'), '"')
      .replaceAll('\u2014', '--')
      .replaceAll('\u2013', '-');
  final b = plain(before), a = plain(after), t = plain(typed);
  if (a.length != b.length + t.length) return false;
  for (var i = 0; i <= b.length; i++) {
    if (a.substring(0, i) == b.substring(0, i) &&
        a.substring(i, i + t.length) == t &&
        a.substring(i + t.length) == b.substring(i)) {
      return true;
    }
  }
  return false;
}

/// What `type clear:true` did: an optional summary prefix, warnings, and data fields to merge.
class _ClearOutcome {
  _ClearOutcome({this.summaryPrefix, this.warnings = const [], this.data = const {}});
  final String? summaryPrefix;
  final List<String> warnings;
  final Map<String, Object?> data;
}
