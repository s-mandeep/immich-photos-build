part of 'v5_sync.service.dart';

class _Resource {
  final File file;
  final String name;
  final int bytes;
  final String checksum;
  _Resource(Map data)
    : file = File(data['path'] as String),
      name = path.basename(data['name'] as String),
      bytes = data['bytes'] as int,
      checksum = data['checksum'] as String;

  Future<bool> isOurs() async =>
      path.basename(file.path).startsWith('immich-v5-') &&
      await FileSystemEntity.identical(file.parent.path, Directory.systemTemp.path);

  Future<void> validate() async {
    if (!await isOurs() ||
        bytes <= 0 ||
        !validContentDigest(checksum) ||
        name.isEmpty ||
        await file.length() != bytes) {
      throw const _Hold('Invalid temporary export. Nothing uploaded.');
    }
  }

  Future<void> cleanup() async {
    try {
      if (await isOurs()) {
        await file.delete();
      }
    } on FileSystemException {
      /* iOS may already have evicted it */
    }
  }
}

class _Export extends _Resource {
  final _Resource? motion;
  final bool favorite;
  final bool video;
  final int created;
  final int modified;
  _Export(super.data)
    : motion = data['motion'] == null ? null : _Resource(data['motion'] as Map),
      favorite = data['favorite'] as bool,
      video = data['isVideo'] as bool,
      created = data['createdMs'] as int,
      modified = data['modifiedMs'] as int;
}

extension _Upload on _Pass {
  Future<T> withExport<T>(String id, int limit, Future<T> Function(_Export) use) async {
    check();
    final data = await _Pass.channel.invokeMapMethod<String, dynamic>('v5Export', {'id': id, 'budget': limit});
    if (data == null) {
      throw const _Hold('No local original available.');
    }
    final primary = _Export(data);
    try {
      await primary.validate();
      await primary.motion?.validate();
      if (primary.bytes + (primary.motion?.bytes ?? 0) > limit) {
        throw const _Hold('Export exceeds the cap.');
      }
      check();
      return await use(primary);
    } finally {
      await primary.motion?.cleanup();
      await primary.cleanup();
    }
  }

  Future<int> byteLimit({bool testCard = false}) async {
    check();
    final space = await readUploadSpace(service.apiService.serverInfoApi, abortTrigger: cancellation.future);
    check();
    final reason = space.hold(bytes: testCard ? v5MiB : 1, testCard: testCard);
    if (reason != null) {
      throw _Hold(reason);
    }
    notes.add(space.figures);
    if (!(await request(service.network.getCapabilities())).isUnmetered) {
      throw const _Hold('Connect to unmetered Wi-Fi for the test or Sync latest.');
    }
    check();
    return space.limit(testCard: testCard);
  }

  /// Reject, rather than guess, on partial lookups, existing trash or an ambiguous result.
  Future<String?> duplicate(_Resource part) async {
    check();
    const key = 'item';
    final answer = await request(
      service.apiService.assetsApi.checkBulkUpload(
        api.AssetBulkUploadCheckDto(
          assets: [api.AssetBulkUploadCheckItem(checksum: part.checksum, id: key)],
        ),
        abortTrigger: cancellation.future,
      ),
    );
    if (answer == null || answer.results.length != 1 || answer.results.single.id != key) {
      throw const _Hold('Could not verify duplicate status.');
    }
    final item = answer.results.single;
    if (item.action == api.AssetUploadAction.accept) {
      return null;
    }
    final id = item.assetId.orElse(null);
    if (id == null ||
        item.reason.orElse(null) != api.AssetRejectReason.duplicate ||
        item.isTrashed.orElse(null) != false) {
      throw const _Deferred('existing trash or unsupported original');
    }
    return id;
  }

