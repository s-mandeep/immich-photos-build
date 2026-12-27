// Fork (mandeep/photos): pure decision logic for the iOS two-way mirror.
// Kept free of Flutter, Drift and PhotoKit so it can be unit tested.

/// What the mirror remembers about one phone asset that was linked to a server asset.
class MirrorPair {
  final String localId;
  final String remoteId;
  final String checksum;

  /// Last favourite value both sides agreed on.
  final bool favorite;

  const MirrorPair({required this.localId, required this.remoteId, required this.checksum, required this.favorite});

  MirrorPair copyWith({bool? favorite}) =>
      MirrorPair(localId: localId, remoteId: remoteId, checksum: checksum, favorite: favorite ?? this.favorite);

  Map<String, Object?> toJson() => {'r': remoteId, 'c': checksum, 'f': favorite};

  static MirrorPair? fromJson(String localId, Object? json) {
    if (json is! Map) {
      return null;
    }
    final remoteId = json['r'];
    final checksum = json['c'];
    final favorite = json['f'];
    if (remoteId is! String || checksum is! String || favorite is! bool) {
      return null;
    }
    return MirrorPair(localId: localId, remoteId: remoteId, checksum: checksum, favorite: favorite);
  }
}

/// A phone asset currently linked (same checksum) to one of the user's server assets.
class LinkedAsset {
  final String localId;
  final String remoteId;
  final String checksum;
  final bool localFavorite;
  final bool remoteFavorite;
  final bool remoteTrashed;

  const LinkedAsset({
    required this.localId,
    required this.remoteId,
    required this.checksum,
    required this.localFavorite,
    required this.remoteFavorite,
    required this.remoteTrashed,
  });
}

class MirrorPlan {
  /// Previously active, now trashed pairs eligible for live verification and review.
  final List<String> deleteOnPhone = [];

  /// Always empty since 11 Nov (Mandeep's rule: deleting in the native Photos app only frees phone storage;
  /// the server and HDD copies stay). Kept so callers and tests can assert it.
  final List<String> trashOnServer = [];

  /// Remote ids to favourite / unfavourite on the server.
  final List<String> serverFavorite = [];
  final List<String> serverUnfavorite = [];

  /// Local ids to favourite / unfavourite on the phone.
  final List<String> phoneFavorite = [];
  final List<String> phoneUnfavorite = [];

  /// The state to save once the plan has been applied (pairs keyed by local id).
  final Map<String, MirrorPair> nextState = {};

  bool get isEmpty =>
      deleteOnPhone.isEmpty &&
      trashOnServer.isEmpty &&
      serverFavorite.isEmpty &&
      serverUnfavorite.isEmpty &&
      phoneFavorite.isEmpty &&
      phoneUnfavorite.isEmpty;
}

class MirrorOptions {
  final bool serverDeletes;

  /// Ignored by the planner since 11 Nov: a phone-side disappearance never reaches the server.
  final bool phoneDeletes;
  final bool favorites;

  const MirrorOptions({this.serverDeletes = true, this.phoneDeletes = false, this.favorites = true});
}

