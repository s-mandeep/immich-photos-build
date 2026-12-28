// photos-v5. Pure policies used by the real runner and by the disposable-fixture tests.
import 'dart:convert';
import 'dart:math';

const v5MiB = 1024 * 1024;
const v5BatchBytes = 96 * v5MiB;
const v5MediaLimit = 20;
const v5MembershipLimit = 80;
const v5AlbumLimit = 8;
const v5FavoriteLimit = 20;
const v5DeleteLimit = 5;

/// Reserve space below the 88% guard using *available* space, not total
/// filesystem size, which may include reserved blocks. Unknown is not zero.
class UploadSpace {
  final int? freePhone;
  final int? freeServer;
  final int? usedServer;
  final String? storageError;

  const UploadSpace({required this.freePhone, required this.freeServer, required this.usedServer, this.storageError});

  bool get phoneKnown => (freePhone ?? 0) > 0;
  int? get headroom {
    final used = usedServer;
    final free = freeServer;
    if (free == null || used == null || free < 0 || used < 0 || storageError != null) {
      return null;
    }
    return max(0, (free + used) * 86 ~/ 100 - used - 64 * v5MiB);
  }

  // Only the generated card (also capped at export) may use the unknown-phone
  // exception. No upload, not even that card, can waive the server guard.
  int limit({bool testCard = false, int queued = 0}) {
    final server = headroom;
    if (server == null || queued < 0) {
      return 0;
    }
    final phone = phoneKnown ? (freePhone! - 512 * v5MiB) ~/ 4 : (testCard ? v5MiB : 0);
    return max(0, min(testCard ? v5MiB : v5BatchBytes, min(server - queued, phone)));
  }

  static String _size(int? bytes) => bytes == null ? 'unknown' : '${(bytes / v5MiB).toStringAsFixed(1)} MiB ($bytes B)';

  String get figures =>
      'Phone free: ${_size(phoneKnown ? freePhone : null)}. '
      'Server free: ${_size(freeServer)}; used: ${_size(usedServer)}; safe headroom: ${_size(headroom)}.';

  String? hold({required int bytes, bool testCard = false, int queued = 0}) {
    final reason = switch (true) {
      _ when headroom == null => storageError ?? 'Server storage reading missing or invalid',
      _ when queued < 0 => 'Could not verify the size of pending uploads',
      _ when bytes <= 0 => 'Upload size unavailable',
      _ when headroom! - queued < bytes => 'Server space guard: keep 64 MiB below 86% usage',
      _ when !testCard && !phoneKnown => 'Phone storage unknown; only a test card is allowed',
      _ when bytes > (testCard ? v5MiB : v5BatchBytes) => 'File exceeds the ${testCard ? 1 : 96} MiB limit',
      _ when bytes > limit(testCard: testCard, queued: queued) =>
        'Phone space guard: keep 512 MiB free plus room for temporary copies',
      _ => null,
    };
    if (reason == null) {
      return null;
    }
    return '$reason. $figures Required: ${_size(bytes)}.${queued > 0 ? ' Already queued: ${_size(queued)}.' : ''}';
  }
}

int v5ByteLimit({required int? freePhone, required int freeServer, required int usedServer}) =>
    UploadSpace(freePhone: freePhone, freeServer: freeServer, usedServer: usedServer).limit();

/// A tap is a finite batch. Failed attempts and both parts of a Live Photo consume
/// the budget too. There is no implicit refill or oversized-first-file exception.
class V5Budget {
  int bytesLeft;
  int attemptsLeft = v5MediaLimit;
  V5Budget(int bytes) : bytesLeft = bytes.clamp(0, v5BatchBytes);
  bool get full => attemptsLeft == 0 || bytesLeft == 0;
  bool takeAttempt() {
    if (full) {
      return false;
    }
    attemptsLeft--;
    return true;
  }

  bool reserve(int primary, [int? motion]) {
    if (primary <= 0 || (motion != null && motion <= 0)) {
      return false;
    }
    final total = primary + (motion ?? 0);
    if (total > bytesLeft) {
      return false;
    }
    bytesLeft -= total;
    return true;
  }
}

