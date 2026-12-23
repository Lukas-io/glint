import 'dart:async';
import 'dart:math';

import 'package:glint_core/glint_core.dart';
import 'package:vm_service/vm_service.dart' show DartIOExtension, EventStreams;

import '../state/session.dart';
import '../util/mocked.dart';

/// What adding a rule did and what it could not cover.
class MockAdded {
  MockAdded(this.rule, this.state, {required this.inFlight, required this.replaced});

  /// Ids of this process's earlier rules on the same method and endpoint.
  final List<String> replaced;

  final Map<String, Object?> rule;
  final WarpState state;

  /// Matching requests already under way, which the rule cannot stop; null when the profile could not be read.
  final int? inFlight;
}

class _SessionMocks {
  _SessionMocks(this.sessionId);

  final int sessionId;
  final Map<String, WarpRule> mine = {};
  final Map<String, int> hits = {};
  List<Map<String, Object?>> inApp = const [];
  Timer? timer;
  AttachedSession? watched;
  StreamSubscription<Object?>? events;
  StreamSubscription<Object?>? isolates;
  Future<void> queue = Future.value();
  final Map<String, int> seen = {};
  DateTime? reinstalledAt;

  /// Runs [body] after every earlier one, so a renewal never races an add or a remove.
  Future<T> locked<T>(Future<T> Function() body) {
    final run = queue.then((_) => body());
    queue = run.then((_) {}, onError: (_) {});
    return run;
  }
}

/// Owns this process's mock rules: adds them, renews their lease, reinstalls them after a hot restart and removes them.
class MockEngine {
  MockEngine._();
  static final MockEngine instance = MockEngine._();

  static const _renewEvery = Duration(seconds: 3);

  /// Tells this process's rules apart from another glint_network's.
  final String owner = Random.secure().nextInt(1 << 30).toRadixString(36);

  final Map<int, _SessionMocks> _sessions = {};
  final List<String> _notices = [];
  int _nextRule = 1;

  String nextRuleId() => 'm${_nextRule++}-$owner';

  /// Rules active in the attached apps, as last seen.
  int get activeCount => _sessions.values.fold(0, (n, s) => n + max(s.inApp.length, s.mine.length));

  /// Things that happened between calls, each reported once.
  List<String> takeNotices() {
    final out = [..._notices];
    _notices.clear();
    return out;
  }

  /// When the rules of [sessionId] were last put back after a restart.
  DateTime? reinstalledAt(int sessionId) => _sessions[sessionId]?.reinstalledAt;

  _SessionMocks _of(int sessionId) => _sessions.putIfAbsent(sessionId, () => _SessionMocks(sessionId));

  Future<WarpClient> _client(AttachedSession session) async {
    final isolate = await WarpClient.appIsolate(session.vm.service);
    if (isolate == null) {
      throw WarpException(WarpFailure.noIsolate, 'No running isolate of this app records dart:io HTTP.');
    }
    return WarpClient(session.vm.service, isolate);
  }

  Future<MockAdded> add(AttachedSession session, WarpRule rule) {
    final mocks = _of(session.id);
    return mocks.locked(() async {
      final client = await _client(session);
      await client.register();
      final WarpState state;
      try {
        await client.adoptClients();
        state = await client.add(rule);
      } catch (_) {
        if (mocks.mine.isEmpty) {
          unawaited(client.remove(owner: owner, by: owner).then((_) {}, onError: (_) {}));
        }
        rethrow;
      }
      final inFlight = await _inFlight(client, rule);
      final key = warpKey(Uri.parse(rule.url));
      final replaced = [
        for (final r in mocks.mine.values)
          if (r.method == rule.method && warpKey(Uri.parse(r.url)) == key) r.id,
      ];
      replaced.forEach(mocks.mine.remove);
      mocks.mine[rule.id] = rule;
      _absorb(mocks, state);
      _watch(session, mocks);
      return MockAdded(state.rules.firstWhere((r) => r['id'] == rule.id), state,
          inFlight: inFlight, replaced: replaced);
    });
  }

  Future<int?> _inFlight(WarpClient client, WarpRule rule) async {
    try {
      final profile = await client.service.getHttpProfile(client.isolateId).timeout(WarpClient.callTimeout);
      final key = warpKey(Uri.parse(rule.url));
      return profile.requests
          .where((r) => r.method == rule.method && warpKey(r.uri) == key && r.response?.endTime == null)
          .where((r) => !(r.request?.hasError ?? false) && !(r.response?.hasError ?? false))
          .where((r) => mockMarkerOf(r) == null)
          .length;
    } on Object {
      return null;
    }
  }

