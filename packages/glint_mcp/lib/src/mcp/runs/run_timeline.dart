import '../../../observability.dart' show redactSecrets;
import 'clip_plan.dart';

/// What a timeline line is: a change to the app, a wait, a read, an app error, or time that was not recorded.
enum RunEventKind { action, wait, call, error, gap, screenText }

/// One thing that happened during a flow; never holds typed text or reply summaries.
class RunEvent {
  RunEvent({
    required this.at,
    required this.kind,
    this.ms = 0,
    this.tool,
    this.target,
    this.errorKind,
    this.text,
  });

  factory RunEvent.fromJson(Map<String, Object?> j) => RunEvent(
        at: DateTime.fromMillisecondsSinceEpoch((j['t'] as num).toInt()),
        kind: RunEventKind.values.byName(j['kind'] as String),
        ms: (j['ms'] as num?)?.toInt() ?? 0,
        tool: j['tool'] as String?,
        target: j['target'] as String?,
        errorKind: j['errorKind'] as String?,
        text: j['text'] as String?,
      );

  final DateTime at;
  final RunEventKind kind;
  final int ms;
  final String? tool;
  final String? target;
  final String? errorKind;

  /// An app error's redacted line, or why time is missing.
  final String? text;

  /// The stretch of wall time the video must keep for this event; a wait keeps only its end, where the awaited thing shows.
  (DateTime, DateTime)? get keptSpan {
    final end = at.add(Duration(milliseconds: ms));
    return switch (kind) {
      RunEventKind.action => (at, end),
      RunEventKind.wait => (end, end),
      RunEventKind.error || RunEventKind.screenText => (at, at),
      RunEventKind.call || RunEventKind.gap => null,
    };
  }

  Map<String, Object?> toJson() => {
        't': at.millisecondsSinceEpoch,
        'kind': kind.name,
        if (ms > 0) 'ms': ms,
        if (tool != null) 'tool': tool,
        if (target != null) 'target': target,
        if (errorKind != null) 'errorKind': errorKind,
        if (text != null) 'text': text,
      };
}

const _pointerTools = {'tap', 'long_press', 'drag', 'swipe'};

/// Tools whose `text` names what is on screen; anywhere else it is something the agent wrote.
const _selectorTools = {..._pointerTools, 'scroll', 'scroll_to_find', 'wait_for', 'resolve', 'pinch'};

/// What a call wrote into the app, kept in memory only so it can be masked out of error lines.
String? typedText(String tool, Map<String, Object?>? args) {
  final text = args?['text'];
  if (text is! String || text.length < 3 || _selectorTools.contains(tool)) return null;
  return text;
}

/// [line] without any of the [typed] strings, longest first.
String maskTyped(String line, Set<String> typed) {
  var out = line;
  for (final text in typed.toList()..sort((a, b) => b.length.compareTo(a.length))) {
    out = out.replaceAll(text, '<typed>');
  }
  return out;
}

/// The target of a call for the timeline: what was acted on, and only the length of anything typed.
String? runTarget(String tool, Map<String, Object?>? args) {
  if (args == null) return null;
  String? string(String key) {
    final v = args[key];
    return v is String && v.isNotEmpty ? v : null;
  }

  final id = string('glintId') ?? string('targetGlintId') ?? string('focus');
  final target = id == null ? null : 'glintId:$id';
  if (tool == 'type') {
    final typed = args['text'];
    return [
      if (target != null) target,
      if (typed is String) 'text(${typed.length} chars)',
    ].join(' · ');
  }
  final list = args.values.whereType<List<Object?>>().firstOrNull;
  if (list != null && _pointerTools.contains(tool)) return 'sequence of ${list.length}';
  if (target != null) return target;
  final text = string('text');
  if (text != null) {
    if (!_selectorTools.contains(tool)) return 'text(${text.length} chars)';
    final clean = redactSecrets(text).replaceAll('\n', ' ');
    return 'text:"${clean.length > 40 ? '${clean.substring(0, 39)}…' : clean}"';
  }
  final x = args['x'], y = args['y'];
  if (x is num && y is num) return '${x.round()},${y.round()}';
  if (tool == 'hot_reload') return args['restart'] == true ? 'restart' : null;
  final key = string('key');
  if (key != null) return key.length > 1 ? key : 'one key';
  return string('direction') ?? string('button') ?? string('op');
}

/// The short markdown page next to a clip: its steps, errors and cuts with their times in the video.
String runMarkdown({
  required String title,
  required String video,
  required List<RunSegment> segments,
  required List<RunEvent> events,
  ClipResult? clip,
  String? incomplete,
  String? failed,
}) {
  String stamp(DateTime time) {
    final at = clip?.clipTime(time, segments);
    if (at != null) return _clock(at);
    final origin = segments.isEmpty ? time : segments.first.from;
    return 'not in video (+${_clock(time.difference(origin).inMilliseconds / 1000)})';
  }

  final recorded = segments.fold<double>(0, (n, s) => n + s.seconds);
  final steps = [
    for (final e in events)
      if (e.kind == RunEventKind.action || e.kind == RunEventKind.wait)
        '- ${stamp(e.at.add(Duration(milliseconds: e.kind == RunEventKind.wait ? e.ms : 0)))} '
            '${e.tool}${e.target == null || e.target!.isEmpty ? '' : ' ${e.target}'}'
            '${e.errorKind == null ? '' : ' · FAILED ${e.errorKind}'}',
  ];
  final errors = [
    for (final e in events)
      if (e.kind == RunEventKind.error) '- ${stamp(e.at)} ${e.text}',
  ];
  final screenTexts = [
    for (final e in events)
      if (e.kind == RunEventKind.screenText) '- ${stamp(e.at)} ${e.text}',
  ];
  final gaps = [
    for (final e in events)
      if (e.kind == RunEventKind.gap) '- ${e.text}',
  ];
  return [
    '# $title',
    '',
    clip == null
        ? '${recorded.toStringAsFixed(0)} s recorded, no clip'
        : '$video · ${_clock(clip.seconds)} from ${recorded.toStringAsFixed(0)} s recorded',
    if (incomplete != null) 'INCOMPLETE: $incomplete',
    if (failed != null) 'RENDER FAILED: $failed. Raw video: ${segments.map((s) => s.path).join(', ')}',
    '',
    '## Steps',
    ...steps.isEmpty ? ['none'] : steps,
    '',
    '## Errors',
    ...errors.isEmpty ? ['none'] : errors,
    if (screenTexts.isNotEmpty) ...['', '## Error text on screen', ...screenTexts],
    if (clip != null && clip.cuts.isNotEmpty) ...[
      '',
      '## Cuts',
      for (final c in clip.cuts)
        '- ${_clock(c.at)} ${c.seconds.round()} s cut${c.changed ? ', the screen changed in between' : ''}',
    ],
    if (gaps.isNotEmpty) ...['', '## Not recorded', ...gaps],
    '',
  ].join('\n');
}

String _clock(double seconds) {
  final minutes = seconds ~/ 60;
  return '$minutes:${(seconds - minutes * 60).toStringAsFixed(1).padLeft(4, '0')}';
}