DateTime v5Cutoff(DateTime now, int savedMs) {
  if (savedMs > 0) {
    return DateTime.fromMillisecondsSinceEpoch(savedMs);
  }
  return DateTime(now.year, now.month, now.day - 14);
}

/// Never confuse a local DB row, an HTTP 404 or a missing pair with evidence of a delete.
typedef V5Pair = ({String local, String remote, String checksum});
typedef V5Remote = ({String owner, String id, String checksum, bool trashed, bool eligible});
typedef V5Local = ({String id, String checksum, int modifiedMs, bool deletable});

enum V5Removal { held, declined, cancelled, removed }

typedef V5Review = ({V5Removal status, String reason, V5Proof? verified});

bool validContentDigest(String value) {
  try {
    return value.isNotEmpty && base64Decode(value).length == 20 && base64Encode(base64Decode(value)) == value;
  } on FormatException {
    return false;
  }
}

bool _validPairs(List<V5Pair> pairs) =>
    pairs.isNotEmpty &&
    pairs.length <= v5DeleteLimit &&
    pairs.every((p) => p.local.isNotEmpty && p.remote.isNotEmpty && validContentDigest(p.checksum)) &&
    pairs.map((p) => p.local).toSet().length == pairs.length &&
    pairs.map((p) => p.remote).toSet().length == pairs.length &&
    pairs.map((p) => p.checksum).toSet().length == pairs.length;

bool _exactIds(Iterable<String> ids, List<V5Pair> pairs) =>
    ids.length == pairs.length && ids.toSet().containsAll(pairs.map((p) => p.local));

/// Written only for the exact successful PhotoKit transaction, not when the
/// dialog opens. Keep this in the same atomic store row as the original proof.
class V5Receipt {
  final List<V5Pair> pairs;
  final Map<String, int> modified;
  final List<String> acknowledged;
  V5Receipt._(List<V5Pair> pairs, Map<String, int> modified, List<String> acknowledged)
    : pairs = List.unmodifiable(pairs),
      modified = Map.unmodifiable(modified),
      acknowledged = List.unmodifiable(acknowledged);

  bool _validFor(V5Proof proof) =>
      proof.remote != null &&
      _validPairs(pairs) &&
      (proof.passed || pairs.length == 1 && pairs.single == proof.pair) &&
      _exactIds(acknowledged, pairs) &&
      _exactIds(modified.keys, pairs);

  String _binding(String scope) => jsonEncode([
    scope,
    for (final p in pairs) [p.local, p.remote, p.checksum, modified[p.local]],
  ]);

  Map<String, Object> _encode(String scope) => {
    'scope': _binding(scope),
    'pairs': [
      for (final p in pairs) [p.local, p.remote, p.checksum],
    ],
    'modified': modified,
    'acknowledged': acknowledged,
  };

  static V5Receipt _read(Map<String, dynamic> data, V5Proof proof) {
    if ((data['pairs'] as List).cast<List>().any((p) => p.length != 3)) {
      throw const FormatException('Incomplete pair');
    }
    final receipt = V5Receipt._(
      [
        for (final p in (data['pairs'] as List).cast<List>())
          (local: p[0] as String, remote: p[1] as String, checksum: p[2] as String),
      ],
      Map<String, int>.from(data['modified'] as Map),
      List<String>.from(data['acknowledged'] as List),
    );
    if (!receipt._validFor(proof) || data['scope'] != receipt._binding(proof._scope)) {
      throw const FormatException('Incomplete removal receipt');
    }
    return receipt;
  }
}

/// A build-7 uploaded card without a receipt remains an uploaded card. A
/// pending ordinary removal retains its *already passed* gate, never grants one.
class V5Proof {
  final String owner;
  final String endpoint;
  final String local;
  final String name;
  final String checksum;
  final String? remote;
  final bool passed;
  final V5Receipt? pending;
  const V5Proof._(
    this.owner,
    this.endpoint,
    this.local,
    this.name,
    this.checksum,
    this.remote,
    this.passed, [
    this.pending,
  ]);

