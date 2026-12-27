part of 'v5_sync.service.dart';

/// A v4 metadata-join is not a v5 deletion receipt. Start a separate baseline
/// per account/server and remember only live, unambiguous pairs. A failed load
/// never turns an absent row into a delete or overwrites a corrupt state file.
class _MirrorState {
  final File file;
  final String endpoint;
  final Map<String, MirrorPair> pairs;
  final Set<String> declined;
  _MirrorState(this.file, this.endpoint, this.pairs, this.declined);

  static Future<_MirrorState> load(String owner, String endpoint) async {
    final root = await getApplicationSupportDirectory();
    final file = File(path.join(root.path, 'v5_mirror_${Uri.encodeComponent(owner)}.json'));
    final state = _MirrorState(file, endpoint, {}, {});
    if (!file.existsSync()) {
      return state;
    }
    final data = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if (data['endpoint'] != endpoint) {
      return state;
    }
    for (final entry in (data['pairs'] as Map<String, dynamic>).entries) {
      final pair = MirrorPair.fromJson(entry.key, entry.value);
      if (pair == null || !validContentDigest(pair.checksum)) {
        throw const _Hold('Unreadable pair history; no sync.');
      }
      state.pairs[entry.key] = pair;
    }
    state.declined.addAll((data['declined'] as List).cast<String>());
    return state;
  }

  Future<void> save() async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'endpoint': endpoint,
        'declined': declined.toList(),
        'pairs': {for (final p in pairs.values) p.localId: p.toJson()},
      }),
      flush: true,
    );
    await tmp.rename(file.path);
  }
}

extension _Mirror on _Pass {
  Future<Map<String, Map>> inspect(List<String> ids) async {
    check();
    if (ids.isEmpty) {
      return {};
    }
    final data = await _Pass.channel.invokeMapMethod<String, dynamic>('v5Inspect', {'ids': ids});
    if (data == null) {
      throw const _Hold('Could not check the phone library.');
    }
    return {for (final it in data.entries) it.key: it.value as Map};
  }

  Future<V5Local?> localProof(String id) async {
    final snap = (await inspect([id]))[id];
    if (snap == null || snap['deletable'] != true) {
      return null;
    }
    try {
      return await withExport<V5Local?>(id, 32 * v5MiB, (file) async {
        if (file.motion != null || file.modified != snap['modifiedMs']) {
          return null;
        }
        return (id: id, checksum: file.checksum, modifiedMs: file.modified, deletable: true);
      });
    } on PlatformException {
      return null;
    }
  }

  Future<V5Removal> reviewPairs(List<V5Pair> pairs, String description) => checkedPhoneRemoval(
    owner: user.id,
    pairs: pairs,
    current: () => current,
    fullAccess: fullAccess,
    readServer: remote,
    readPhone: localProof,
    confirm: () => confirm(
      'Remove ${pairs.length} from this iPhone?',
      '$description\n\nThe originals match server Trash. iOS will ask again and move them to Recently Deleted. Nothing will be purged.',
      'Remove from iPhone',
    ),
    remove: (ids) => service.media.deleteAll(ids, reviewed: true),
    existing: (ids) async => (await _Pass.channel.invokeListMethod<String>('existing', {'ids': ids}) ?? ids).toSet(),
  );

  Future<void> reviewBatch(_MirrorState state, List<V5Pair> pairs) async {
    if (pairs.isEmpty) {
      return;
    }
    final labels = <String>[];
    for (final p in pairs) {
      final local = await db.localAssetRepository.getById(p.local);
      if (local == null || local.checksum != p.checksum) {
        throw const _Hold('Pair changed. Nothing removed from the phone.');
      }
      labels.add('${local.name} · ${local.createdAt.toLocal().toString().substring(0, 16)}');
    }
    final status = await reviewPairs(pairs, labels.join('\n'));
    final ids = pairs.map((p) => p.local).toList();
    if (status == V5Removal.removed) {
      await db.localAssetRepository.deleteAssets(ids);
      for (final id in ids) {
        state.pairs.remove(id);
        state.declined.remove(id);
      }
    } else if (status == V5Removal.declined) {
      state.declined.addAll(ids); // dismissal or OS cancellation does NOT mean Keep
    }
    if (sameAccount) {
      await state.save();
    }
    notes.add('Phone review: ${pairs.length} ${status.name}.');
  }

