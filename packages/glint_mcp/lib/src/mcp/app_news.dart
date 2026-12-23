import 'dart:math';

import '../../observability.dart';

/// One error a reply tells the agent about; [repeat] marks one it already heard of this run.
typedef NewsError = ({String kind, String summary, String? location, int count, int seq, bool repeat});

class _Told {
  _Told(this.run, this.through);

  String run;
  int through;
  int repeats = 0;
}

/// What the agent has and has not yet heard about one app's errors.
class AppNews {
  AppNews(this._feed);

  static const maxRepeatReplies = 3;

  final FlutterErrorFeed _feed;
  final Map<String, _Told> _told = {};
  int _reloads = 0;

  /// Feed seq the agent has been told up to.
  int cursor = 0;

  /// Whether the app's end has already been said.
  bool endTold = false;

  /// Whether a reply has covered this app yet.
  bool spoken = false;

  String get _run => '${_feed.run}.$_reloads';

  /// Lets every error be told again, after a hot reload.
  void startRun() => _reloads++;

  String get run => _run;

  /// One key per distinct error: numbers are masked, so an animating overflow is one error.
  static String keyOf(String summary, String? location) =>
      '${summary.replaceAll(RegExp(r'\d+(\.\d+)?'), '#')}|${location ?? ''}';

  static String _key(FlutterErrorEntry e) => keyOf(e.summary, e.location);

  /// Errors since [cursor] the agent has not heard of this run, one per distinct error.
  List<FlutterErrorEntry> untold() {
    final seen = <String>{};
    return [
      for (final e in _feed.since(cursor))
        if (_told[_key(e)]?.run != _run && seen.add(_key(e))) e,
    ];
  }

  /// Records errors a reply carries itself, so they are not told again.
  void markTold(Iterable<FlutterErrorEntry> entries) {
    for (final e in entries) {
      final told = _told.putIfAbsent(_key(e), () => _Told(_run, e.seq));
      told
        ..run = _run
        ..through = max(told.through, e.seq);
    }
  }

  /// The news since [cursor], which it advances; past [listed] new errors the rest stay untold and are counted in `more`.
  ({List<NewsError> errors, int more}) take({int? listed}) {
    final groups = <String, List<FlutterErrorEntry>>{};
    for (final e in _feed.since(cursor)) {
      groups.putIfAbsent(_key(e), () => []).add(e);
    }
    final news = <NewsError>[];
    var fresh = 0;
    var more = 0;
    int? heldFrom;
    for (final MapEntry(:key, value: entries) in groups.entries) {
      final told = _told[key];
      final from = max(cursor, told?.through ?? 0);
      final count = entries.fold(0, (n, e) => n + e.countSince(from));
      if (count == 0) continue;
      final first = entries.first;
      final onScreen = first.kind == AlertKind.screen;
      final repeat = !onScreen && told != null && told.run == _run;
      final counts = !repeat && !first.isImage && !onScreen;
      if (counts && listed != null && fresh >= listed) {
        more++;
        final start = entries.map((e) => e.firstSeq).reduce(min) - 1;
        heldFrom = heldFrom == null ? start : min(heldFrom, start);
        continue;
      }
      if (counts) fresh++;
      final seq = entries.map((e) => e.seq).reduce(max);
      if (repeat) {
        told.through = seq;
        if (told.repeats >= maxRepeatReplies) continue;
        told.repeats++;
      } else {
        _told[key] = _Told(_run, seq);
      }
      news.add((
        kind: first.isImage ? 'image' : first.kind.name,
        summary: first.summary,
        location: first.location,
        count: count,
        seq: seq,
        repeat: repeat,
      ));
    }
    cursor = heldFrom == null ? _feed.lastSeq : max(cursor, heldFrom);
    return (errors: news, more: more);
  }
}