  factory V5Proof.fixture({
    required String owner,
    required String endpoint,
    required String local,
    required String name,
    required String checksum,
  }) {
    if (owner.isEmpty ||
        endpoint.isEmpty ||
        local.isEmpty ||
        !validContentDigest(checksum) ||
        !RegExp(r'^IMMICH-V5-TEST-[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\.png$').hasMatch(name)) {
      throw const FormatException('Not a v5 test card');
    }
    return V5Proof._(owner, endpoint, local, name, checksum, null, false);
  }

  V5Proof uploaded(V5Remote item) {
    if (item.id.isEmpty ||
        item.owner != owner ||
        item.checksum != checksum ||
        !item.eligible ||
        item.trashed ||
        remote != null) {
      throw StateError('Test upload was not verified');
    }
    return V5Proof._(owner, endpoint, local, name, checksum, item.id, false);
  }

  V5Pair get pair => (local: local, remote: remote!, checksum: checksum);
  String get _scope => jsonEncode([owner, endpoint, local, name, checksum, remote, passed]);

  V5Proof closeUnverifiedReview() {
    if (!passed || pending == null) {
      throw StateError('Only an ordinary review can be closed');
    }
    return V5Proof._(owner, endpoint, local, name, checksum, remote, passed);
  }

  String encode() => jsonEncode({
    'v': pending == null ? 5 : 8,
    'owner': owner,
    'endpoint': endpoint,
    'local': local,
    'name': name,
    'checksum': checksum,
    'remote': remote,
    'removed': passed,
    if (pending != null) 'receipt': pending!._encode(_scope),
  });

  static V5Proof? read(String? raw, String owner, String endpoint) {
    if (raw == null || raw.isEmpty) {
      return null;
    }
    try {
      final x = jsonDecode(raw) as Map<String, dynamic>;
      if ((x['v'] != 5 && x['v'] != 8) ||
          x['owner'] != owner ||
          x['endpoint'] != endpoint ||
          x['removed'] is! bool ||
          (x['v'] == 8) != x.containsKey('receipt')) {
        return null;
      }
      final p = V5Proof.fixture(
        owner: owner,
        endpoint: endpoint,
        local: x['local'] as String,
        name: x['name'] as String,
        checksum: x['checksum'] as String,
      );
      final remote = x['remote'] as String?;
      if (remote == null || remote.isEmpty) {
        return x['v'] == 5 && x['removed'] == false ? p : null;
      }
      final base = V5Proof._(owner, endpoint, p.local, p.name, p.checksum, remote, x['removed'] as bool);
      if (x['v'] == 5) {
        return base;
      }
      final receipt = V5Receipt._read(x['receipt'] as Map<String, dynamic>, base);
      return V5Proof._(owner, endpoint, p.local, p.name, p.checksum, remote, base.passed, receipt);
    } catch (_) {
      return null;
    }
  }
}