  /// A deliberate in-app selection may trash only owned active server copies.
  /// Never delete locally on a failed request. Even a success needs a live
  /// per-pair server-trash readback and a separate iOS decision.
  Future<void> trashSelection(List<String> ids, _MirrorState state) async {
    if (ids.isEmpty || ids.length > v5DeleteLimit || ids.toSet().length != ids.length) {
      throw const _Hold('Select 1–5 distinct backed-up photos. No deletion.');
    }
    await requireTrash();
    final items = <String, V5Remote>{};
    final paired = <V5Pair>[];
    final labels = <String>[];
    for (final id in ids) {
      final r = await remote(id);
      if (!r.eligible || r.trashed || !validContentDigest(r.checksum)) {
        throw const _Hold('Protected, edited, Live or already trashed item. No deletion.');
      }
      items[id] = r;
      labels.add((await info(id)).originalFileName);
      final rows = await db.localAssetRepository.getByChecksum(r.checksum);
      if (rows.length > 1) {
        throw const _Hold('Multiple matching phone copies. No deletion.');
      }
      if (rows.isNotEmpty && rows.single != null) {
        final local = rows.single!;
        final before = await localProof(local.id);
        if (before == null || before.checksum != r.checksum) {
          throw const _Hold('Unverified phone copy. No deletion.');
        }
        paired.add((local: local.id, remote: id, checksum: r.checksum));
      }
    }
    if (await confirm(
          'Move to server Trash?',
          '${labels.join('\n')}\n\nOnly the server copies move first. Matched iPhone copies require another confirmation.',
          'Trash on server',
        ) !=
        true) {
      throw const _Hold('No deletion requested.');
    }
    await requireTrash();
    for (final id in ids) {
      if (await remote(id) != items[id]) {
        throw const _Hold('Server selection changed. Stopped.');
      }
    }
    check();
    await request(service.assets.delete(ids, false));
    for (final id in ids) {
      final after = await remote(id);
      if (!after.trashed || after.checksum != items[id]!.checksum) {
        throw const _Hold('Trash not yet confirmed. Phone kept.');
      }
    }
    await db.remoteAssetRepository.trash(ids);
    notes.add('Server Trash confirmed: ${ids.length}.');
    if (paired.isNotEmpty && Store.get(StoreKey.mirrorServerDeletes, true)) {
      for (final p in paired) {
        state.pairs[p.local] = MirrorPair(
          localId: p.local,
          remoteId: p.remote,
          checksum: p.checksum,
          favorite: state.pairs[p.local]?.favorite ?? false,
        );
      }
      await state.save();
      await reviewBatch(state, paired);
    } else {
      notes.add('No phone removal requested.');
    }
  }

