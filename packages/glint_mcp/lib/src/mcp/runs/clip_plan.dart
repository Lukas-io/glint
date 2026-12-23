import 'dart:math' as math;

import 'run_timeline.dart';

/// Seconds of video kept before an action starts and after it ends.
const clipLead = 0.3;
const clipTail = 0.8;

/// Ranges closer than this merge, since cutting under a second saves nothing.
const _mergeGap = 1.0;

/// How much of a flow with nothing to keep is still shown.
const _emptyClip = 1.5;

/// One raw recording of a flow; [to] is null while it is still being written.
class RunSegment {
  RunSegment(this.path, this.from, {this.to, this.note});

  factory RunSegment.fromJson(Map<String, Object?> j) => RunSegment(
        j['path'] as String,
        _time(j['from'])!,
        to: _time(j['to']),
        note: j['note'] as String?,
      );

  final String path;
  final DateTime from;
  DateTime? to;

  /// Why time is missing before this segment.
  final String? note;

  double get seconds => to == null ? 0 : math.max(0, _secondsBetween(from, to!));

  Map<String, Object?> toJson() => {
        'path': path,
        'from': from.millisecondsSinceEpoch,
        if (to != null) 'to': to!.millisecondsSinceEpoch,
        if (note != null) 'note': note,
      };
}

/// A touch glint sent: when the finger went down and its path as [x, y, ms] in device pixels.
typedef RunTouch = ({DateTime at, List<List<num>> points});

/// A stretch of one segment to keep, in seconds from that segment's start.
typedef ClipRange = ({int source, double from, double to});

/// The parts of [segments] that show what [events] did, merged and in order; the renderer adds screens that changed in between.
List<ClipRange> keptRanges(List<RunSegment> segments, List<RunEvent> events) {
  final out = <ClipRange>[];
  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    final spans = <(double, double)>[];
    for (final event in events) {
      final span = event.keptSpan;
      if (span == null) continue;
      final from = math.max(
        0.0,
        _secondsBetween(segment.from, span.$1) - clipLead,
      );
      final to = math.min(
        segment.seconds,
        _secondsBetween(segment.from, span.$2) + clipTail,
      );
      if (to > from) spans.add((from, to));
    }
    spans.sort((a, b) => a.$1.compareTo(b.$1));
    for (final (from, to) in spans) {
      final last = out.isEmpty ? null : out.last;
      if (last != null && last.source == i && from - last.to < _mergeGap) {
        out.last = (source: i, from: last.from, to: math.max(last.to, to));
      } else {
        out.add((source: i, from: from, to: to));
      }
    }
  }
  if (out.isEmpty && segments.isNotEmpty) {
    out.add((
      source: 0,
      from: 0,
      to: math.max(0.1, math.min(_emptyClip, segments.first.seconds)),
    ));
  }
  return out;
}

/// The input of `glint-iossim clip`; touches stay in source time so the renderer maps them with the same table as the video.
Map<String, Object?> clipPlanJson({
  required String title,
  required double scale,
  required List<RunSegment> segments,
  required List<RunEvent> events,
  required List<RunTouch> touches,
}) {
  final origin = segments.first.from;
  return {
    'title': title,
    'height': 1280,
    'scale': scale,
    'sources': [
      for (final s in segments)
        {
          'path': s.path,
          'start': _secondsBetween(origin, s.from),
          'duration': s.seconds,
          if (s.note != null) 'note': s.note,
        },
    ],
    'ranges': [
      for (final r in keptRanges(segments, events)) {'source': r.source, 'from': r.from, 'to': r.to},
    ],
    'touches': [
      for (final t in touches)
        for (var i = 0; i < segments.length; i++)
          if (!t.at.isBefore(segments[i].from) && _secondsBetween(segments[i].from, t.at) <= segments[i].seconds)
            {
              'source': i,
              't': _secondsBetween(segments[i].from, t.at),
              'points': t.points,
            },
    ],
  };
}

/// What the renderer reports back: the pieces it kept, with where each starts in the clip, and the cuts between them.
class ClipResult {
  ClipResult({required this.seconds, required this.pieces, required this.cuts, this.skipped = 0});

  factory ClipResult.fromJson(Map<String, Object?> j) => ClipResult(
        seconds: (j['duration'] as num).toDouble(),
        skipped: (j['skipped'] as num?)?.toInt() ?? 0,
        pieces: [
          for (final p in (j['pieces'] as List).cast<Map<String, Object?>>())
            (
              source: (p['source'] as num).toInt(),
              from: (p['from'] as num).toDouble(),
              to: (p['to'] as num).toDouble(),
              at: (p['at'] as num).toDouble(),
            ),
        ],
        cuts: [
          for (final c in (j['cuts'] as List).cast<Map<String, Object?>>())
            (
              at: (c['at'] as num).toDouble(),
              seconds: (c['seconds'] as num).toDouble(),
              changed: c['changed'] == true,
            ),
        ],
      );

  final double seconds;

  /// Recordings the renderer could not read and left out.
  final int skipped;
  final List<({int source, double from, double to, double at})> pieces;
  final List<({double at, double seconds, bool changed})> cuts;

  /// Where the moment [time] shows in the clip, or null when it was cut or never recorded.
  double? clipTime(DateTime time, List<RunSegment> segments) {
    for (final p in pieces) {
      final t = _secondsBetween(segments[p.source].from, time);
      if (t >= p.from - 0.05 && t <= p.to + 0.05) return math.max(0, p.at + t - p.from);
    }
    return null;
  }
}

double _secondsBetween(DateTime a, DateTime b) => b.difference(a).inMicroseconds / 1e6;

DateTime? _time(Object? ms) => ms is num ? DateTime.fromMillisecondsSinceEpoch(ms.toInt()) : null;
