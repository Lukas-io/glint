import 'dart:async';
import 'dart:math';

import 'package:glint_core/glint_core.dart';
import 'package:vm_service/vm_service.dart' show DartIOExtension, EventStreams;

import '../state/session.dart';
import '../util/mocked.dart';

/// A heap walk longer than this is worth telling the agent about.
const slowSweepMs = 100;

/// What removing this process's mocks from a session's app came to; [failure] is why the app still holds them.
class MockRelease {
  MockRelease(this.sessionId, this.count, this.failure);

  final int sessionId;
  final int count;
  final String? failure;
}

/// What an app does with rules glint can no longer reach.
const mocksLeftBehind =
    'While the app runs, reads are real again after ${warpLeaseSeconds}s; writes stay blocked (they '
    'fail unsent) for about ${warpBlockSeconds ~/ 60} more minutes, then go through to the real server. Restarting '
    'the app clears this at once.';

/// What adding a rule did and what it could not cover.
class MockAdded {
  MockAdded(this.rule, this.state, {required this.inFlight, required this.replaced, required this.sweepMs});

  /// How long the one heap walk for this rule took.
  final int sweepMs;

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
  bool ticking = false;
  bool unreachable = false;
  bool closed = false;
  bool sweptForWrapper = false;
  int adding = 0;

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