  /// Every rule the app holds, this process's and others'.
  Future<WarpState> list(AttachedSession session) {
    final mocks = _of(session.id);
    return mocks.locked(() async {
      final client = await _client(session);
      if (!await client.isRegistered()) {
        return mocks.mine.isEmpty ? WarpState.none() : await _reinstall(session, mocks, client);
      }
      final state = await client.call('list');
      _absorb(mocks, state);
      _watch(session, mocks);
      return state;
    });
  }

  /// The mocks of each of [sessions] that has any, for network_status.
  Future<List<Map<String, Object?>>> statusOf(Iterable<AttachedSession> sessions) async {
    final out = <Map<String, Object?>>[];
    for (final session in [...sessions]) {
      try {
        final rules = (await list(session).timeout(const Duration(seconds: 3))).rules;
        if (rules.isEmpty) continue;
        final since = reinstalledAt(session.id);
        out.add({
          'sessionId': session.id,
          'active': [for (final r in rules) '${r['id']}: ${WarpRule.describe(r)} (hits ${r['hits']})'],
          if (since != null)
            'uncoveredAfterRestart': 'Requests sent before ${since.toIso8601String().substring(11, 19)}, '
                'writes included, were not covered.',
        });
      } on Object {
        final known = _sessions[session.id]?.mine.length ?? 0;
        if (known > 0) out.add({'sessionId': session.id, 'unknown': '$known mock(s) set; the app did not answer.'});
      }
    }
    return out;
  }

  /// Removes the rule [id], or every rule in the app when null, and returns what was removed.
  Future<({List<Map<String, Object?>> removed, WarpState state})> remove(AttachedSession session, String? id) {
    final mocks = _of(session.id);
    return mocks.locked(() async {
      final client = await _client(session);
      final mineBefore = [
        for (final r in mocks.mine.values)
          if (id == null || r.id == id)
            {...r.toWire(), 'hits': mocks.hits[r.id] ?? 0, 'bodyBytes': r.body?.length ?? 0},
      ];
      var removed = mineBefore;
      var state = WarpState.none();
      if (await client.isRegistered()) {
        final before = (await client.call('list')).rules.where((r) => id == null || r['id'] == id).toList();
        removed = [...before, ...mineBefore.where((m) => !before.any((b) => b['id'] == m['id']))];
        state = await client.remove(id: id, by: owner);
      }
      mocks.mine.removeWhere((k, _) => id == null || k == id);
      _absorb(mocks, state);
      _watch(session, mocks);
      return (removed: removed, state: state);
    });
  }

  /// Removes this process's rules from [session]'s app before it is let go.
  Future<void> releaseSession(AttachedSession session) async {
    final mocks = _sessions.remove(session.id);
    if (mocks == null) return;
    _stop(mocks);
    if (mocks.mine.isEmpty) return;
    _notices.add('${mocks.mine.length} mock(s) of session ${session.id} were removed because it was detached.');
    mocks.mine.clear();
    await mocks.locked(() async {
      try {
        final client = await _client(session);
        if (await client.isRegistered()) await client.remove(owner: owner, by: owner);
      } on Object {
        return;
      }
    }).timeout(const Duration(seconds: 5), onTimeout: () {});
  }

  /// [releaseSession] for every attached app.
  Future<void> releaseAll() =>
      Future.wait([for (final s in SessionRegistry.instance.attached.values) releaseSession(s)]);

  void _absorb(_SessionMocks mocks, WarpState state) {
    mocks.inApp = state.rules;
    for (final r in state.rules) {
      mocks.hits['${r['id']}'] = r['hits'] as int? ?? 0;
    }
  }

  void _watch(AttachedSession session, _SessionMocks mocks) {
    if (mocks.mine.isEmpty && mocks.inApp.isEmpty) return;
    mocks.timer ??= Timer.periodic(_renewEvery, (_) => unawaited(_tick(mocks)));
    if (identical(mocks.watched, session)) return;
    mocks.watched = session;
    unawaited(mocks.events?.cancel());
    unawaited(mocks.isolates?.cancel());
    try {
      final service = session.vm.service;
      unawaited(service.streamListen(EventStreams.kExtension).then((_) {}, onError: (_) {}));
      mocks.events = service.onExtensionEvent.where((e) => e.extensionKind == warpEvent).listen((e) {
        final data = e.extensionData?.data ?? const {};
        final reason = '${data['reason']}';
        if (reason == 'expired' || data['by'] == owner) return;
        for (final id in (data['removed'] as List?) ?? const []) {
          _drop(mocks, '$id', reason);
        }
      });
      mocks.isolates = session.vm.httpProfilingIsolatesAdded().listen((_) => unawaited(_afterRestart(mocks)));
    } on Object {
      mocks.watched = null;
    }
  }

