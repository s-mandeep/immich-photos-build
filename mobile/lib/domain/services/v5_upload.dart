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

  Future<int> byteLimit() async {
    check();
    if (!(await request(service.network.getCapabilities())).isUnmetered) {
      throw const _Hold('Connect to unmetered Wi-Fi. v5 will not queue cellular uploads.');
    }
    final space = await request(service.apiService.serverInfoApi.getStorage(abortTrigger: cancellation.future));
    final freePhone = await ForkNative.freeBytes();
    if (space == null) {
      return 0;
    }
    return v5ByteLimit(freePhone: freePhone, freeServer: space.diskAvailableRaw, usedServer: space.diskUseRaw);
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
  Future<String> send(String id, _Export primary, {String? testName}) async {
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
    if (budget.full) {
      throw const _Hold('No safe upload headroom. Check server storage or free phone space.');
    }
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