  /// What a long mock call is doing now, for progress reports.
  String phase = 'waiting for the app';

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
    mocks.adding++;
    return mocks.locked(() async {
      _checkOpen(mocks);
      phase = 'installing the interceptor';
      final client = await _client(session);
      await client.register();
      final key = warpKey(Uri.parse(rule.url));
      final earlier = [
        for (final r in mocks.mine.values)
          if (r.method == rule.method && warpKey(Uri.parse(r.url)) == key) r,
      ];
      final WarpState state;
      final int sweepMs;
      try {
        phase = 'finding the app\'s existing HttpClients';
        sweepMs = (await client.adoptClients()).sweepMs;
        phase = 'setting the rule';
        state = await client.add(rule);
      } catch (_) {
        _undo(client, mocks, rule, earlier.lastOrNull);
        rethrow;
      }
      if (mocks.closed) {
        await client.remove(id: rule.id, by: owner);
        _checkOpen(mocks);
      }
      final inFlight = await _inFlight(client, rule);
      final replaced = [for (final r in earlier) r.id];
      replaced.forEach(mocks.mine.remove);
      mocks.mine[rule.id] = rule;
      mocks.sweptForWrapper = false;
      for (final name in _reasons.keys) {
        mocks.seen.putIfAbsent(name, () => state.count(name));
      }
      _absorb(mocks, state);
      _watch(session, mocks);
      return MockAdded(state.rules.firstWhere((r) => r['id'] == rule.id), state,
          inFlight: inFlight, replaced: replaced, sweepMs: sweepMs);
    }).whenComplete(() => mocks.adding--);
  }

  void _checkOpen(_SessionMocks mocks) {
    if (!mocks.closed) return;
    throw WarpException(
        WarpFailure.rejected, 'The session was detached while the mock was being set; nothing is mocked.');
  }

  /// Queues behind a failed add, which the app may still apply: puts the [earlier] rule back, else removes [rule].
  void _undo(WarpClient client, _SessionMocks mocks, WarpRule rule, WarpRule? earlier) {
    final undo = earlier == null
        ? client.remove(id: rule.id, by: owner)
        : client.add(earlier, hits: mocks.hits[earlier.id] ?? 0);
    unawaited(undo.then((_) {}, onError: (_) {}));
  }

  /// Removes rules of this process that the app holds and this process does not.
  Future<WarpState> _reconcile(WarpClient client, _SessionMocks mocks, WarpState state) async {
    var latest = state;
    for (final r in state.rules) {
      if (r['owner'] != owner || mocks.mine.containsKey(r['id'])) continue;
      latest = await client.remove(id: '${r['id']}', by: owner);
    }
    return latest;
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
      final state = await _reconcile(client, mocks, await client.call('list'));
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

  /// Removes the rule [id] whoever owns it, or every rule of this process when null, and returns what was removed.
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
        final before =
            (await client.call('list')).rules.where((r) => id == null ? r['owner'] == owner : r['id'] == id).toList();
        removed = [...before, ...mineBefore.where((m) => !before.any((b) => b['id'] == m['id']))];
        state = await client.remove(id: id, owner: id == null ? owner : null, by: owner);
      }
      mocks.mine.removeWhere((k, _) => id == null || k == id);
      _absorb(mocks, state);
      _watch(session, mocks);
      return (removed: removed, state: state);
    });
  }

  /// Removes this process's rules from [session]'s app before it is let go; null when it had none.
  Future<MockRelease?> releaseSession(AttachedSession session) async {
    final mocks = _sessions.remove(session.id);
    if (mocks == null) return null;
    mocks.closed = true;
    _stop(mocks);
    var count = mocks.mine.length + mocks.adding;
    String? failure;
    phase = 'removing mocks';
    try {
      await mocks.locked(() async {
        count = mocks.mine.length;
        if (count == 0) return;
        final client = await _client(session);
        if (await client.isRegistered()) await client.remove(owner: owner, by: owner);
      }).timeout(const Duration(seconds: 5));
    } on TimeoutException {
      failure = 'The app did not answer within 5s.';
    } on Object catch (e) {
      failure = '$e';
    }
    if (count == 0) return null;
    mocks.mine.clear();
    _notices.add(failure == null
        ? '$count mock(s) of session ${session.id} were removed because it was detached.'
        : 'Session ${session.id} was detached, but its $count mock(s) could NOT be removed: $failure $mocksLeftBehind');
    return MockRelease(session.id, count, failure);
  }

  /// Puts this process's rules into the app a session moved to; a warning when it could not yet.
  Future<String?> carryOver(AttachedSession session) async {
    final mocks = _sessions[session.id];
    if (mocks == null || mocks.mine.isEmpty) return null;
    Object? problem;
    for (final wait in const [0, 150, 400, 900, 1800]) {
      await Future<void>.delayed(Duration(milliseconds: wait));
      try {
        await mocks.locked(() async {
          await _reinstall(session, mocks, await _client(session));
          _watch(session, mocks);
        });
        return null;
      } on Object catch (e) {
        problem = e;
      }
    }
    _watch(session, mocks);
    return 'The app restarted and glint could NOT put ${mocks.mine.length} mock(s) back yet ($problem). Matching '
        'requests, writes included, reach the real server until it does; glint keeps retrying.';
  }

  /// [releaseSession] for every attached app.
  Future<List<MockRelease?>> releaseAll() =>
      Future.wait([for (final s in SessionRegistry.instance.attached.values) releaseSession(s)]);

  void _absorb(_SessionMocks mocks, WarpState state) {
    mocks.inApp = state.rules;
    for (final r in state.rules) {
      mocks.hits['${r['id']}'] = r['hits'] as int? ?? 0;
    }
  }

  void _watch(AttachedSession session, _SessionMocks mocks) {
    if (mocks.closed || (mocks.mine.isEmpty && mocks.inApp.isEmpty)) return;
    mocks.timer ??= Timer.periodic(_renewEvery, (_) {
      if (mocks.ticking) return;
      mocks.ticking = true;
      unawaited(_tick(mocks).whenComplete(() => mocks.ticking = false));
    });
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
        if (mocks.closed) return true;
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
            _reached(mocks);
            return true;
          }
          if (mocks.mine.isEmpty) {
            _absorb(mocks, await _reconcile(client, mocks, await client.call('list')));
            return true;
          }
          var state = await _reconcile(client, mocks, await client.renew(owner));
          _reached(mocks);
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
          bool rose(String name) => state.count(name) > (mocks.seen[name] ?? 0);
          final wrapper = state.count('customClients') > 0;
          final needsSweep = rose('missed') ||
              rose('missedReads') ||
              ((state.uncovered || rose('unadopted')) && !(wrapper && mocks.sweptForWrapper));
          _reportBlocked(mocks, state);
          if (needsSweep) {
            mocks.sweptForWrapper = wrapper;
            state = await client.adoptClients();
            _noteSlowSweep(state);
          }
          _absorb(mocks, state);
          return true;
        } on Object {
          if (!mocks.unreachable && mocks.mine.isNotEmpty) {
            mocks.unreachable = true;
            _notices.add('The app of session ${mocks.sessionId} is not answering, so ${mocks.mine.length} mock(s) are '
                'not being renewed. $mocksLeftBehind glint keeps retrying while the session is attached.');
          }
          return false;
        }
      });

  void _reached(_SessionMocks mocks) {
    if (!mocks.unreachable) return;
    mocks.unreachable = false;
    _notices.add('The app of session ${mocks.sessionId} answers again and its mocks are renewed.');
  }

  void _noteSlowSweep(WarpState state) {
    if (state.sweepMs <= slowSweepMs) return;
    _notices.add('Finding the app\'s new HttpClients walked its heap again; the app may have frozen for about '
        '${state.sweepMs}ms.');
  }

  Future<WarpState> _reinstall(AttachedSession session, _SessionMocks mocks, WarpClient client,
      {bool restarted = true}) async {
    await client.register();
    var state = await client.adoptClients();
    _noteSlowSweep(state);
    for (final rule in [...mocks.mine.values]) {
      try {
        state = await client.add(rule, hits: mocks.hits[rule.id] ?? 0);
      } on WarpException catch (e) {
        if (e.failure != WarpFailure.taken) rethrow;
        _drop(mocks, rule.id, 'replaced');
      }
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

  static const _reasons = {
    'blocked': 'failed in the app without being sent, because the app replaced HttpOverrides; glint takes over again',
    'unadopted': 'failed in the app without being sent, because glint had not adopted their HttpClient. If the app\'s '
        'HttpOverrides returns its own HttpClient type, call network_mock again to adopt the clients it has now',
    'zoned': 'failed in the app without being sent, because they ran inside HttpOverrides.runZoned or '
        'runWithHttpOverrides. glint cannot mock requests made there, so they keep failing while the rule exists',
    'lapsed': 'failed in the app without being sent, because the mock lease had run out while glint could not renew '
        'it; the rule is active again',
    'missed': 'to a URL with a mocked write may have REACHED the real server: their HttpClient sets its own findProxy '
        'and glint had not adopted it. glint adopts it now; check the server before trusting the result',
    'missedReads': 'to a mocked URL reached the real server unmocked, because glint had not adopted their '
        'HttpClient; glint adopts it now',
    'passFailed': 'passed through on a mocked URL failed to reach the server; the app saw a closed connection, not '
        'the real error',
  };

  void _reportBlocked(_SessionMocks mocks, WarpState state) {
    for (final MapEntry(key: name, value: why) in _reasons.entries) {
      final total = state.count(name);
      final fresh = total - (mocks.seen[name] ?? 0);
      if (fresh > 0) {
        final kind = name == 'passFailed' && state.passError != null ? ' (${state.passError})' : '';
        _notices.add('$fresh request(s) $why$kind.');
      }
      mocks.seen[name] = total;
    }
  }

  void _endIfDead(_SessionMocks mocks) {
    if (SessionRegistry.instance.deadById(mocks.sessionId) == null) return;
    if (mocks.mine.isNotEmpty) {
      _notices.add('Session ${mocks.sessionId} lost its app, so glint STOPPED renewing its ${mocks.mine.length} '
          'mock(s) and will not set them again. $mocksLeftBehind If the app comes back, network_attach and call '
          'network_mock again.');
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
