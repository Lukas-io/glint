/// One `http_bodies` row joined to its request, as eviction sees it.
typedef BodyRef = ({
  int rowid,
  int sessionId,
  String vmId,
  String which,
  int? blobId,
  int size,
  int startUs,
  String endpoint,
});

/// One stored body and every row that points at it; deleting all [refs] frees [size].
class BodyUnit {
  BodyUnit(this.size);

  final int size;
  final List<BodyRef> refs = [];
  BodyRef get newest => refs.reduce((a, b) => a.startUs >= b.startUs ? a : b);
}

/// Requests per endpoint whose bodies the size cap takes only when nothing else is left.
const int keptPerEndpoint = 3;

/// The bodies the cap may remove, by the endpoint of their newest use, oldest first, without [protectedSessionIds] and the newest [keep] other requests per endpoint.
Map<String, List<BodyUnit>> evictableBodies(Iterable<BodyRef> refs, Set<int> protectedSessionIds,
    {int keep = keptPerEndpoint}) {
  final units = <Object, BodyUnit>{};
  final requests = <String, Map<(int, String), int>>{};
  for (final ref in refs) {
    units.putIfAbsent(ref.blobId ?? (ref.rowid,), () => BodyUnit(ref.size)).refs.add(ref);
    if (!protectedSessionIds.contains(ref.sessionId)) {
      requests.putIfAbsent(ref.endpoint, () => {})[(ref.sessionId, ref.vmId)] = ref.startUs;
    }
  }
  final kept = <(int, String)>{
    for (final times in requests.values)
      ...(times.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).take(keep).map((e) => e.key),
  };
  final byEndpoint = <String, List<BodyUnit>>{};
  for (final unit in units.values) {
    final pinned = unit.refs.any(
      (r) => protectedSessionIds.contains(r.sessionId) || kept.contains((r.sessionId, r.vmId)),
    );
    if (!pinned) byEndpoint.putIfAbsent(unit.newest.endpoint, () => []).add(unit);
  }
  for (final list in byEndpoint.values) {
    list.sort((a, b) => a.newest.startUs.compareTo(b.newest.startUs));
  }
  return byEndpoint;
}

/// Takes the oldest bodies of whichever endpoint holds most, down to the runner-up, until [targetBytes] are freed.
List<BodyUnit> pickEvictions(Map<String, List<BodyUnit>> byEndpoint, int targetBytes) {
  final held = {
    for (final e in byEndpoint.entries) e.key: e.value.fold(0, (sum, unit) => sum + unit.size),
  };
  final next = {for (final endpoint in byEndpoint.keys) endpoint: 0};
  final picked = <BodyUnit>[];
  var freed = 0;
  while (freed < targetBytes && held.isNotEmpty) {
    var largest = held.keys.first;
    var runnerUp = 0;
    for (final e in held.entries.skip(1)) {
      if (e.value > held[largest]!) {
        runnerUp = held[largest]!;
        largest = e.key;
      } else if (e.value > runnerUp) {
        runnerUp = e.value;
      }
    }
    final units = byEndpoint[largest]!;
    do {
      final unit = units[next[largest]!];
      next[largest] = next[largest]! + 1;
      picked.add(unit);
      freed += unit.size;
      held[largest] = held[largest]! - unit.size;
    } while (freed < targetBytes && next[largest]! < units.length && held[largest]! > runnerUp);
    if (next[largest]! >= units.length) held.remove(largest);
  }
  return picked;
}
