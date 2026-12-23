import 'dart:async';
import 'dart:convert';

import 'package:vm_service/vm_service.dart';

import 'warp_rule.dart';
import 'warp_source.dart';

/// Why a call to the in-app interceptor failed.
enum WarpFailure {
  /// The VM has no app isolate that uses dart:io HTTP.
  noIsolate,

  /// The VM refused the install or adoption, as an AOT build or different SDK internals do.
  installFailed,

  /// The VM did not answer in time.
  unresponsive,

  /// The interceptor answered with an error.
  rejected,

  /// Another process's live rule holds the method and endpoint; the detail is that rule's id.
  taken,
}

/// A failed call to the in-app interceptor.
class WarpException implements Exception {
  WarpException(this.failure, this.detail);
  final WarpFailure failure;
  final String detail;

  @override
  String toString() => detail;
}

/// What the interceptor reports about itself.
class WarpState {
  WarpState(this.json);

  /// The state of an app that has no interceptor.
  WarpState.none() : json = const {};

  final Map<String, Object?> json;

  bool get installed => json['installed'] == true;
  bool get uncovered => json['uncovered'] == true;
  int get clients => json['clients'] as int? ?? 0;
  int count(String name) => ((json['counts'] as Map?)?[name] as int?) ?? 0;

  /// Whether the app records its HTTP, without which nothing is captured or marked.
  bool get logging => json['logging'] != false;

  /// Kind of the last error on a request passed through to the server.
  String? get passError => json['passError'] as String?;

  /// How long the heap walk of an adoption took, zero for other calls.
  int get sweepMs => json['sweepMs'] as int? ?? 0;

  /// Why each rule that left the app did so: `removed`, `replaced` or `expired`.
  Map<String, String> get gone => (json['gone'] as Map?)?.cast<String, String>() ?? const {};

  List<Map<String, Object?>> get rules =>
      ((json['rules'] as List?) ?? const []).cast<Map>().map((m) => m.cast<String, Object?>()).toList();
}

/// Installs and drives the HTTP interceptor inside one app isolate.
class WarpClient {
  WarpClient(this.service, this.isolateId);

  final VmService service;
  final String isolateId;

  /// Longest one VM call may take.
  static const callTimeout = Duration(seconds: 8);

  /// The isolate that runs the app's HTTP: the one named main that records the HTTP profile, else the first that does.
  static Future<String?> appIsolate(VmService service) async {
    final vm = await service.getVM().timeout(callTimeout);
    String? first;
    for (final ref in vm.isolates ?? const <IsolateRef>[]) {
      final id = ref.id;
      if (id == null) continue;
      final isolate = await service.getIsolate(id).timeout(callTimeout);
      if (!(isolate.extensionRPCs ?? const []).contains('ext.dart.io.getHttpProfile')) continue;
      if (isolate.name == 'main') return id;
      first ??= id;
    }
    return first;
  }

  /// Whether the interceptor's extension is registered in the isolate.
  Future<bool> isRegistered() async {
    final isolate = await service.getIsolate(isolateId).timeout(callTimeout);
    return (isolate.extensionRPCs ?? const []).contains(warpExtension);
  }

  Future<Library> _httpLibrary() async {
    final isolate = await service.getIsolate(isolateId).timeout(callTimeout);
    final ref = (isolate.libraries ?? const <LibraryRef>[]).where((l) => l.uri == 'dart:_http').firstOrNull;
    if (ref?.id == null) throw WarpException(WarpFailure.installFailed, 'The isolate has not loaded dart:io HTTP.');
    final library = await service.getObject(isolateId, ref!.id!).timeout(callTimeout);
    if (library is! Library) throw WarpException(WarpFailure.installFailed, 'The VM did not describe dart:_http.');
    return library;
  }

