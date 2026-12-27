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

/// The only server-to-phone path. A fresh, complete, exact set is required on both
/// sides *after* user approval as well as before. One bad pair holds the entire batch.
Future<V5Removal> checkedPhoneRemoval({
  required String owner,
  required List<V5Pair> pairs,
  required bool Function() current,
  required Future<bool> Function() fullAccess,
  required Future<V5Remote?> Function(String) readServer,
  required Future<V5Local?> Function(String) readPhone,
  required Future<bool?> Function() confirm,
  required Future<List<String>> Function(List<String>) remove,
  required Future<Set<String>> Function(List<String>) existing,
}) async {
  if (owner.isEmpty ||
      pairs.isEmpty ||
      pairs.length > v5DeleteLimit ||
      pairs.map((p) => p.local).toSet().length != pairs.length ||
      pairs.map((p) => p.remote).toSet().length != pairs.length ||
      pairs.map((p) => p.checksum).toSet().length != pairs.length) {
    return V5Removal.held;
  }
  final modifications = <String, int>{};
  Future<bool> verified() async {
    if (!current() || !await fullAccess()) {
      return false;
    }
    for (final p in pairs) {
      if (p.local.isEmpty || p.remote.isEmpty || !validContentDigest(p.checksum) || !current()) {
        return false;
      }
      final phone = await readPhone(p.local);
      if (phone == null ||
          phone.id != p.local ||
          phone.checksum != p.checksum ||
          !phone.deletable ||
          modifications.putIfAbsent(p.local, () => phone.modifiedMs) != phone.modifiedMs ||
          !current()) {
        return false;
      }
      final server = await readServer(p.remote);
      if (server == null ||
          !server.eligible ||
          server.owner != owner ||
          server.id != p.remote ||
          !server.trashed ||
          server.checksum != p.checksum) {
        return false;
      }
    }
    return current() && await fullAccess() && current();
  }

  if (!await verified()) {
    return V5Removal.held;
  }
  final accepted = await confirm();
  if (accepted == null) {
    return V5Removal.cancelled;
  }
  if (!accepted) {
    return V5Removal.declined;
  }
  if (!await verified()) {
    return V5Removal.held;
  }
  final ids = pairs.map((p) => p.local).toList(growable: false);
  final deleted = await remove(ids);
  if (deleted.length != ids.length || !deleted.toSet().containsAll(ids) || !current()) {
    return V5Removal.cancelled;
  }
  if (!await fullAccess() || (await existing(ids)).isNotEmpty || !current() || !await fullAccess()) {
    return V5Removal.held;
  }
  return V5Removal.removed;
}

bool validContentDigest(String value) {
  try {
    return value.isNotEmpty && base64Decode(value).length == 20 && base64Encode(base64Decode(value)) == value;
  } on FormatException {
    return false;
  }
}

/// Persist the generated canary before uploading. Only an observed, acknowledged
/// PhotoKit removal of that exact canary can be promoted to a passed proof.
class V5Proof {
  final String owner;
  final String endpoint;
  final String local;
  final String name;
  final String checksum;
  final String? remote;
  final bool passed;
  const V5Proof._(this.owner, this.endpoint, this.local, this.name, this.checksum, this.remote, this.passed);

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

  V5Proof finish(V5Removal result, V5Remote? after) {
    if (result != V5Removal.removed ||
        after == null ||
        !after.eligible ||
        !after.trashed ||
        after.id != remote ||
        after.owner != owner ||
        after.checksum != checksum ||
        remote == null) {
      return this;
    }
    return V5Proof._(owner, endpoint, local, name, checksum, remote, true);
  }

  String encode() => jsonEncode({
    'v': 5,
    'owner': owner,
    'endpoint': endpoint,
    'local': local,
    'name': name,
    'checksum': checksum,
    'remote': remote,
    'removed': passed,
  });

  static V5Proof? read(String? raw, String owner, String endpoint) {
    if (raw == null || raw.isEmpty) {
      return null;
    }
    try {
      final x = jsonDecode(raw) as Map<String, dynamic>;
      if (x['v'] != 5 || x['owner'] != owner || x['endpoint'] != endpoint) {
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
        return x['removed'] == false ? p : null;
      }
      return V5Proof._(owner, endpoint, p.local, p.name, p.checksum, remote, x['removed'] == true);
    } catch (_) {
      return null;
    }
  }
}
