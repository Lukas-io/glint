import '../../interaction.dart';
import '../../observability.dart';

import 'app_news.dart';
import 'envelope.dart';
import 'session.dart';

const _maxListed = 3;
const _summaryChars = 120;

/// The news one app has for the agent; [first] when no reply has covered the app yet.
typedef AppReport = ({
  String deviceId,
  String label,
  String device,
  List<NewsError> errors,
  int more,
  String? ended,
  bool first,
});

/// Takes what [app] has to say; null when nothing is new.
AppReport? takeReport(AppSession app, {int? listed, String? ended}) {
  if (app.deviceMode) return null;
  final first = !app.news.spoken;
  app.news.spoken = true;
  final (:errors, :more) = app.news.take(listed: listed);
  String? end;
  if (ended != null && !app.news.endTold) {
    app.news.endTold = true;
    end = maskForReply(ended);
  }
  if (errors.isEmpty && end == null) return null;
  return (
    deviceId: app.id,
    label: app.label,
    device: app.deviceName ?? app.id,
    errors: errors,
    more: more,
    ended: end,
    first: first,
  );
}

/// Adds the errors and app endings the agent has not heard of to [response]; [primary] is the app the reply is about and [called] the one the call ran against.
StructuredResponse addAppNews(
  GlintSession session,
  AppSession? primary,
  AppSession? called,
  StructuredResponse response,
) {
  final kind = response.data?['errorKind'];
  final connectionSaid = kind == GlintErrorKind.connectionLost.name || kind == GlintErrorKind.deviceGone.name;
  if (connectionSaid) called?.news.endTold = true;
  final reports = session.takeCarriedNews();
  for (final app in session.apps) {
    final report = takeReport(app, listed: _maxListed, ended: app.endedReason);
    if (report == null) continue;
    if (report.errors.isNotEmpty) app.recheckViewports = true;
    reports.add(report);
  }
  if (reports.isEmpty) return response;

  final lines = <String>[];
  final data = <Map<String, Object?>>[];
  for (final report in reports) {
    final other = primary != null && report.deviceId != primary.id;
    final prefix = other ? '[${report.label} on ${report.device}] ' : '';
    if (report.errors.isNotEmpty) {
      final when = report.first ? 'so far' : 'since your last call';
      lines.add('${prefix}app errors $when: ${_describe(report.errors, report.more)}');
      data.addAll([
        for (final e in _listed(report.errors)) {..._json(e), if (other) 'app': report.label},
      ]);
    }
    final alreadySaid = connectionSaid && report.deviceId == called?.id;
    if (report.ended != null && !alreadySaid) {
      final back = session.appFor(report.deviceId)?.isLive ?? false;
      lines.add('${prefix}app ended since your last call: ${report.ended}'
          '${back ? '' : '; attach again to resume watching'}');
    }
  }
  final warned = response.addWarnings(lines);
  return data.isEmpty ? warned : warned.mergeData({'appErrors': data});
}

List<NewsError> _listed(List<NewsError> errors) {
  final shown = errors.where((e) => !e.repeat && e.kind != 'image' && e.kind != 'screen').take(_maxListed);
  return [...shown, ...errors.where((e) => e.repeat || e.kind == 'image' || e.kind == 'screen')];
}

Map<String, Object?> _json(NewsError e) => {
      'kind': e.kind,
      if (e.kind != 'image') 'summary': _clip(e.summary),
      if (e.kind != 'image' && e.location != null) 'location': e.location,
      'count': e.count,
      'seq': e.seq,
      if (e.repeat) 'repeat': true,
    };

String _describe(List<NewsError> errors, int more) {
  final fresh = [
    for (final e in errors)
      if (!e.repeat && e.kind != 'image' && e.kind != 'screen') e
  ];
  final images = errors.where((e) => !e.repeat && e.kind == 'image').length;
  final repeats = errors.where((e) => e.repeat);
  final parts = [
    for (final e in errors.where((e) => e.kind == 'screen').take(_maxListed)) _clip(e.summary),
    if (fresh.isNotEmpty)
      '${fresh.length + more} error${fresh.length + more == 1 ? '' : 's'}: ${[
        for (final e in fresh.take(_maxListed))
          '${_clip(e.summary)}${e.location == null ? '' : ' (${e.location})'}${e.count > 1 ? ' x${e.count}' : ''}',
      ].join('; ')}',
    if (fresh.length > _maxListed) '${fresh.length - _maxListed} more not listed',
    if (more > 0) '$more more on your next reply',
    if (images > 0) '$images failed image${images == 1 ? '' : 's'}',
    for (final e in repeats.take(_maxListed))
      '+${e.count} repeat${e.count == 1 ? '' : 's'} of ${e.location ?? _clip(e.summary)}',
  ];
  return parts.join('; ');
}

String _clip(String s) => s.length > _summaryChars ? '${s.substring(0, _summaryChars - 1)}…' : s;