  Future<void> _evaluate(String targetId, String source, {Map<String, String>? scope}) async {
    final Response result;
    try {
      result = await service.evaluate(isolateId, targetId, source, scope: scope).timeout(callTimeout);
    } on TimeoutException {
      throw WarpException(WarpFailure.unresponsive, 'The VM did not answer within ${callTimeout.inSeconds}s.');
    } on RPCError catch (e) {
      throw WarpException(WarpFailure.installFailed, _evalProblem(e));
    }
    if (result is ErrorRef) throw WarpException(WarpFailure.installFailed, result.message ?? 'evaluation failed');
    if (result is Sentinel) throw WarpException(WarpFailure.installFailed, 'The isolate went away during the call.');
  }

  /// Registers the extension when it is missing; nothing in the app changes until a rule is added.
  Future<void> register() async {
    if (await isRegistered()) {
      final held = (await call('list')).json['version'];
      if (held == warpVersion) return;
      throw WarpException(
          WarpFailure.installFailed,
          'The app holds interceptor version $held and this glint needs $warpVersion. '
          'Hot restart the app, then retry.');
    }
    final library = await _httpLibrary();
    try {
      await _evaluate(library.id!, warpInstallSource);
    } on WarpException {
      if (!await isRegistered()) rethrow;
    }
  }

  /// Hands every live `HttpClient` to the interceptor; it walks the app's heap and pauses the app, so call it sparingly.
  Future<WarpState> adoptClients() async {
    final library = await _httpLibrary();
    final cls = (library.classes ?? const <ClassRef>[]).where((c) => c.name == '_HttpClient').firstOrNull;
    if (cls?.id == null) throw WarpException(WarpFailure.installFailed, 'dart:_http has no _HttpClient class.');
    final sweeps = (await call('prepare')).count('sweeps');
    final walk = Stopwatch()..start();
    final list = await service.getInstancesAsList(isolateId, cls!.id!).timeout(callTimeout);
    final sweepMs = walk.elapsedMilliseconds;
    await _evaluate(library.id!, warpAdoptSource, scope: {'clients': list.id!});
    final state = await call('list');
    if (state.count('sweeps') <= sweeps) {
      throw WarpException(WarpFailure.installFailed, 'The app did not run the adoption of its HTTP clients.');
    }
    return WarpState({...state.json, 'sweepMs': sweepMs});
  }

  /// Calls one interceptor operation and returns its state.
  Future<WarpState> call(String op, [Map<String, String> args = const {}]) async {
    try {
      final response = await service
          .callServiceExtension(warpExtension, isolateId: isolateId, args: {'op': op, ...args}).timeout(callTimeout);
      return WarpState(response.json ?? const {});
    } on TimeoutException {
      throw WarpException(WarpFailure.unresponsive, 'The app did not answer within ${callTimeout.inSeconds}s.');
    } on RPCError catch (e) {
      final details = '${e.message} ${e.data?['details'] ?? ''}'.trim();
      final taken = RegExp(r'glint-taken ([\w-]+)').firstMatch(details);
      if (taken != null) throw WarpException(WarpFailure.taken, taken[1]!);
      throw WarpException(WarpFailure.rejected, details);
    }
  }

  /// Adds [rule], replacing any rule on the same method and endpoint.
  Future<WarpState> add(WarpRule rule, {int hits = 0}) => call('add', {'rule': jsonEncode(rule.toWire(hits: hits))});

  /// Keeps [owner]'s rules alive for another lease.
  Future<WarpState> renew(String owner) => call('renew', {'owner': owner});

  /// Removes the rule [id], or every rule of [owner], or every rule when both are null; [by] names who asked.
  Future<WarpState> remove({String? id, String? owner, required String by}) =>
      call('remove', {'by': by, if (id != null) 'id': id, if (owner != null) 'owner': owner});
}

String _evalProblem(RPCError e) {
  final details = '${e.data?['details'] ?? ''}';
  final first = details.split('\n').where((l) => l.contains('Error:')).take(3).join(' ');
  return first.isEmpty ? e.message : '${e.message}: $first';
}