  /// Check each upload against a fresh owned server readback. A dropped response
  /// ends the pass. The next tap asks bulk-upload-check before sending any bytes.
  Future<String> send(String id, _Export primary, {String? testName, bool requireExisting = false}) async {
    String timestamp(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();
    Future<String> post(_Resource part, {String? motionId, bool hidden = false}) async {
      check();
      if (!await fullAccess() || !(await request(service.network.getCapabilities())).isUnmetered) {
        throw const _Hold('Access or network changed. Stopped before starting another upload.');
      }
      check();
      final result = await service.uploads
          .uploadFile(
            file: part.file,
            originalFileName: testName ?? part.name,
            fields: {
              'deviceId': Store.get(StoreKey.deviceId),
              'deviceAssetId': id,
              'fileCreatedAt': timestamp(primary.created),
              'fileModifiedAt': timestamp(primary.modified),
              'isFavorite': (!hidden && primary.favorite && Store.get(StoreKey.mirrorFavorites, true)).toString(),
              'duration': '0',
              if (hidden) 'visibility': 'hidden',
              'livePhotoVideoId': ?motionId,
            },
            cancelToken: cancellation,
            logContext: 'v5 foreground',
            retryTransport: false,
          )
          .timeout(
            const Duration(seconds: 90),
            onTimeout: () {
              cancel();
              throw TimeoutException('Upload timeout');
            },
          );
      if (result.isCancelled) {
        throw const _Hold('Upload interrupted; check server before retrying.');
      }
      if (!result.isSuccess || result.remoteAssetId == null) {
        throw _Hold(_httpError(result.statusCode));
      }
      return result.remoteAssetId!;
    }

    final existing = await duplicate(primary);
    if (requireExisting && existing == null) {
      throw const _Hold('Previous server copy not confirmed. No replacement upload.');
    }
    String? motionId;
    final motion = primary.motion;
    if (motion != null && existing == null) {
      motionId = await duplicate(motion) ?? await post(motion, hidden: true);
      final hidden = await info(motionId);
      if (hidden.checksum != motion.checksum || hidden.isTrashed || hidden.visibility != api.AssetVisibility.hidden) {
        throw const _Deferred('unconfirmed Live Photo motion');
      }
    }
    final remoteId = existing ?? await post(primary, motionId: motionId);
    final stored = await info(remoteId);
    if (stored.checksum != primary.checksum ||
        stored.isTrashed ||
        stored.isOffline ||
        stored.libraryId.orElse(null) != null ||
        stored.visibility != api.AssetVisibility.timeline) {
      throw const _Deferred('unconfirmed or protected server item');
    }
    if (motion != null) {
      final attached = stored.livePhotoVideoId.orElse(null);
      if (attached == null || (motionId != null && attached != motionId)) {
        throw const _Deferred('Live Photo pair incomplete');
      }
      final linkedVideo = await info(attached);
      if (linkedVideo.checksum != motion.checksum || linkedVideo.isTrashed) {
        throw const _Deferred('motion mismatch');
      }
    }
    return remoteId;
  }

  /// A separate, opt-in rehearsal. No general candidate queue, global mirror,
  /// album creation, favourite updates, automatic hand-off or Trash action.
  Future<({String album, String name, String first, String second})> trialMembers() async {
    check();
    final selected = await db
        .customSelect(
          'SELECT id, name, is_ios_shared_album FROM local_album_entity WHERE backup_selection = ?1 LIMIT 2',
          variables: [Variable.withInt(BackupSelection.selected.index)],
        )
        .get();
    const hold = _Hold('Select only one regular album containing exactly two non-excluded, ordinary still photos.');
    if (selected.length != 1 || selected.single.read<bool>('is_ios_shared_album')) {
      throw hold;
    }
    final album = selected.single.read<String>('id');
    final name = selected.single.read<String>('name');
    final rows = await db
        .customSelect(
          '''
      SELECT a.asset_id FROM local_album_asset_entity a WHERE a.album_id = ?1
      AND NOT EXISTS (SELECT 1 FROM local_album_asset_entity b JOIN local_album_entity c ON c.id = b.album_id
        WHERE b.asset_id = a.asset_id AND c.backup_selection = ?2)
      ORDER BY a.asset_id LIMIT 3''',
          variables: [Variable.withString(album), Variable.withInt(BackupSelection.excluded.index)],
        )
        .get();
    if (rows.length != 2) {
      throw hold;
    }
    final ids = rows.map((r) => r.read<String>('asset_id')).toList();
    check();
    List<String>? members;
    try {
      members = await _Pass.channel.invokeListMethod<String>('v5TrialMembers', {'album': album, 'name': name});
    } on PlatformException {
      throw hold;
    }
    if (members == null || members.length != 2 || !members.toSet().containsAll(ids)) {
      throw hold;
    }
    return (album: album, name: name, first: ids.first, second: ids.last);
  }

  Future<void> uploadTrial(_MirrorState state) async {
    final group = await trialMembers();
    final now = DateTime.now();
    final cutoff = v5Cutoff(now, Store.get(StoreKey.backupFromDateMs, 0));
    final budget = V5Budget(await byteLimit());
    final planned = <String, ({String name, String checksum, int modified, bool requireExisting})>{};
    for (final id in [group.first, group.second]) {
      final row = await (db.select(db.localAssetEntity)..where((r) => r.id.equals(id))).getSingleOrNull();
      final snap = (await inspect([id]))[id];
      if (row == null || snap?['deletable'] != true || !budget.takeAttempt()) {
        throw const _Hold('Both originals must be available, unedited and eligible for review.');
      }
      await withExport(id, budget.bytesLeft.clamp(0, 32 * v5MiB), (file) async {
        if (file.motion != null ||
            file.video ||
            file.modified != snap!['modifiedMs'] ||
            file.name.startsWith('IMMICH-V5-TEST-') ||
            file.checksum == V5SyncService.proof?.checksum ||
            file.created < cutoff.millisecondsSinceEpoch ||
            file.created > now.millisecondsSinceEpoch ||
            row.checksum != null && row.checksum != file.checksum ||
            planned.values.any((p) => p.checksum == file.checksum || p.name == file.name) ||
            !budget.reserve(file.bytes)) {
          throw const _Hold('Use two different, unchanged still photos within the selected date and space limits.');
        }
        final matches = await db.localAssetRepository.getByChecksum(file.checksum);
        if (matches.any((m) => m?.id != id)) {
          throw const _Hold('Multiple matching phone originals. No trial.');
        }
        planned[id] = (
          name: file.name,
          checksum: file.checksum,
          modified: file.modified,
          requireExisting: row.previousChecksum == file.checksum || state.pairs[id]?.checksum == file.checksum,
        );
      });
    }
    check();
    if (await confirm(
          'Verify only these two photos?',
          '${group.name}\n${planned.values.map((p) => p.name).join('\n')}\n\nCheck or upload just these originals. No other uploads, album changes, favourite sync or deletions.',
          'Verify these two',
        ) !=
        true) {
      throw const _Hold('No trial requested.');
    }
    final active = <V5Pair>[];
    for (final entry in planned.entries) {
      final id = entry.key;
      final expected = entry.value;
      await authenticate(requireIdleQueue: true);
      if (await trialMembers() != group || v5Cutoff(now, Store.get(StoreKey.backupFromDateMs, 0)) != cutoff) {
        throw const _Hold('Trial selection changed. Stopped.');
      }
      final room = await byteLimit();
      await withExport(id, room.clamp(0, 32 * v5MiB), (file) async {
        if (file.checksum != expected.checksum ||
            file.name != expected.name ||
            file.modified != expected.modified ||
            file.motion != null ||
            file.video) {
          throw const _Hold('A selected original changed. Stopped.');
        }
        final remoteId = await send(id, file, requireExisting: expected.requireExisting);
        final verified = await remote(remoteId);
        final snap = (await inspect([id]))[id];
        if (verified.trashed ||
            !verified.eligible ||
            verified.checksum != file.checksum ||
            snap?['modifiedMs'] != expected.modified ||
            snap?['deletable'] != true) {
          throw const _Hold('Trial pair changed. Not ready for review.');
        }
        check();
        await db.localAssetRepository.updateHashes({id: file.checksum});
        await db.localAssetRepository.updatePreviousChecksum(id, file.checksum);
        active.add((local: id, remote: remoteId, checksum: file.checksum));
        notes.add('Original ${active.length} of 2 confirmed on server.');
      });
    }
    await refresh();
    for (final p in active) {
      final rows = await db
          .customSelect(
            'SELECT * FROM ($v5PairsSql) WHERE checksum = ?2',
            variables: [Variable.withString(user.id), Variable.withString(p.checksum)],
          )
          .get();
      if (rows.length != 1 ||
          rows.single.read<String>('local_id') != p.local ||
          rows.single.read<String>('remote_id') != p.remote ||
          rows.single.read<bool>('trashed')) {
        throw const _Hold('Wait for the exact pairs to appear in the index. Do not trash either copy yet.');
      }
      final item = await remote(p.remote);
      if (!item.eligible || item.trashed || item.checksum != p.checksum) {
        throw const _Hold('Trial pair changed.');
      }
      state.pairs[p.local] = MirrorPair(
        localId: p.local,
        remoteId: p.remote,
        checksum: p.checksum,
        favorite: rows.single.read<bool>('local_fav') && rows.single.read<bool>('remote_fav'),
      );
    }
    check();
    await state.save();
    notes.add('Two active pairs verified. Backup remains off. Review each separately; never empty either trash.');
  }

  Future<void> uploadLatest(_MirrorState state) async {
    final now = DateTime.now();
    final cutoff = v5Cutoff(now, Store.get(StoreKey.backupFromDateMs, 0));
    final retry = UploadRetryTracker.instance..reload();
    final backedOff = [
      for (final id in retry.book.entries.keys)
        if (retry.book.shouldSkip(id, now)) id,
    ];
    final rows = await db
        .customSelect(
          v5LatestSql,
          variables: [
            Variable.withString(user.id),
            Variable.withInt(BackupSelection.selected.index),
            Variable.withInt(BackupSelection.excluded.index),
            Variable.withInt(cutoff.millisecondsSinceEpoch),
            Variable.withInt(now.millisecondsSinceEpoch),
            Variable.withString(jsonEncode(backedOff)),
          ],
        )
        .get();
    if (rows.isEmpty) {
      notes.add('No due uploads in the selected albums/date. ${backedOff.length} retry holds across the device.');
      return;
    }
    final budget = V5Budget(await byteLimit());
    final startingBytes = budget.bytesLeft;
    final ok = await confirm(
      'Sync latest?',
      'Selected albums from ${cutoff.toString().substring(0, 10)}. Up to $v5MediaLimit items and ${startingBytes ~/ v5MiB} MiB, foreground only. '
          'Also checks album additions and enabled favourite changes on existing pairs. No deletions.',
      'Sync once',
    );
    if (ok != true) {
      throw const _Hold('No upload requested.');
    }
    var verified = 0;
    var attempts = 0;
    final held = <String, int>{};
    try {
      for (final row in rows) {
        check();
        if (!budget.takeAttempt()) {
          break;
        }
        final id = row.read<String>('id');
        final old = state.pairs[id]?.checksum ?? row.readNullable<String>('previous_checksum');
        progress('Checking ${++attempts} of ${rows.length.clamp(0, v5MediaLimit)} · $verified verified');
        String? reason;
        try {
          await withExport(id, budget.bytesLeft, (file) async {
            if (file.created < cutoff.millisecondsSinceEpoch ||
                file.created > now.millisecondsSinceEpoch ||
                old == file.checksum) {
              throw const _Deferred('date changed or missing old server pair');
            }
            if (!budget.reserve(file.bytes, file.motion?.bytes)) {
              throw const _Deferred('budget');
            }
            final remoteId = await send(id, file);
            check();
            final snapshot = await inspect([id]);
            if (snapshot[id]?['modifiedMs'] != file.modified) {
              throw const _Deferred('changed during upload');
            }
            await db.localAssetRepository.updateHashes({id: file.checksum});
            await db.localAssetRepository.updatePreviousChecksum(id, file.checksum);
            await retry.succeeded(id);
            // The pair is active, but only a fresh post-upload index can authorise
            // an album addition. Never infer that a new asset is already in an album.
            if (remoteId.isEmpty) {
              throw const _Hold('Missing server id.');
            }
            verified++;
          });
        } on PlatformException catch (e) {
          if (e.code == 'permission') {
            rethrow;
          }
          reason = e.code;
        } on _Deferred catch (e) {
          reason = e.reason;
        }
        if (reason != null) {
          held[reason] = (held[reason] ?? 0) + 1;
          await retry.failed(id, reason);
        }
      }
    } finally {
      notes.add(
        'Media: $verified confirmed (includes existing copies); $attempts checked. '
        '${held.entries.map((e) => '${e.value} ${e.key}').join(', ')}'
        '${rows.length > attempts ? ' More remain; tap again for another batch.' : ''}',
      );
    }
  }
}

class _Deferred implements Exception {
  final String reason;
  const _Deferred(this.reason);
}