  void _drop(_SessionMocks mocks, String id, String reason) {
    final rule = mocks.mine.remove(id);
    mocks.inApp = [...mocks.inApp.where((r) => r['id'] != id)];
    if (rule == null) return;
    _notices.add('Mock $id (${rule.method} ${rule.url}) was $reason by another glint_network server.');
  }

  Future<void> _afterRestart(_SessionMocks mocks) async {
    for (final wait in const [0, 150, 400, 900, 1800]) {
      await Future<void>.delayed(Duration(milliseconds: wait));
      if (mocks.mine.isEmpty || await _tick(mocks)) return;
    }
  }

  Future<bool> _tick(_SessionMocks mocks) => mocks.locked(() async {
        final session = SessionRegistry.instance.attachedById(mocks.sessionId);
        if (session == null) {
          _endIfDead(mocks);
          return false;
        }
        if (mocks.mine.isEmpty && mocks.inApp.isEmpty) {
          _stop(mocks);
          return true;
        }
        _watch(session, mocks);
        try {
          final client = await _client(session);
          if (!await client.isRegistered()) {
            if (mocks.mine.isEmpty) {
              mocks.inApp = const [];
            } else {
              await _reinstall(session, mocks, client);
            }
            return true;
          }
          if (mocks.mine.isEmpty) {
            _absorb(mocks, await client.call('list'));
            return true;
          }
          var state = await client.renew(owner);
          final present = {for (final r in state.rules) '${r['id']}'};
          final missing = mocks.mine.keys.where((id) => !present.contains(id)).toList();
          for (final id in missing) {
            final reason = state.gone[id];
            if (reason == 'removed' || reason == 'replaced') _drop(mocks, id, reason!);
          }
          if (mocks.mine.keys.any((id) => !present.contains(id))) {
            await _reinstall(session, mocks, client, restarted: missing.any((id) => state.gone[id] == null));
            return true;
          }
          state = await client.adoptClients();
          _reportBlocked(mocks, state);
          _absorb(mocks, state);
          return true;
        } on Object {
          return false;
        }
      });

  Future<WarpState> _reinstall(AttachedSession session, _SessionMocks mocks, WarpClient client,
      {bool restarted = true}) async {
    await client.register();
    var state = await client.adoptClients();
    for (final rule in [...mocks.mine.values]) {
      state = await client.add(rule, hits: mocks.hits[rule.id] ?? 0);
    }
    final now = DateTime.now();
    final clock = now.toIso8601String().substring(11, 19);
    if (restarted) {
      mocks.reinstalledAt = now;
      mocks.seen.clear();
      _notices.add('The app restarted; ${mocks.mine.length} mock(s) were reinstalled at $clock. '
          'Requests it sent before then, writes included, were NOT covered and reached the real server.');
    } else {
      _notices.add('The mock lease ran out (glint could not renew it in time); the rules were put back at $clock. '
          'Matching reads sent meanwhile reached the real server. Matching writes failed unsent for the first '
          '${warpBlockSeconds ~/ 60} minutes, and any sent after that reached it.');
    }
    _absorb(mocks, state);
    return state;
  }

  void _reportBlocked(_SessionMocks mocks, WarpState state) {
    const reasons = {
      'blocked': 'because the app replaced HttpOverrides; glint has taken over again',
      'unadopted': 'because their HttpClient was made under another HttpOverrides; glint has adopted it now',
      'zoned': 'because they ran inside HttpOverrides.runZoned or runWithHttpOverrides. glint cannot mock requests '
          'made there, so they keep failing while the rule exists',
      'lapsed': 'because the mock lease had run out while glint could not renew it; the rule is active again',
    };
    for (final MapEntry(key: name, value: why) in reasons.entries) {
      final total = state.count(name);
      final fresh = total - (mocks.seen[name] ?? 0);
      if (fresh > 0) _notices.add('$fresh matching request(s) failed in the app without being sent, $why.');
      mocks.seen[name] = total;
    }
  }

  void _endIfDead(_SessionMocks mocks) {
    if (SessionRegistry.instance.deadById(mocks.sessionId) == null) return;
    if (mocks.mine.isNotEmpty) {
      _notices.add('Session ${mocks.sessionId} ended, so its ${mocks.mine.length} mock(s) are no longer renewed; '
          'the app drops them within ${warpLeaseSeconds}s of running.');
    }
    _sessions.remove(mocks.sessionId);
    _stop(mocks);
  }

  void _stop(_SessionMocks mocks) {
    mocks.timer?.cancel();
    mocks.timer = null;
    mocks.watched = null;
    unawaited(mocks.events?.cancel());
    unawaited(mocks.isolates?.cancel());
  }
}
