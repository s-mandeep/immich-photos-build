// photos-v5: one user action, one account, one bounded foreground pass. No
// persistent upload job and no implicit continuation when the app resumes.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/models/user.model.dart';
import 'package:immich_mobile/domain/services/ios_backup.service.dart';
import 'package:immich_mobile/domain/utils/background_sync.dart';
import 'package:immich_mobile/domain/utils/library_album_planner.dart';
import 'package:immich_mobile/domain/utils/mirror_sync_planner.dart';
import 'package:immich_mobile/domain/utils/v5_guard.dart';
import 'package:immich_mobile/domain/utils/v5_queries.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/network_capability_extensions.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/platform/connectivity_api.g.dart';
import 'package:immich_mobile/providers/api.provider.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/repositories/album_api_repository.dart';
import 'package:immich_mobile/repositories/asset_api.repository.dart';
import 'package:immich_mobile/repositories/asset_media.repository.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/services/upload_retry.tracker.dart';
import 'package:immich_mobile/utils/option.dart';
import 'package:openapi/api.dart' as api;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

part 'mirror_sync.service.dart';
part 'v5_upload.dart';
part 'v5_albums.dart';

enum V5Action {
  createCard,
  trashCard,
  checkCard,
  verifyOnly,
  closeReview,
  trial,
  latest,
  metadata,
  reviewTrash,
  selectedTrash,
  organize,
  onResume,
}

typedef V5Selected = ({String remote, String? local, String? checksum});
typedef V5Pick = Future<int?> Function(List<String> labels);
typedef V5Confirm = Future<bool?> Function(String title, String body, String accept);

final v5SyncProvider = Provider(
  (ref) => V5SyncService(
    ref.watch(driftProvider),
    ref.watch(apiServiceProvider),
    ref.watch(backgroundSyncProvider),
    ref.watch(uploadRepositoryProvider),
    ref.watch(assetApiRepositoryProvider),
    ref.watch(albumApiRepositoryProvider),
    ref.watch(assetMediaRepositoryProvider),
    ref.watch(connectivityApiProvider),
  ),
);

class V5SyncService {
  final Drift db;
  final ApiService apiService;
  final BackgroundSyncManager sync;
  final UploadRepository uploads;
  final AssetApiRepository assets;
  final AlbumApiRepository albums;
  final AssetMediaRepository media;
  final ConnectivityApi network;
  V5SyncService(this.db, this.apiService, this.sync, this.uploads, this.assets, this.albums, this.media, this.network);

  static _Pass? _active;
  static void cancelActive() => _active?.cancel();
  static V5Proof? get proof => IosBackup.proof;

  // This path has no upload, Trash action or approval capability. Never
  // substitute an automatic Yes for a human decision on a foreground pass.
  Future<String> organize({bool onResume = false, bool albums = true}) => run(
    onResume ? V5Action.onResume : V5Action.organize,
    confirm: (_, _, _) async => null,
    progress: (_) {},
    organizeAlbums: albums,
  );

  static String get report {
    try {
      final row = jsonDecode(Store.get(StoreKey.v5LastReport, '{}')) as Map<String, dynamic>;
      if (row['user'] == Store.tryGet(StoreKey.currentUser)?.id &&
          row['server'] == Store.tryGet(StoreKey.serverEndpoint)) {
        return row['message'] as String? ?? '';
      }
    } catch (_) {
      /* a report is never proof */
    }
    return '';
  }

  /// Called only from the panel and the deliberately selected, reversible trash action.
  Future<String> run(
    V5Action action, {
    required V5Confirm confirm,
    required void Function(String) progress,
    List<V5Selected> selection = const [],
    V5Pick? pick,
    bool organizeAlbums = true,
  }) async {
    if (!CurrentPlatform.isIOS || _active != null) {
      return 'Wait for the current pass to finish.';
    }
    final user = Store.tryGet(StoreKey.currentUser);
    final endpoint = Store.tryGet(StoreKey.serverEndpoint);
    if (user == null || endpoint == null || endpoint.isEmpty) {
      return _signIn;
    }
    final pass = _Pass(this, user, endpoint, confirm, progress, pick);
    _active = pass;
    final deadline = Timer(const Duration(minutes: 4), pass.cancel);
    String result;
    try {
      await pass.execute(action, selection, organizeAlbums);
      result = pass.summary;
    } on _Hold catch (e) {
      result = '${pass.summary}\n${e.message}';
    } on api.ApiException catch (e) {
      result = '${pass.summary}\n${_httpError(e.code)}';
    } on PlatformException catch (e) {
      final reason = switch (e.code) {
        'inactive' || 'interrupted' => 'Photos check interrupted. Return to the foreground with full Photos access.',
        'permission' => 'Full Photos access was lost. Limited access is not proof of deletion.',
        'originalChanged' ||
        'reviewInterrupted' => 'The phone selection changed or review was interrupted. No receipt.',
        _ => 'Phone step held (${e.code}). No cloud download attempted.',
      };
      result = '${pass.summary}\n$reason';
    } on TimeoutException {
      result = '${pass.summary}\nTimed out. Recheck before retrying; an earlier request may have reached the server.';
    } catch (e) {
      // Do not share server responses, credentials, paths or asset IDs in diagnostics.
      result = '${pass.summary}\nStopped (${e.runtimeType}). Recheck before retrying.';
    } finally {
      deadline.cancel();
      pass.cancel();
      _active = null;
    }
    final message = '${DateTime.now().toString().substring(0, 16)} · ${result.trim()}';
    if (pass.sameAccount && action != V5Action.onResume) {
      await Store.put(StoreKey.v5LastReport, jsonEncode({'user': user.id, 'server': endpoint, 'message': message}));
    }
    return message;
  }
}