  Future<void> mirror(_MirrorState state, {required bool review}) async {
    progress(review ? 'Checking server Trash…' : 'Checking favourite changes…');
    final rows = await db.customSelect(v5PairsSql, variables: [Variable.withString(user.id)]).get();
    final linked = [
      for (final r in rows)
        if (validContentDigest(r.read<String>('checksum')))
          LinkedAsset(
            localId: r.read<String>('local_id'),
            remoteId: r.read<String>('remote_id'),
            checksum: r.read<String>('checksum'),
            localFavorite: r.read<bool>('local_fav'),
            remoteFavorite: r.read<bool>('remote_fav'),
            remoteTrashed: r.read<bool>('trashed'),
          ),
    ];
    final remoteIds =
        (await db
                .customSelect(
                  'SELECT id FROM remote_asset_entity WHERE owner_id = ?1',
                  variables: [Variable.withString(user.id)],
                )
                .get())
            .map((r) => r.read<String>('id'))
            .toSet();
    if (remoteIds.isEmpty) {
      throw const _Hold('The server index is empty. No mirror changes.');
    }
    final local = {
      for (final r in await db.customSelect('SELECT id, checksum FROM local_asset_entity').get())
        r.read<String>('id'): r.readNullable<String>('checksum'),
    };
    final favorites = !review && Store.get(StoreKey.mirrorFavorites, true);
    final deletes = Store.get(StoreKey.mirrorServerDeletes, true);
    final plan = planMirror(
      linked: linked,
      previous: state.pairs,
      localIdsInDb: local.keys.toSet(),
      localChecksums: local,
      remoteIdsInDb: remoteIds,
      declined: state.declined,
      options: MirrorOptions(serverDeletes: deletes, favorites: favorites),
    );
    final toServer = {...plan.serverFavorite, ...plan.serverUnfavorite};
    final toPhone = {...plan.phoneFavorite, ...plan.phoneUnfavorite};
    final changed = linked.where((a) => toServer.contains(a.remoteId) || toPhone.contains(a.localId)).toList();
    final next = Map.of(plan.nextState);
    // Do not advance a favourite until the write is confirmed. This also covers
    // deferred pages, user cancellation, missing PhotoKit ids, and auth failure.
    for (final a in changed) {
      next.remove(a.localId);
      final old = state.pairs[a.localId];
      if (old != null) {
        next[a.localId] = old;
      }
    }
    state.pairs
      ..clear()
      ..addAll(next);
    state.declined.retainAll(linked.where((a) => a.remoteTrashed).map((a) => a.localId));
    check();
    await state.save();
    if (review) {
      if (!deletes) {
        throw const _Hold('Phone removal is off.');
      }
      final pending = plan.deleteOnPhone;
      final snapshots = await inspect(pending.take(100).toList());
      final targets = [
        for (final id in pending.take(100))
          if (snapshots[id]?['deletable'] == true)
            (local: id, remote: state.pairs[id]!.remoteId, checksum: state.pairs[id]!.checksum),
      ];
      final batch = targets.take(v5DeleteLimit).toList();
      notes.add(
        '${pending.length} previously active pairs now in server Trash; ${batch.length} selected for verification.',
      );
      await reviewBatch(state, batch);
      return;
    }
    if (plan.deleteOnPhone.isNotEmpty) {
      notes.add('${plan.deleteOnPhone.length} pending Trash reviews. Phone untouched.');
    }
    if (!favorites) {
      return;
    }
    final batch = changed.take(v5FavoriteLimit).toList();
    final phone = await inspect(batch.map((a) => a.localId).toList());
    var applied = 0;
    final phoneBatches = <bool, List<LinkedAsset>>{true: [], false: []};
    for (final a in batch) {
      check();
      if (phone[a.localId]?['favorite'] != a.localFavorite) {
        continue;
      }
      final currentServer = await info(a.remoteId);
      if (currentServer.checksum != a.checksum ||
          currentServer.isTrashed ||
          currentServer.isFavorite != a.remoteFavorite) {
        continue;
      }
      final desired = plan.nextState[a.localId]!.favorite;
      if (toPhone.contains(a.localId)) {
        phoneBatches[desired]!.add(a);
        continue;
      }
      await request(service.assets.update([a.remoteId], isFavorite: Option.some(desired)));
      final after = await info(a.remoteId);
      if (!after.isTrashed && after.checksum == a.checksum && after.isFavorite == desired) {
        await db.remoteAssetRepository.updateAssets([a.remoteId], isFavorite: Option.some(desired));
        state.pairs[a.localId] = plan.nextState[a.localId]!;
        applied++;
      }
    }
    for (final entry in phoneBatches.entries) {
      if (entry.value.isEmpty) {
        continue;
      }
      check();
      final ids = entry.value.map((a) => a.localId).toList();
      final wrote =
          await _Pass.channel.invokeListMethod<String>('setFavorite', {'ids': ids, 'favorite': entry.key}) ?? [];
      if (!sameAccount) {
        throw const _Hold('Account changed.');
      }
      for (final a in entry.value.where((a) => wrote.contains(a.localId))) {
        await db.customUpdate(
          'UPDATE local_asset_entity SET is_favorite = ? WHERE id = ? AND checksum = ?',
          variables: [Variable.withBool(entry.key), Variable.withString(a.localId), Variable.withString(a.checksum)],
          updates: {db.localAssetEntity},
        );
        state.pairs[a.localId] = plan.nextState[a.localId]!;
        applied++;
      }
    }
    if (sameAccount) {
      await state.save();
    }
    notes.add('Favourites: $applied confirmed, ${changed.length - applied} deferred.');
  }
}
