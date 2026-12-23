/// Bumped when the in-app interceptor changes, so a newer glint can tell it meets an older install.
const warpVersion = 6;

/// The service extension the installed interceptor answers on.
const warpExtension = 'ext.glint.warp';

/// Kind of the VM `Extension` event the app posts when rules are removed, replaced or expire.
const warpEvent = 'glint.warp';

/// Header that marks an exchange the interceptor touched, carrying `<rule id> <action>`.
const warpMockHeader = 'x-glint-mock';

/// What the interceptor's errors start with, followed by the rule id.
const warpErrorTag = 'glint mock';

/// Seconds of app running time a rule lives without a renewal.
const warpLeaseSeconds = 15;

/// How long a lapsed write rule keeps failing its requests: long enough to restart glint or wake a sleeping Mac, short enough that an app whose glint is gone recovers unaided.
const warpBlockSeconds = 600;

/// Evaluated in `dart:_http`; eval cannot declare classes, so the interceptor is closures over one state set, and it changes nothing until a rule is added.
final warpInstallSource = _installTemplate
    .replaceAll('__VERSION__', '$warpVersion')
    .replaceAll('__LEASE__', '$warpLeaseSeconds')
    .replaceAll('__BLOCK__', '$warpBlockSeconds')
    .replaceAll('\n', ' ');

/// Evaluated in `dart:_http` with `clients` bound to every live `_HttpClient`, so the interceptor adopts those made before it.
const warpAdoptSource =
    "dart_async.runZoned(() => _httpConnectionHook(Uri.parse('glint:adopt')), zoneValues: {#glintClients: clients})";