const _signIn = 'No verified sign-in. Sign in to this Immich account again, then retry. No queued retry.';
String _httpError(int? code) => switch (code) {
  401 || 403 => _signIn,
  404 => 'Server item not found (404). Absence is not a Trash confirmation.',
  429 => 'Server rate limit. Wait before retrying.',
  503 || 507 => 'Server unavailable or storage guard active. Check disk and wait; do not retry in a loop.',
  _ => 'Server request not confirmed (${code ?? 'network'}). Refresh and retry manually.',
};

class _Hold implements Exception {
  final String message;
  const _Hold(this.message);
}

class _Pass {
  static const channel = MethodChannel('immich.fork/mirror');
  final V5SyncService service;
  final UserDto user;
  final String endpoint;
  final V5Confirm confirm;
  final void Function(String) progress;
  final cancellation = Completer<void>();
  final notes = <String>[];
  final V5Pick? pick;
  String? requiredProof;
  bool awaitingVerification = false;
  bool trial = false;
  _Pass(this.service, this.user, this.endpoint, this.confirm, this.progress, this.pick);

  String get summary => [
    ...notes,
    if (awaitingVerification)
      'iOS receipt saved. In Backup, use Verify removal only. No second removal will be requested.',
  ].join('\n');
  Drift get db => service.db;
  bool get sameAccount =>
      Store.tryGet(StoreKey.currentUser)?.id == user.id &&
      Store.tryGet(StoreKey.serverEndpoint) == endpoint &&
      service.apiService.apiClient.basePath == endpoint;
  bool get current =>
      !cancellation.isCompleted &&
      sameAccount &&
      (!trial || !IosBackup.enabled(user.id)) &&
      (requiredProof == null || V5SyncService.proof?.encode() == requiredProof) &&
      !Store.get(StoreKey.readonlyModeEnabled, false) &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  void cancel() {
    if (!cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  void check() {
    if (!current) {
      throw const _Hold('Paused or account changed. Refresh before continuing.');
    }
  }

  Future<bool> fullAccess() async =>
      await channel.invokeMethod<bool>('fullAccess').timeout(const Duration(seconds: 4)) == true;

  Future<Map<String, bool>?> presence(List<String> ids) async {
    final result = await channel
        .invokeMapMethod<String, bool>('v5Presence', {'ids': ids})
        .timeout(const Duration(seconds: 4));
    return result == null || result.length != ids.length || !ids.every(result.containsKey) ? null : Map.of(result);
  }

  Future<T> request<T>(Future<T> call) => call.timeout(const Duration(seconds: 30));

  Future<void> authenticate({required bool requireIdleQueue}) async {
    check();
    final account = await request(service.apiService.usersApi.getMyUser(abortTrigger: cancellation.future));
    if (account?.id != user.id || !sameAccount) {
      throw const _Hold(_signIn);
    }
    if (!await fullAccess()) {
      throw const _Hold('Full Photos access is required. Limited access is never treated as a deletion.');
    }
    if (requireIdleQueue) {
      for (final group in [kBackupGroup, kBackupLivePhotoGroup]) {
        if ((await request(service.uploads.getActiveTasks(group))).isNotEmpty) {
          throw const _Hold('iOS backup uploads are still active. Wait for them to finish before uploading here.');
        }
      }
    }
    check();
  }

  Future<void> refresh() async {
    check();
    if (!await service.sync.syncRemote().timeout(const Duration(seconds: 60))) {
      throw const _Hold('Server index did not refresh. Check sign-in and connection. No further changes.');
    }
    check();
  }

  Future<void> requireTrash() async {
    check();
    final features = await request(
      service.apiService.serverInfoApi.getServerFeatures(abortTrigger: cancellation.future),
    );
    if (features?.trash != true) {
      throw const _Hold('Server Trash is not enabled. Permanent deletion is blocked.');
    }
    check();
  }

  Future<api.AssetResponseDto> info(String id) async {
    check();
    final item = await request(service.apiService.assetsApi.getAssetInfo(id, abortTrigger: cancellation.future));
    if (item == null || item.id != id || item.ownerId != user.id) {
      throw const _Hold('Server item or owner not verified.');
    }
    check();
    return item;
  }

  Future<V5Remote> remote(String id, {String? cardName}) async {
    final item = await info(id);
    if (cardName != null && item.originalFileName != cardName) {
      throw const _Hold('Test card name changed. Verification stopped.');
    }
    return (
      owner: item.ownerId,
      id: item.id,
      checksum: item.checksum,
      trashed: item.isTrashed,
      eligible:
          item.libraryId.orElse(null) == null &&
          !item.isOffline &&
          !item.isEdited &&
          item.livePhotoVideoId.orElse(null) == null &&
          (item.visibility == api.AssetVisibility.timeline || item.visibility == api.AssetVisibility.archive),
    );
  }

  Future<void> execute(V5Action action, List<V5Selected> selection, bool organizeAlbums) async {
    final proof = V5SyncService.proof;
    final pilot = const {V5Action.createCard, V5Action.trashCard, V5Action.checkCard}.contains(action);
    final pending = proof?.pending;
    final verify =
        action == V5Action.verifyOnly ||
        pending != null &&
            (action == V5Action.checkCard && !proof!.passed || action == V5Action.reviewTrash && proof!.passed);
    if (verify && pending == null) {
      throw const _Hold('No saved removal receipt for this account. Verification did not request a deletion.');
    }
    if (!verify && !pilot && proof?.passed != true) {
      throw const _Hold('Test deletion first. No library changes.');
    }
    if (pilot && proof?.passed == true) {
      throw const _Hold('Test already passed.');
    }
    if (pending != null && !verify && action != V5Action.closeReview) {
      throw const _Hold('Finish the pending review in Backup with Verify removal only.');
    }
    if (action == V5Action.onResume && !IosBackup.enabled(user.id)) {
      throw const _Hold('Automatic backup is off. No album or favourite changes.');
    }
    trial = action == V5Action.trial;
    if (trial && IosBackup.enabled(user.id)) {
      throw const _Hold('Turn off automatic backup before the two-photo trial.');
    }
    requiredProof = proof?.encode();
    awaitingVerification = verify;
    progress('Checking account and Photos access…');
    await authenticate(
      requireIdleQueue: pilot || action == V5Action.latest || action == V5Action.trial || verify && !proof!.passed,
    );
    if (action == V5Action.closeReview) {
      if (pending == null || !proof!.passed) {
        throw const _Hold('No ordinary review to close.');
      }
      final state = await _MirrorState.load(user.id, endpoint);
      check();
      if (await confirm(
            'Close without verification?',
            'Use this if you restored a copy or cannot finish the review. Discards this receipt without marking removal verified. Keeps any remaining phone copies. Does not delete or restore anything.',
            'Close review',
          ) !=
          true) {
        throw const _Hold('Receipt kept. Use Verify removal only.');
      }
      check();
      state.declined.addAll(pending.pairs.map((p) => p.local));
      await state.save();
      check();
      await Store.put(StoreKey.v5Proof, proof.closeUnverifiedReview().encode());
      notes.add('Review closed without verification. No photo changed. Check both trashes separately.');
      return;
    }
    if (verify) {
      // Do not rebuild the pair list from a now-missing local index row. Only
      // the acknowledged ids can be checked. No other work in this pass.
      final state = proof!.passed ? await _MirrorState.load(user.id, endpoint) : null;
      check();
      await reviewPairs(pending!.pairs, '', state: state);
      return;
    }
    if (pilot) {
      await requireTrash();
      return testCard(action, proof);
    }
    progress('Refreshing indexes…');
    await service.sync.syncLocalChecked().timeout(const Duration(seconds: 60));
    await refresh();
    final state = await _MirrorState.load(user.id, endpoint);
    check();
    if (action == V5Action.trial) {
      await uploadTrial(state);
      return;
    }
    if (action == V5Action.selectedTrash) {
      await trashSelection(selection, state);
      return;
    }
    if (action == V5Action.reviewTrash) {
      await requireTrash();
      await mirror(state, review: true);
      return;
    }
    if (action == V5Action.latest) {
      await uploadLatest(state);
      await refresh(); // never organise a just-uploaded item from a stale server index
    }
    if (action != V5Action.organize) {
      await mirror(state, review: false);
    }
    if (organizeAlbums) {
      await syncAlbums();
    }
    notes.add('Finished this pass. Automatic backup uses the Backup switch.');
  }

  Future<void> testCard(V5Action action, V5Proof? saved) async {
    var proof = saved;
    if (action == V5Action.createCard) {
      if (proof?.remote != null) {
        throw const _Hold('Use the existing test card.');
      }
      await byteLimit(testCard: true);
      if (proof == null) {
        final ok = await confirm(
          'Create one test card?',
          'Adds one generated, labelled PNG to Photos and uploads only that card to your Immich account. No albums or other photos are touched.',
          'Create card',
        );
        if (ok != true) {
          throw const _Hold('Test cancelled.');
        }
        check();
        final data = await channel.invokeMapMethod<String, dynamic>('v5Fixture');
        if (data == null || !sameAccount) {
          throw const _Hold('No test card details returned.');
        }
        proof = V5Proof.fixture(
          owner: user.id,
          endpoint: endpoint,
          local: data['id'] as String,
          name: data['name'] as String,
          checksum: data['checksum'] as String,
        );
        await Store.put(StoreKey.v5Proof, proof.encode());
        requiredProof = proof.encode();
      }
      final p = proof;
      final remoteId = await withExport(p.local, v5MiB, (file) async {
        if (file.checksum != p.checksum || file.motion != null || file.video) {
          throw const _Hold('Card bytes changed. The test cannot use another photo.');
        }
        return send(p.local, file, testName: p.name);
      });
      final server = await remote(remoteId);
      if ((await info(remoteId)).originalFileName != p.name) {
        throw const _Hold('Test name mismatch.');
      }
      check();
      await Store.put(StoreKey.v5Proof, p.uploaded(server).encode());
      notes.add('Test card verified on server. Use only ${p.name} for the deletion checks.');
      return;
    }
    if (proof == null || proof.remote == null) {
      throw const _Hold('Create and verify the test card first.');
    }
    final p = proof;
    final target = p.pair;
    final before = await remote(target.remote, cardName: p.name);
    if (!before.eligible || before.checksum != p.checksum) {
      throw const _Hold('Test original changed or protected. No delete.');
    }
    final found = await presence([target.local]);
    if (found == null || !await fullAccess()) {
      throw const _Hold('Cannot verify the test card in Photos. Nothing changed.');
    }
    check();
    if (found[target.local] != true) {
      final live = await remote(target.remote, cardName: p.name);
      if (live != before) {
        throw const _Hold('Server test card changed during the check. Nothing removed.');
      }
      if (before.trashed) {
        throw const _Hold(
          'No iOS removal receipt. Build 7 did not save one. Absence cannot unlock sync. '
          'Recover only the labelled card in Apple Photos → Recently Deleted. Leave the server card in Trash, '
          'then tap Check deletion and review just that card. If unavailable, forget the incomplete test and create a new card.',
        );
      }
      throw const _Hold(
        'The card is absent from active Photos and still live on the server. Recover just the card from Recently Deleted before testing server Trash.',
      );
    }
    if (action == V5Action.trashCard) {
      if (before.trashed) {
        throw const _Hold('Already in server Trash. Choose Check deletion.');
      }
      if (await confirm(
            'Trash test on server?',
            'Move only ${p.name} to server Trash. Photos is not touched yet.',
            'Trash test',
          ) !=
          true) {
        throw const _Hold('Test cancelled.');
      }
      await requireTrash();
      final phone = await localProof(target.local);
      if (phone?.checksum != p.checksum ||
          !await fullAccess() ||
          await remote(target.remote, cardName: p.name) != before) {
        throw const _Hold('Test card changed. No delete.');
      }
      check();
      await request(service.assets.delete([target.remote], false));
      final after = await remote(target.remote, cardName: p.name);
      if (!after.trashed || !after.eligible || after.checksum != p.checksum) {
        throw const _Hold('Waiting for server Trash. Recheck later.');
      }
      notes.add('Test card confirmed in server Trash. Now check deletion.');
      return;
    }
    if (!before.trashed) {
      throw const _Hold('The exact test card is still live on the server. No phone delete.');
    }
    await reviewPairs([target], 'Only the generated test card: ${p.name}');
  }
}
