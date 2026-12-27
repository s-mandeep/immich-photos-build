part of 'v5_sync.service.dart';

extension _Albums on _Pass {
  bool privateOwned(api.AlbumResponseDto a) =>
      !a.shared &&
      !a.hasSharedLink &&
      a.albumUsers.length == 1 &&
      a.albumUsers.single.role == api.AlbumUserRole.owner &&
      a.albumUsers.single.user.id == user.id;

  Future<void> syncAlbums() async {
    check();
    progress('Comparing phone albums with private server albums…');
    final raw = await _Pass.channel.invokeListMethod<dynamic>('v5AlbumCatalog');
    if (raw == null) {
      throw const _Hold('Album catalog unavailable.');
    }
    final phone = raw.map(PhoneAlbumMeta.fromMap).nonNulls.where((a) => !isAlbumExcluded(a)).toList();
    final server = await request(service.apiService.albumsApi.getAllAlbums(abortTrigger: cancellation.future));
    if (server == null) {
      throw const _Hold('Server album catalog not confirmed.');
    }
    final catalog = v5AlbumTargets(phone, [
      for (final a in server) (id: a.id, name: a.albumName, privateOwned: privateOwned(a)),
    ]);
    final rows = await db
        .customSelect(
          v5AlbumSql,
          variables: [
            Variable.withString(user.id),
            Variable.withInt(BackupSelection.selected.index),
            Variable.withInt(BackupSelection.excluded.index),
            Variable.withString(jsonEncode(catalog)),
          ],
        )
        .get();
    final bySource = <String, Map<String, String>>{};
    for (final row in rows.take(v5MembershipLimit)) {
      final group = bySource.putIfAbsent(row.read<String>('source'), () => {});
      group[row.read<String>('local_id')] = row.read<String>('remote_id');
    }
    final attempted = <String, Set<String>>{};
    var held = phone.length - catalog.length;
    for (final entry in bySource.entries.take(v5AlbumLimit)) {
      check();
      final source = phone.singleWhere((a) => a.id == entry.key);
      final currentMembers = await _Pass.channel.invokeListMethod<String>('v5Members', {
        'album': source.id,
        'name': source.name,
        'ids': entry.value.keys.toList(),
      });
      final ids = currentMembers?.map((id) => entry.value[id]).nonNulls.toSet() ?? <String>{};
      if (ids.isEmpty) {
        held++;
        continue;
      }
      var target = catalog[source.id]!;
      progress('Confirming album ${attempted.length + 1} of ${bySource.length.clamp(0, v5AlbumLimit)}…');
      check();
      if (target.isEmpty) {
        final created = await request(service.albums.createDriftAlbum(source.name, user, assetIds: ids));
        target = created.id;
      } else {
        // Name, ownership and sharing can change after the list request.
        final fresh = await request(
          service.apiService.albumsApi.getAlbumInfo(target, abortTrigger: cancellation.future),
        );
        if (fresh == null ||
            fresh.id != target ||
            !privateOwned(fresh) ||
            albumKey(fresh.albumName) != albumKey(source.name)) {
          held++;
          continue;
        }
        check();
        final result = await request(service.albums.addAssets(target, ids, abortTrigger: cancellation.future));
        if (result.failed.isNotEmpty) {
          notes.add('Server refused ${result.failed.length} album additions.');
        }
      }
      attempted[target] = ids;
    }
    var verified = 0;
    var requested = 0;
    if (attempted.isNotEmpty) {
      await refresh();
      for (final entry in attempted.entries) {
        requested += entry.value.length;
        final count = await db
            .customSelect(
              '''SELECT COUNT(*) AS n FROM remote_album_asset_entity
          WHERE album_id = ?1 AND asset_id IN (SELECT value FROM json_each(?2))''',
              variables: [Variable.withString(entry.key), Variable.withString(jsonEncode(entry.value.toList()))],
            )
            .getSingle();
        verified += count.read<int>('n');
      }
    }
    notes.add(
      'Albums: $verified/$requested additions confirmed across ${attempted.length} albums. '
      '$held ambiguous, changed or shared targets held. No removals.'
      '${rows.length > v5MembershipLimit || bySource.length > v5AlbumLimit || verified < requested ? ' Recheck for remaining additions.' : ''}',
    );
  }
}