/// Only the non-pending branch can ask for an iOS change. Reopening a pending
/// review cannot call confirm, readPhone or remove, even for a still visible id.
Future<V5Review> checkedPhoneRemoval({
  required V5Proof proof,
  required List<V5Pair> pairs,
  required bool Function() current,
  required Future<bool> Function() fullAccess,
  required Future<void> Function() refreshAuthority,
  required Future<V5Remote?> Function(String) readServer,
  required Future<V5Local?> Function(String) readPhone,
  required Future<bool?> Function() confirm,
  required Future<List<String>?> Function(List<String>, Map<String, int>) remove,
  required Future<void> Function(V5Proof) savePending,
  required Future<Map<String, bool>?> Function(List<String>) presence,
  Future<void> Function(Duration) wait = Future<void>.delayed,
}) async {
  V5Review hold(String reason) => (status: V5Removal.held, reason: reason, verified: null);
  const paused = 'Paused, stopped or account changed. Return to the same account in the foreground.';
  const permission = 'Full Photos access not confirmed. Limited access cannot verify a removal.';
  const unknown = 'Photos did not return a complete presence check.';
  if (!_validPairs(pairs) ||
      proof.remote == null ||
      !proof.passed && (pairs.length != 1 || pairs.single != proof.pair)) {
    return hold('Invalid or ambiguous review. Nothing requested.');
  }
  final pending = proof.pending;
  if (pending != null &&
      (pending.pairs.length != pairs.length || pairs.asMap().entries.any((e) => pending.pairs[e.key] != e.value))) {
    return hold('Pending receipt does not match this selection.');
  }
  final ids = List<String>.unmodifiable(pairs.map((p) => p.local));
  final modifications = <String, int>{};
  Future<String?> access() async {
    if (!current()) {
      return paused;
    }
    if (!await fullAccess()) {
      return permission;
    }
    return current() ? null : paused;
  }

  Future<String?> verified({required bool checkPhone}) async {
    final blocked = await access();
    if (blocked != null) {
      return blocked;
    }
    await refreshAuthority();
    for (final p in pairs) {
      if (!current()) {
        return paused;
      }
      if (checkPhone) {
        final phone = await readPhone(p.local);
        if (phone == null ||
            phone.id != p.local ||
            !phone.deletable ||
            phone.checksum != p.checksum ||
            modifications.putIfAbsent(p.local, () => phone.modifiedMs) != phone.modifiedMs) {
          return 'Phone original missing, changed, protected or unavailable. No phone removal requested.';
        }
        if (!current()) {
          return paused;
        }
      }
      final server = await readServer(p.remote);
      if (server == null ||
          !server.eligible ||
          server.owner != proof.owner ||
          server.id != p.remote ||
          server.checksum != p.checksum) {
        return 'Server original missing, changed or no longer eligible.';
      }
      if (!server.trashed) {
        return 'Server copy restored or not in Trash.';
      }
    }
    return access();
  }

  if (pending == null) {
    final before = await verified(checkPhone: true);
    if (before != null) {
      return hold(before);
    }
    final accepted = await confirm();
    if (accepted == null) {
      return (status: V5Removal.cancelled, reason: 'Review cancelled. No phone removal requested.', verified: null);
    }
    if (!accepted) {
      return (status: V5Removal.declined, reason: 'Kept on iPhone.', verified: null);
    }
    final after = await verified(checkPhone: true);
    if (after != null) {
      return hold(after);
    }
    if (!current()) {
      return hold(paused);
    }
    final deleted = await remove(ids, Map.unmodifiable(modifications));
    if (deleted == null || deleted.isEmpty) {
      return (status: V5Removal.cancelled, reason: 'iOS cancelled or returned no removal receipt.', verified: null);
    }
    final receipt = V5Receipt._(pairs, modifications, deleted);
    if (!receipt._validFor(proof)) {
      return hold('iOS returned an incomplete or mismatched receipt. Check Photos.');
    }
    // The native prompt may make the app inactive or trigger cancellation. Save
    // the acknowledgement first. It permits no upload and no further removal.
    await savePending(
      V5Proof._(
        proof.owner,
        proof.endpoint,
        proof.local,
        proof.name,
        proof.checksum,
        proof.remote,
        proof.passed,
        receipt,
      ),
    );
  }

  // Require two fresh, consecutive explicit negatives for every requested id.
  // A visible id resets the streak. No retry on an error or loss of authority.
  var clear = 0;
  for (final delay in const [0, 200, 350, 650, 1100, 1600]) {
    if (delay != 0) {
      await wait(Duration(milliseconds: delay));
    }
    final blocked = await access();
    if (blocked != null) {
      return hold(blocked);
    }
    final found = await presence(ids);
    final lost = await access();
    if (lost != null) {
      return hold(lost);
    }
    if (found == null || !_exactIds(found.keys, pairs)) {
      return hold(unknown);
    }
    clear = found.values.any((value) => value) ? 0 : clear + 1;
    if (clear < 2) {
      continue;
    }
    final problem = await verified(checkPhone: false);
    if (problem != null) {
      return hold(problem);
    }
    if (!current()) {
      return hold(paused);
    }
    return (
      status: V5Removal.removed,
      reason: 'iOS receipt, removal and server Trash verified.',
      verified: V5Proof._(proof.owner, proof.endpoint, proof.local, proof.name, proof.checksum, proof.remote, true),
    );
  }
  return hold('Photos still shows a reviewed item or has not confirmed its absence twice.');
}