/// Builds the plan.
///
/// [linked] - current phone/server links (phone asset still in the local DB, server asset still in the remote DB).
/// [previous] - the saved state from the last run, keyed by local id.
/// [localIdsInDb] - every local asset id currently in the local DB.
/// [localChecksums] - checksum per local id currently in the local DB (null when not hashed yet).
/// [remoteIdsInDb] - every server asset id of this user currently in the remote DB (trashed included).
/// [declined] - local ids the user already said "keep" for; never asked again.
MirrorPlan planMirror({
  required List<LinkedAsset> linked,
  required Map<String, MirrorPair> previous,
  required Set<String> localIdsInDb,
  required Map<String, String?> localChecksums,
  required Set<String> remoteIdsInDb,
  required Set<String> declined,
  MirrorOptions options = const MirrorOptions(),
}) {
  final plan = MirrorPlan();
  final counts = <String, int>{};
  final localCounts = <String, int>{};
  final remoteCounts = <String, int>{};
  for (final asset in linked) {
    counts[asset.checksum] = (counts[asset.checksum] ?? 0) + 1;
    localCounts[asset.localId] = (localCounts[asset.localId] ?? 0) + 1;
    remoteCounts[asset.remoteId] = (remoteCounts[asset.remoteId] ?? 0) + 1;
  }
  final linkedByLocal = {
    for (final asset in linked)
      if (asset.checksum.isNotEmpty &&
          counts[asset.checksum] == 1 &&
          localCounts[asset.localId] == 1 &&
          remoteCounts[asset.remoteId] == 1 &&
          localIdsInDb.contains(asset.localId) &&
          localChecksums[asset.localId] == asset.checksum &&
          remoteIdsInDb.contains(asset.remoteId))
        asset.localId: asset,
  };

  // 1. Pairs we knew about last time that are no longer linked.
  for (final pair in previous.values) {
    if (linkedByLocal.containsKey(pair.localId)) {
      continue;
    }
    final localPresent = localIdsInDb.contains(pair.localId);
    final remotePresent = remoteIdsInDb.contains(pair.remoteId);

    if (!localPresent && remotePresent) {
      // Deleted in the native Photos app: only frees phone storage. The server copy stays; forget the pair.
      continue;
    }

    if (localPresent && !remotePresent) {
      // A partial/reset index looks exactly like a permanent deletion. Never
      // delete on absence, and keep a tombstone against accidental re-upload.
      final checksum = localChecksums[pair.localId];
      if (checksum == pair.checksum) {
        plan.nextState[pair.localId] = pair;
      }
      continue;
    }
    // Both gone, or both present but unlinked (edited photo, new checksum): forget the pair.
  }

  // 2. Current links.
  for (final asset in linkedByLocal.values) {
    final prior = previous[asset.localId];
    final old = prior != null && prior.remoteId == asset.remoteId && prior.checksum == asset.checksum ? prior : null;
    if (asset.remoteTrashed) {
      if (old == null) {
        continue;
      } // a first sighting in trash never establishes an active pair
      if (options.serverDeletes && !declined.contains(asset.localId)) {
        plan.deleteOnPhone.add(asset.localId);
      }
      plan.nextState[asset.localId] = old;
      continue;
    }

    bool agreed;
    if (!options.favorites) {
      // Do not pretend a disagreement has been resolved while the feature is off.
      if (old == null && asset.localFavorite != asset.remoteFavorite) {
        continue;
      }
      agreed = old?.favorite ?? asset.localFavorite;
    } else if (old == null) {
      // First time we see this pair: a favourite on either side wins.
      agreed = asset.localFavorite || asset.remoteFavorite;
      _push(plan, asset, agreed);
    } else {
      final phoneChanged = asset.localFavorite != old.favorite;
      final serverChanged = asset.remoteFavorite != old.favorite;
      if (phoneChanged) {
        // Phone change wins when both changed (we cannot tell which was later; the phone is in hand).
        agreed = asset.localFavorite;
      } else if (serverChanged) {
        agreed = asset.remoteFavorite;
      } else {
        agreed = old.favorite;
      }
      _push(plan, asset, agreed);
    }

    plan.nextState[asset.localId] = MirrorPair(
      localId: asset.localId,
      remoteId: asset.remoteId,
      checksum: asset.checksum,
      favorite: agreed,
    );
  }

  return plan;
}

void _push(MirrorPlan plan, LinkedAsset asset, bool agreed) {
  if (asset.remoteFavorite != agreed) {
    (agreed ? plan.serverFavorite : plan.serverUnfavorite).add(asset.remoteId);
  }
  if (asset.localFavorite != agreed) {
    (agreed ? plan.phoneFavorite : plan.phoneUnfavorite).add(asset.localId);
  }
}

/// Start of the current year in local time, for the "only this year" shortcut.
DateTime startOfYear(DateTime now) => DateTime(now.year);