const _installTemplate = r"""
(() {
  final handler = <Future<ServiceExtensionResponse> Function(String, Map<String, String>)>[];
  registerExtension('ext.glint.warp', (m, p) => handler[0](m, p));
  final rules = <String, Map<String, dynamic>>{};
  final gone = <String, String>{};
  final tracked = <WeakReference<_HttpClient>>[];
  final wraps = Expando<Map<String, dynamic>>();
  final held = <Map<String, dynamic>>[];
  final marked = Expando<bool>();
  final flags = <String, bool>{'installed': false, 'skip': false, 'uncovered': false, 'creating': false, 'inner': false, 'strict': false, 'sawClients': false};
  final counts = <String, int>{'blocked': 0, 'unadopted': 0, 'zoned': 0, 'lapsed': 0, 'missed': 0, 'missedReads': 0, 'passFailed': 0, 'sweeps': 0, 'customClients': 0, 'overridesReplaced': 0};
  final skipHeaders = <String>{'host', 'connection', 'keep-alive', 'content-length', 'transfer-encoding', 'expect', 'te', 'proxy-connection', 'upgrade', 'accept-encoding'};
  final box = <String, dynamic>{'server': null, 'scope': null, 'previous': null, 'hook': null, 'previousHook': null, 'timer': null, 'idle': 0, 'passError': null, 'ports': <int>[], 'next': 0, 'expect': null, 'installing': null};
  final servers = <HttpServer>[];

  String keyOf(Uri u) {
    var host = u.host.toLowerCase();
    if (host.endsWith('.')) host = host.substring(0, host.length - 1);
    var path = u.path.replaceAll(RegExp('//+'), '/');
    if (path.length > 1 && path.endsWith('/')) path = path.substring(0, path.length - 1);
    if (path.isEmpty) path = '/';
    return u.scheme.toLowerCase() + '://' + host + ':' + u.port.toString() + path;
  }

  bool isRead(String method) => method == 'GET' || method == 'HEAD';

  List<Map<String, dynamic>> rulesAt(Uri uri) {
    if (rules.isEmpty) return const <Map<String, dynamic>>[];
    final key = keyOf(uri);
    return [for (final r in rules.values) if (r['key'] == key) r];
  }

  Map<String, dynamic>? ruleFor(Uri uri, String method) {
    for (final r in rulesAt(uri)) {
      if (r['method'] == method) return r;
    }
    return null;
  }

  String? profiledMethod(Uri uri) {
    String? found;
    for (final d in HttpProfiler._profile.values) {
      if (d.requestInProgress && d.uri == uri) found = d.method;
    }
    return found;
  }

  Future<void> mark(Uri uri, int? localPort, int serverPort, String marker) async {
    for (var i = 0; i < 200; i++) {
      for (final d in HttpProfiler._profile.values.toList()) {
        if (marked[d] == true || d.responseInProgress != null || d.uri != uri) continue;
        final details = d.requestDetails;
        final connection = details == null ? null : details['connectionInfo'] as Map?;
        if (connection == null || connection['localPort'] != localPort || connection['remotePort'] != serverPort) continue;
        marked[d] = true;
        (details!['headers'] as Map)['x-glint-mock'] = <String>[marker];
        d.requestEvent('glint mock ' + marker);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  bool writesAt(Uri uri) => rulesAt(uri).any((r) => !isRead(r['method']));

  String idAt(Uri uri) => rulesAt(uri).map((r) => r['id']).join(',');

  Never refuse(Uri uri, String count, String why) {
    counts[count] = counts[count]! + 1;
    throw SocketException('glint mock ' + idAt(uri) + ' blocked: ' + why + ', so the request was not sent');
  }

  void missed() {
    final kind = box['expect'] as String?;
    if (kind == null) return;
    box['expect'] = null;
    counts[kind] = counts[kind]! + 1;
  }

  String unreached() => counts['customClients']! > 0
      ? 'your HttpOverrides returns its own HttpClient type, so glint cannot reach the client inside when it is made (call network_mock again to adopt the clients that exist then)'
      : 'this HttpClient was made outside the HttpOverrides of glint and is not adopted yet';

  bool isWebSocket(HttpRequest r) => r.method == 'GET' && r.headers.value('upgrade')?.toLowerCase() == 'websocket';

  String proxyFromEnvironment(Uri uri, Map<String, String>? environment) {
    if (!flags['skip']!) {
      box['expect'] = null;
      if (writesAt(uri)) refuse(uri, 'unadopted', unreached());
      if (rulesAt(uri).isNotEmpty) counts['missedReads'] = counts['missedReads']! + 1;
    }
    final previous = box['previous'] as HttpOverrides?;
    return previous == null ? _HttpClient._findProxyFromEnvironment(uri, environment) : previous.findProxyFromEnvironment(uri, environment);
  }

  void adopt(_HttpClient c) {
    if (wraps[c] != null) return;
    if (!identical(c._findProxy, HttpClient.findProxyFromEnvironment)) flags['strict'] = true;
    final state = <String, dynamic>{'original': c._findProxy};
    final weak = WeakReference<_HttpClient>(c);
    state['wrapper'] = (Uri uri) {
      final client = weak.target!;
      if (!flags['skip']!) box['expect'] = null;
      final original = state['original'] as String Function(Uri)?;
      final server = box['server'] as HttpServer?;
      if (!flags['skip']! && server != null) {
        final at = rulesAt(uri);
        if (at.isNotEmpty) {
          final offline = at.any((r) => r['fault'] == 'offline' || r['expired'] == true);
          final name = offline ? 'glint-offline.invalid' : 'glint-mock.invalid';
          final ports = box['ports'] as List<int>;
          box['next'] = (box['next'] + 1) % ports.length;
          final port = ports[box['next']];
          final key = _HttpClientConnection.makeKey(uri.isScheme('https'), name, port);
          client._connectionTargets.putIfAbsent(key, () => _ConnectionTarget(key, name, port, false, null, (Uri u, String? proxyHost, int? proxyPort) {
            if (offline) {
              final method = profiledMethod(u);
              final rule = method == null ? null : ruleFor(u, method);
              final lapsed = method == null ? rulesAt(u).any((r) => r['expired'] == true) : rule != null && rule['expired'] == true;
              if (method == null || (rule != null && (rule['fault'] == 'offline' || lapsed))) {
                final id = rule == null ? idAt(u) : rule['id'];
                if (lapsed) {
                  counts['lapsed'] = counts['lapsed']! + 1;
                } else if (rule != null) {
                  rule['hits'] = rule['hits'] + 1;
                }
                final why = lapsed ? ' blocked: glint stopped renewing this mock, so the request was not sent. Restart the app to clear it' : ' fault:offline';
                return Future<ConnectionTask<Socket>>.delayed(Duration(milliseconds: rule == null || lapsed ? 0 : rule['delayMs'] ?? 0), () => throw SocketException('glint mock ' + id.toString() + why, osError: const OSError('Network is unreachable', 51)));
              }
            }
            return Socket.startConnect(InternetAddress.loopbackIPv4, port);
          }));
          return 'PROXY ' + name + ':' + port.toString();
        }
      }
      return original == null ? 'DIRECT' : original(uri);
    };
    wraps[c] = state;
    c._findProxy = state['wrapper'] as String Function(Uri);
    tracked.add(weak);
  }

  void rewrap() {
    tracked.removeWhere((w) => w.target == null);
    for (final w in tracked) {
      final c = w.target;
      if (c == null) continue;
      final state = wraps[c]!;
      if (identical(c._findProxy, state['wrapper'])) continue;
      state['original'] = c._findProxy;
      c._findProxy = state['wrapper'] as String Function(Uri);
    }
  }

  HttpClient create(SecurityContext? context) {
    if (flags['creating']!) {
      final inner = _HttpClient(context);
      adopt(inner);
      flags['inner'] = true;
      return inner;
    }
    flags['creating'] = true;
    flags['inner'] = false;
    HttpClient client;
    try {
      final previous = box['previous'] as HttpOverrides?;
      client = previous == null ? _HttpClient(context) : previous.createHttpClient(context);
    } finally {
      flags['creating'] = false;
    }
    if (client is _HttpClient) {
      adopt(client);
    } else if (!flags['inner']!) {
      counts['customClients'] = counts['customClients']! + 1;
      if (flags['strict']! || !flags['sawClients']!) flags['uncovered'] = true;
    }
    return client;
  }

  void takeOver() {
    if (box['scope'] == null || !identical(HttpOverrides._global, box['scope'])) {
      if (box['scope'] == null) {
        box['scope'] = _HttpOverridesScope(create, proxyFromEnvironment);
      } else {
        counts['overridesReplaced'] = counts['overridesReplaced']! + 1;
        flags['uncovered'] = true;
      }
      box['previous'] = HttpOverrides._global;
      HttpOverrides.global = box['scope'] as HttpOverrides;
    }
    if (!identical(_httpConnectionHook, box['hook'])) {
      final before = _httpConnectionHook;
      box['previousHook'] = before;
      box['hook'] = (Uri uri) {
        if (uri.scheme == 'glint') {
          for (final c in Zone.current[#glintClients] as List) {
            if (c is _HttpClient) {
              adopt(c);
              flags['sawClients'] = true;
            }
          }
          rewrap();
          flags['uncovered'] = false;
          counts['sweeps'] = counts['sweeps']! + 1;
          return;
        }
        before(uri);
        if (flags['skip']!) return;
        missed();
        if (rulesAt(uri).isEmpty) return;
        if (flags['uncovered']! || !identical(HttpOverrides._global, box['scope'])) {
          flags['uncovered'] = true;
          refuse(uri, 'blocked', counts['customClients']! > 0 ? unreached() : 'the app replaced HttpOverrides, so glint cannot be sure it covers this client');
        }
        if (!identical(HttpOverrides.current, box['scope'])) {
          refuse(uri, 'zoned', 'it ran inside HttpOverrides.runZoned or runWithHttpOverrides, where glint cannot verify the client');
        }
        rewrap();
        box['expect'] = writesAt(uri) ? 'missed' : 'missedReads';
        scheduleMicrotask(missed);
      };
      _httpConnectionHook = box['hook'] as void Function(Uri);
    }
  }

  void release(String id) {
    for (final h in held.toList()) {
      if (h['rule'] != id) continue;
      (h['socket'] as Socket).destroy();
      held.remove(h);
    }
  }

  void restore() {
    if (!flags['installed']!) return;
    flags['installed'] = false;
    (box['timer'] as Timer?)?.cancel();
    for (final w in tracked) {
      final c = w.target;
      if (c == null) continue;
      final state = wraps[c]!;
      if (identical(c._findProxy, state['wrapper'])) c._findProxy = state['original'] as String Function(Uri)?;
      wraps[c] = null;
      for (final key in c._connectionTargets.keys.toList()) {
        if (!key.contains('.invalid:')) continue;
        final target = c._connectionTargets[key]!;
        target.close(false);
        if (!target.hasActive) c._connectionTargets.remove(key);
      }
    }
    tracked.clear();
    if (identical(HttpOverrides._global, box['scope'])) HttpOverrides.global = box['previous'] as HttpOverrides?;
    if (identical(_httpConnectionHook, box['hook'])) _httpConnectionHook = box['previousHook'] as void Function(Uri);
    box['scope'] = null;
    box['hook'] = null;
    box['server'] = null;
    flags['uncovered'] = false;
    for (final s in servers) {
      s.close(force: false);
    }
    servers.clear();
  }

  void remove(List<String> ids, String reason, String? by) {
    if (ids.isEmpty) return;
    for (final id in ids) {
      rules.remove(id);
      release(id);
      gone[id] = reason;
    }
    postEvent('glint.warp', {'removed': ids, 'reason': reason, 'by': by});
    if (rules.isEmpty) restore();
  }

  Future<void> forward(HttpRequest r, _HttpClient client) async {
    final upgrade = isWebSocket(r);
    final logging = HttpClient._enableTimelineLogging;
    Future<HttpClientRequest> opening;
    HttpClient._enableTimelineLogging = false;
    flags['skip'] = true;
    try {
      opening = client._openUrl(r.method, r.uri);
    } finally {
      flags['skip'] = false;
      HttpClient._enableTimelineLogging = logging;
    }
    HttpClientResponse s;
    try {
      final q = await opening;
      q.followRedirects = false;
      q.headers.removeAll('user-agent');
      q.headers.removeAll('accept-encoding');
      r.headers.forEach((name, values) {
        if (skipHeaders.contains(name) && name != 'host' && name != 'accept-encoding' && !(upgrade && (name == 'upgrade' || name == 'connection'))) return;
        q.headers.removeAll(name);
        for (final v in values) {
          q.headers.add(name, v);
        }
      });
      if (r.contentLength >= 0) q.contentLength = r.contentLength;
      await q.addStream(r);
      s = await q.close();
    } catch (e) {
      counts['passFailed'] = counts['passFailed']! + 1;
      box['passError'] = e.runtimeType.toString();
      rethrow;
    }
    if (upgrade && s.statusCode == HttpStatus.switchingProtocols) {
      r.response.statusCode = s.statusCode;
      r.response.reasonPhrase = s.reasonPhrase;
      s.headers.forEach((name, values) {
        for (final v in values) {
          r.response.headers.add(name, v);
        }
      });
      r.response.contentLength = 0;
      final down = await r.response.detachSocket();
      final up = await s.detachSocket();
      up.listen(down.add, onDone: down.destroy, onError: (e) => down.destroy(), cancelOnError: true);
      down.listen(up.add, onDone: up.destroy, onError: (e) => up.destroy(), cancelOnError: true);
      return;
    }
    final plain = s.compressionState == HttpClientResponseCompressionState.decompressed;
    r.response.statusCode = s.statusCode;
    r.response.reasonPhrase = s.reasonPhrase;
    s.headers.forEach((name, values) {
      if (skipHeaders.contains(name) || (plain && name == 'content-encoding')) return;
      for (final v in values) {
        r.response.headers.add(name, v);
      }
    });
    r.response.contentLength = plain ? -1 : s.contentLength;
    r.response.bufferOutput = false;
    await r.response.flush();
    await r.response.addStream(s);
    await r.response.close();
  }

  _HttpClient? clientFor(Uri uri, int? remotePort) {
    for (final w in tracked) {
      final c = w.target;
      if (c == null) continue;
      for (final entry in c._connectionTargets.entries) {
        if (!entry.key.contains('.invalid:')) continue;
        for (final connection in entry.value._active) {
          if (!connection.closed && connection._socket.port == remotePort) return c;
        }
      }
    }
    return null;
  }

  Future<void> serve(HttpRequest r) async {
    final method = r.method;
    final uri = r.uri;
    final localPort = r.connectionInfo?.remotePort;
    final serverPort = r.connectionInfo?.localPort ?? 0;
    final client = clientFor(uri, localPort);
    try {
      final upgrade = isWebSocket(r);
      if (!upgrade) r.response.persistentConnection = false;
      final rule = upgrade ? null : ruleFor(uri, method);
      if (rule != null && rule['expired'] == true) {
        counts['lapsed'] = counts['lapsed']! + 1;
        (await r.response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      if (rule == null) {
        if (client == null || (!isRead(method) && rulesAt(uri).isEmpty)) {
          (await r.response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
        await forward(r, client);
        return;
      }
      rule['hits'] = rule['hits'] + 1;
      final fault = rule['fault'];
      final status = rule['status'];
      final delay = rule['delayMs'] ?? 0;
      final action = fault != null ? 'fault:' + fault : status != null ? 'status:' + status.toString() : 'delay:' + delay.toString();
      final marker = rule['id'].toString() + ' ' + action;
      final forwarding = fault == null && status == null;
      if (!forwarding) await r.drain<void>();
      if (HttpClient.enableTimelineLogging) await mark(uri, localPort, serverPort, marker);
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
      if (forwarding) {
        if (client == null || !isRead(method)) {
          (await r.response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
        await forward(r, client);
        return;
      }
      if (fault == 'timeout') {
        held.add({'rule': rule['id'], 'socket': await r.response.detachSocket(writeHeaders: false)});
        return;
      }
      if (fault != null) {
        (await r.response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      final response = r.response;
      response.statusCode = status;
      (rule['headers'] as Map? ?? const {}).forEach((k, v) => response.headers.set(k, v));
      response.headers.set('x-glint-mock', marker);
      final body = rule['body'] == null ? <int>[] : base64.decode(rule['body']);
      response.contentLength = body.length;
      if (body.isNotEmpty) response.add(body);
      await response.close();
    } catch (e) {
      try {
        (await r.response.detachSocket(writeHeaders: false)).destroy();
      } catch (e2) {}
    }
  }

  Future<void> bind() async {
    for (var i = 0; i < 8; i++) {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, backlog: 1024);
      server.serverHeader = null;
      server.defaultResponseHeaders.clear();
      server.listen(serve, onError: (e) {});
      servers.add(server);
    }
    box['ports'] = [for (final s in servers) s.port];
    box['server'] = servers.first;
    flags['installed'] = true;
    takeOver();
    box['idle'] = 0;
    (box['timer'] as Timer?)?.cancel();
    box['timer'] = Timer.periodic(const Duration(seconds: 1), (t) {
      final expired = <String>[];
      for (final r in rules.values) {
        r['left'] = r['left'] - 1;
        if (r['left'] > 0) continue;
        if (r['expired'] == true || isRead(r['method'])) {
          expired.add(r['id']);
        } else {
          r['expired'] = true;
          r['left'] = __BLOCK__;
          release(r['id']);
        }
      }
      remove(expired, 'expired', null);
      if (rules.isEmpty) {
        box['idle'] = box['idle'] + 1;
        if (box['idle'] >= __LEASE__) restore();
      }
    });
  }

  Future<void> install() {
    if (flags['installed']!) return Future<void>.value();
    return (box['installing'] ??= bind().whenComplete(() {
      box['installing'] = null;
    })) as Future<void>;
  }

  Map<String, dynamic> view(Map<String, dynamic> r) => {
    for (final k in ['id', 'owner', 'method', 'url', 'status', 'fault', 'delayMs', 'hits']) k: r[k],
    'bodyBytes': r['body'] == null ? 0 : base64.decode(r['body']).length,
    'expired': r['expired'] == true,
  };

  handler.add((method, p) async {
    try {
      final op = p['op'];
      if (op == 'prepare') {
        await install();
        takeOver();
      } else if (op == 'add') {
        await install();
        takeOver();
        final rule = (jsonDecode(p['rule']!) as Map).cast<String, dynamic>();
        final key = keyOf(Uri.parse(rule['url']));
        rule['key'] = key;
        rule['left'] = __LEASE__;
        rule['expired'] = false;
        rule['hits'] = rule['hits'] ?? 0;
        for (final r in rules.values) {
          if (r['key'] == key && r['method'] == rule['method'] && r['owner'] != rule['owner'] && r['expired'] != true) {
            return ServiceExtensionResponse.error(ServiceExtensionResponse.extensionError, 'glint-taken ' + r['id']);
          }
        }
        final replaced = <String>[for (final r in rules.values) if (r['key'] == key && r['method'] == rule['method'] && r['id'] != rule['id']) r['id']];
        gone.remove(rule['id']);
        rules[rule['id']] = rule;
        box['idle'] = 0;
        remove(replaced, 'replaced', rule['owner']);
      } else if (op == 'renew') {
        for (final r in rules.values) {
          if (r['owner'] != p['owner']) continue;
          r['left'] = __LEASE__;
          r['expired'] = false;
        }
        if (flags['installed']!) takeOver();
      } else if (op == 'remove') {
        final id = p['id'];
        final owner = p['owner'];
        remove([for (final r in rules.values) if ((id == null || r['id'] == id) && (owner == null || r['owner'] == owner)) r['id']], 'removed', p['by']);
        if (rules.isEmpty) restore();
      }
      tracked.removeWhere((w) => w.target == null);
      return ServiceExtensionResponse.result(jsonEncode({
        'version': __VERSION__,
        'installed': flags['installed'],
        'uncovered': flags['uncovered'],
        'clients': tracked.length,
        'counts': counts,
        'passError': box['passError'],
        'logging': HttpClient.enableTimelineLogging,
        'gone': gone,
        'rules': [for (final r in rules.values) view(r)],
      }));
    } catch (e) {
      return ServiceExtensionResponse.error(ServiceExtensionResponse.extensionError, e.toString());
    }
  });
  return 'registered';
})()
""";
