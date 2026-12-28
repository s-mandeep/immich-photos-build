// The production runner, an in-memory Drift store, an isolated PhotoKit channel
// double, and a fake server that can only soft-trash the exact generated fixture.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/album/album.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/models/user.model.dart';
import 'package:immich_mobile/domain/services/ios_backup.service.dart';
import 'package:immich_mobile/domain/services/library_link.service.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/domain/services/v5_sync.service.dart';
import 'package:immich_mobile/domain/utils/background_sync.dart';
import 'package:immich_mobile/domain/utils/v5_guard.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/platform/connectivity_api.g.dart';
import 'package:immich_mobile/repositories/album_api_repository.dart';
import 'package:immich_mobile/repositories/asset_api.repository.dart';
import 'package:immich_mobile/repositories/asset_media.repository.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/utils/fork_native.dart';
import 'package:mocktail/mocktail.dart';
import 'package:openapi/api.dart' as api;

import '../fixtures/asset.stub.dart';
import '../fixtures/v5_review.dart';
import '../infrastructure/repository.mock.dart';
import '../mocks/asset_entity.mock.dart';
import '../service.mocks.dart';

class _Api extends Mock implements ApiService {}

class _Users extends Mock implements api.UsersApi {}

class _Assets extends Mock implements api.AssetsApi {}

class _Server extends Mock implements api.ServerApi {}

class _User extends Mock implements api.UserAdminResponseDto {}

class _Info extends Mock implements api.AssetResponseDto {}

class _Features extends Mock implements api.ServerFeaturesDto {}

class _Space extends Mock implements api.ServerStorageResponseDto {}

class _Stacks extends Mock implements api.StacksApi {}

class _Trash extends Mock implements api.TrashApi {}

class _Sync extends Mock implements BackgroundSyncManager {}

class _Uploads extends Mock implements UploadRepository {}

class _Deletes extends Mock implements AssetApiRepository {}

class _Media extends Mock implements AssetMediaRepository {}

class _Albums extends Mock implements AlbumApiRepository {}

class _AlbumCatalog extends Mock implements api.AlbumsApi {}

class _Network extends Mock implements ConnectivityApi {}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('immich.fork/mirror');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const owner = 'test-owner';
  const local = 'test-local';
  const remote = 'test-server';
  const name = 'IMMICH-V5-TEST-00000000-0000-4000-8000-000000000005.png';
  const endpoint = 'https://test.invalid/api';
  final payload = utf8.encode('disposable photo fixture only');
  final digest = base64Encode(sha1.convert(payload).bytes);
  late Drift db;
  late StoreService store;
  late V5SyncService service;
  late _Users users;
  late _Api client;
  late _Server server;
  late _Space space;
  late int? phoneBytes;
  late _Assets assets;
  late _Albums albums;
  late _AlbumCatalog catalog;
  late _Info item;
  late _Features features;
  late _Network network;
  late _Media media;
  late _Deletes deletes;
  late _Sync sync;
  late _Uploads uploads;
  late bool serverTrash;
  late bool phonePresent;
  late bool permitted;
  late bool acknowledged;
  late int presenceChecks;
  late int staleReads;
  late Future<void> Function()? onAcknowledged;
  late Object? Function(int)? readAfter;
  late bool uploaded;
  late bool dropReply;
  late bool phoneStar;
  late bool allowIndex;
  late Directory root;
  late DateTime captured;
  late List<String> log;
  late List<File> temps;
  late V5Proof proof;

  Future<String> run(V5Action action) => service.run(action, progress: (_) {}, confirm: (a, b, c) async => true);

  setUpAll(() {
    registerFallbackValue(api.AssetBulkUploadCheckDto());
    registerFallbackValue(File('unused.png'));
    registerFallbackValue(<String, String>{});
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    db = Drift(NativeDatabase.memory());
    store = await StoreService.init(storeRepository: StoreRepository(db), listenUpdates: false);
    await SettingsRepository.ensureInitialized(db);
    await store.put(
      StoreKey.currentUser,
      UserDto(id: owner, email: 'fixture@test.invalid', name: 'Fixture', profileChangedAt: DateTime.utc(2026)),
    );
    await store.put(StoreKey.serverEndpoint, endpoint);
    await store.put(StoreKey.deviceId, 'fixture-device');
    client = _Api();
    users = _Users();
    final account = _User();
    server = _Server();
    features = _Features();
    assets = _Assets();
    catalog = _AlbumCatalog();
    albums = _Albums();
    network = _Network();
    space = _Space();
    phoneBytes = 2000 * v5MiB;
    item = _Info();
    media = _Media();
    deletes = _Deletes();
    uploads = _Uploads();
    sync = _Sync();
    log = [];
    temps = [];
    serverTrash = false;
    phonePresent = true;
    permitted = true;
    acknowledged = true;
    presenceChecks = 0;
    staleReads = 0;
    onAcknowledged = null;
    readAfter = null;
    uploaded = false;
    dropReply = false;
    phoneStar = false;
    allowIndex = false;
    captured = DateTime.now().toUtc().subtract(const Duration(minutes: 2));
    root = await Directory.systemTemp.createTemp('v5-state-');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(paths, (call) async => root.path);
    when(() => client.apiClient).thenReturn(api.ApiClient(basePath: endpoint));
    when(() => client.usersApi).thenReturn(users);
    when(() => client.serverInfoApi).thenReturn(server);
    when(() => client.assetsApi).thenReturn(assets);
    when(() => client.albumsApi).thenReturn(catalog);
    when(() => account.id).thenReturn(owner);
    when(() => users.getMyUser(abortTrigger: any(named: 'abortTrigger'))).thenAnswer((_) async => account);
    when(() => features.trash).thenReturn(true);
    when(() => server.getServerFeatures(abortTrigger: any(named: 'abortTrigger'))).thenAnswer((_) async => features);
    when(
      () => network.getCapabilities(),
    ).thenAnswer((_) async => [NetworkCapability.wifi, NetworkCapability.unmetered]);
    when(() => space.diskAvailableRaw).thenReturn(4000 * v5MiB);
    when(() => space.diskUseRaw).thenReturn(8000 * v5MiB);
    when(() => server.getStorage(abortTrigger: any(named: 'abortTrigger'))).thenAnswer((_) async => space);
    when(() => uploads.getActiveTasks(any())).thenAnswer((_) async => []);
    when(() => assets.checkBulkUpload(any(), abortTrigger: any(named: 'abortTrigger'))).thenAnswer((call) async {
      final part = (call.positionalArguments.single as api.AssetBulkUploadCheckDto).assets.single;
      expect(part.checksum, digest);
      log.add('check');
      return api.AssetBulkUploadCheckResponseDto(
        results: [
          if (!uploaded)
            api.AssetBulkUploadCheckResult(id: part.id, action: api.AssetUploadAction.accept)
          else
            api.AssetBulkUploadCheckResult(
              id: part.id,
              action: api.AssetUploadAction.reject,
              assetId: const api.Optional.present(remote),
              reason: const api.Optional.present(api.AssetRejectReason.duplicate),
              isTrashed: api.Optional.present(serverTrash),
            ),
        ],
      );
    });
    when(
      () => uploads.uploadFile(
        file: any(named: 'file'),
        originalFileName: name,
        fields: any(named: 'fields'),
        cancelToken: any(named: 'cancelToken'),
        logContext: 'v5 foreground',
        retryTransport: false,
      ),
    ).thenAnswer((call) async {
      expect(await (call.namedArguments[#file] as File).readAsBytes(), payload);
      expect((call.namedArguments[#fields] as Map)['deviceAssetId'], local);
      expect(V5SyncService.proof?.local, local);
      log.add('upload');
      uploaded = true;
      return dropReply
          ? UploadResult.error(errorMessage: 'unknown outcome')
          : UploadResult.success(remoteAssetId: remote);
    });
    when(() => item.id).thenReturn(remote);
    when(() => item.ownerId).thenReturn(owner);
    when(() => item.checksum).thenReturn(digest);
    when(() => item.originalFileName).thenReturn(name);
    when(() => item.isTrashed).thenAnswer((_) => serverTrash);
    when(() => item.isOffline).thenReturn(false);
    when(() => item.isEdited).thenReturn(false);
    when(() => item.visibility).thenReturn(api.AssetVisibility.timeline);
    when(() => item.libraryId).thenReturn(const api.Optional.absent());
    when(() => item.livePhotoVideoId).thenReturn(const api.Optional.absent());
    when(() => assets.getAssetInfo(remote, abortTrigger: any(named: 'abortTrigger'))).thenAnswer((_) async => item);
    when(() => deletes.delete([remote], false)).thenAnswer((_) async {
      log.add('soft-trash');
      serverTrash = true;
    });
    when(() => media.removeReviewed([local], {local: 7})).thenAnswer((_) async {
      if (!serverTrash || !permitted || !acknowledged) {
        return [];
      }
      log.add('phone-delete');
      phonePresent = false;
      await onAcknowledged?.call();
      return [local];
    });
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'v5AlbumCatalog':
          if (!allowIndex) {
            throw StateError('Unexpected album access');
          }
          return [
            {'id': 'source', 'name': 'Test album', 'kind': 'regular'},
          ];
        case 'v5Members':
          expect(call.arguments['album'], 'source');
          expect(call.arguments['ids'], [local]);
          return [local];
        case 'setFavorite':
          expect(call.arguments['ids'], [local]);
          phoneStar = call.arguments['favorite'] as bool;
          log.add('star');
          return [local];
        case 'freeBytes':
          return phoneBytes;
        case 'v5Fixture':
          log.add('create');
          return {'id': local, 'name': name, 'checksum': digest};
        case 'fullAccess':
          return permitted;
        case 'v5Presence':
          expect(call.arguments['ids'], [local]);
          if (log.contains('phone-delete')) {
            presenceChecks++;
            if (readAfter != null) {
              return readAfter!(presenceChecks);
            }
            if (presenceChecks <= staleReads) {
              return {local: true};
            }
          }
          return {local: phonePresent};
        case 'v5Inspect':
          return {
            if (phonePresent) local: {'favorite': phoneStar, 'modifiedMs': 7, 'deletable': true},
          };
        case 'v5Export':
          if (call.arguments['id'] != local || !phonePresent) {
            throw StateError('Unexpected photo id');
          }
          final f = File(
            '${Directory.systemTemp.path}${Platform.pathSeparator}immich-v5-fixture-$pid-${DateTime.now().microsecondsSinceEpoch}',
          );
          await f.create(exclusive: true);
          temps.add(f);
          await f.writeAsBytes(payload);
          return {
            'path': f.path,
            'name': name,
            'bytes': payload.length,
            'checksum': digest,
            'favorite': false,
            'isVideo': false,
            'createdMs': captured.millisecondsSinceEpoch,
            'modifiedMs': 7,
          };
        default:
          throw StateError('No other PhotoKit access permitted: ${call.method}');
      }
    });
    service = V5SyncService(db, client, sync, uploads, deletes, albums, media, network);
    proof = V5Proof.fixture(
      owner: owner,
      endpoint: endpoint,
      local: local,
      name: name,
      checksum: digest,
    ).uploaded((owner: owner, id: remote, checksum: digest, trashed: false, eligible: true));
  });

  tearDown(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(paths, null);
    debugDefaultTargetPlatformOverride = null;
    for (final file in temps) {
      if (file.existsSync()) {
        await file.delete();
      }
    }
    await store.dispose();
    await db.close();
    await root.delete(recursive: true);
  });

  test('phone capacity falls back in order on null, zero or error, but honours a real low value', () async {
    final sources = <String>[];
    final replies = <Object?>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'freeBytes');
      sources.add(call.arguments as String);
      final value = replies.removeAt(0);
      if (value is Exception) {
        throw value;
      }
      return value;
    });
    for (final first in <Object?>[null, 0, PlatformException(code: 'unavailable')]) {
      sources.clear();
      replies.addAll([first, 7 * 1000 * 1000 * 1000]);
      expect(await ForkNative.freeBytes(), 7 * 1000 * 1000 * 1000);
      expect(sources, ['importantUsage', 'volumeAvailableCapacity']);
    }
    sources.clear();
    replies.addAll([null, 0, 9 * v5MiB]);
    expect(await ForkNative.freeBytes(), 9 * v5MiB);
    expect(sources, ['importantUsage', 'volumeAvailableCapacity', 'systemFreeSize']);
    sources.clear();
    replies.add(17);
    expect(await ForkNative.freeBytes(), 17);
    expect(sources, ['importantUsage']);
    replies.addAll([null, 0, -1]);
    expect(await ForkNative.freeBytes(), isNull);
  });

  for (final value in <int?>[null, 0, 7 * 1000 * 1000 * 1000]) {
    test('phone $value: bounded test card succeeds with actual server headroom', () async {
      phoneBytes = value;
      when(() => space.diskAvailableRaw).thenReturn(3_707_400_192);
      when(() => space.diskUseRaw).thenReturn(19_168_149_504);
      final message = await run(V5Action.createCard);
      expect(message, contains('verified on server'));
      expect(message, contains(value == null || value == 0 ? 'Phone free: unknown' : '$value B'));
      expect(message, contains('${space.diskAvailableRaw} B'));
      expect(message, contains('${space.diskUseRaw} B'));
      expect(log, ['create', 'check', 'upload']);
      expect(V5SyncService.proof?.passed, isFalse);
    });
  }

  test('known low phone and full server block with both readings and the precise cause', () async {
    phoneBytes = 20 * v5MiB;
    final phoneHold = await run(V5Action.createCard);
    expect(phoneHold, contains('Phone space guard'));
    expect(phoneHold, contains('$phoneBytes B'));
    expect(phoneHold, contains('${space.diskAvailableRaw} B'));
    phoneBytes = 7 * 1000 * 1000 * 1000;
    when(() => space.diskAvailableRaw).thenReturn(0);
    final serverHold = await run(V5Action.createCard);
    expect(serverHold, contains('Server space guard'));
    expect(serverHold, contains('Server free: 0.0 MiB (0 B)'));
    expect(serverHold, contains('$phoneBytes B'));
    expect(log, isEmpty);
  });

  test('null server response, permission error and timeout stay unknown, not insufficient', () async {
    for (final cause in ['empty response', 'HTTP 403', 'timed out']) {
      when(() => server.getStorage(abortTrigger: any(named: 'abortTrigger'))).thenAnswer((_) async {
        if (cause == 'HTTP 403') {
          throw api.ApiException(403, 'private response');
        }
        if (cause == 'timed out') {
          throw TimeoutException('private response');
        }
        return null;
      });
      final message = await run(V5Action.createCard);
      expect(message, contains('Server storage unknown'));
      expect(message, contains(cause));
      expect(message, contains('$phoneBytes B'));
      expect(message, contains('Server free: unknown'));
      expect(message, isNot(contains('nsufficient')));
      expect(message, isNot(contains('private response')));
    }
    expect(log, isEmpty);
  });

  test('ordinary uploads need matching proof, enabled backup, known space and pending-byte allowance', () async {
    final guard = IosUploadGuard(client);
    Future<String?> check({int queued = 0}) => guard.check(remote, bytes: v5MiB, queued: queued, automatic: true);
    await SettingsRepository.instance.write(.backupEnabled, true);
    expect(await check(), contains('locked'));
    expect(await service.organize(), contains('Test deletion first'));
    expect(await service.organize(onResume: true), contains('Test deletion first'));
    final link = LibraryLinkService(db: db, assetApi: deletes, albumApi: albums, api: client);
    await expectLater(link.link((_) {}), throwsStateError);
    verifyZeroInteractions(sync);
    verifyZeroInteractions(albums);
    await store.put(StoreKey.v5Proof, (await reviewedFixture(proof)).encode());
    expect(await check(), isNull);
    expect(guard.current('old-proof', automatic: true), isFalse);
    phoneBytes = null;
    expect(await check(), contains('Phone storage unknown'));
    expect(IosBackup.reportFor(store.tryGet(StoreKey.backupSpaceHold)), contains('Phone free: unknown'));
    phoneBytes = 7 * 1000 * 1000 * 1000;
    when(() => space.diskAvailableRaw).thenReturn(1500 * v5MiB);
    when(() => space.diskUseRaw).thenReturn(8500 * v5MiB);
    expect(await check(queued: 36 * v5MiB), contains('Server space guard'));
    expect(await check(queued: -1), contains('pending uploads'));
    expect(await check(queued: 35 * v5MiB), isNull);
    expect(IosBackup.reportFor(store.tryGet(StoreKey.backupSpaceHold)), isEmpty);
    await SettingsRepository.instance.write(.backupEnabled, false);
    expect(await check(), contains('locked'));
    expect(await guard.check(remote, bytes: v5MiB, automatic: false), isNull);
    await store.put(StoreKey.serverEndpoint, 'other');
    expect(guard.current(remote, automatic: false), isFalse);
  });

  test(
    'actual foreground and background services refuse an old switch, respect storage, upload after proof and stop again',
    () async {
      final guard = IosUploadGuard(client);
      final storage = MockStorageRepository();
      final backup = MockBackupRepository();
      final entity = MockAssetEntity();
      final assetService = MockAssetService();
      final fg = ForegroundUploadService(uploads, storage, backup, network, media, assetService, iosGuard: guard);
      final bg = BackgroundUploadService(
        uploads,
        storage,
        MockLocalAssetRepository(),
        backup,
        media,
        assetService,
        iosGuard: guard,
      );
      addTearDown(bg.dispose);
      final asset = LocalAssetStub.image1.copyWith(id: local, checksum: digest);
      final file = File('${root.path}${Platform.pathSeparator}fixture.jpg');
      await file.writeAsBytes(payload);
      when(() => backup.getCandidates(owner)).thenAnswer((_) async => [asset]);
      when(() => storage.getAssetEntityForAsset(asset)).thenAnswer((_) async => entity);
      when(() => storage.isAssetAvailableLocally(local)).thenAnswer((_) async => true);
      when(() => storage.clearCache()).thenAnswer((_) async {});
      when(() => storage.getFileForAsset(local)).thenAnswer((_) async => file);
      when(() => entity.isLivePhoto).thenReturn(false);
      when(() => media.getOriginalFilename(local)).thenAnswer((_) async => 'fixture.jpg');
      when(() => assetService.getLocalAsset(local)).thenAnswer((_) async => null);
      when(() => assetService.stackEditedUpload(any(), any(), any())).thenAnswer((_) async {});
      when(() => uploads.getTaskRecords(any())).thenAnswer((_) async => []);
      final queued = <UploadTask>[];
      when(() => uploads.enqueueBackgroundAll(any())).thenAnswer((call) async {
        queued.addAll(call.positionalArguments.single as List<UploadTask>);
        return [true];
      });
      when(
        () => uploads.uploadFile(
          file: file,
          originalFileName: 'fixture.jpg',
          fields: any(named: 'fields'),
          cancelToken: any(named: 'cancelToken'),
          onProgress: any(named: 'onProgress'),
          logContext: any(named: 'logContext'),
        ),
      ).thenAnswer((call) async {
        log.add('foreground');
        return UploadResult.success(remoteAssetId: remote);
      });
      final holds = <String>[];
      Future<void> foreground() => fg.uploadCandidates(
        owner,
        Completer<void>(),
        callbacks: UploadCallbacks(onError: (_, reason) => holds.add(reason)),
      );
      await SettingsRepository.instance.write(.backupEnabled, true);
      await foreground();
      expect(await bg.uploadBackupCandidates(owner), 0);
      verifyZeroInteractions(backup);
      await store.put(StoreKey.v5Proof, (await reviewedFixture(proof)).encode());
      when(() => space.diskAvailableRaw).thenReturn(10 * v5MiB);
      await foreground();
      expect(await bg.uploadBackupCandidates(owner), 0);
      expect(log, isEmpty);
      expect(holds.single, contains('Server space guard'));
      expect(queued, isEmpty);
      when(() => space.diskAvailableRaw).thenReturn(4000 * v5MiB);
      await foreground();
      expect(log, ['foreground']);
      expect(await bg.uploadBackupCandidates(owner), 1);
      expect(jsonDecode(queued.single.metaData)['proof'], remote);
      expect(queued.single.fields.containsKey('proof'), isFalse);
      expect(queued.single.requiresWiFi, isTrue);
      final stale = queued.single;
      await SettingsRepository.instance.write(.backupEnabled, false);
      expect(await bg.enqueueTasks([stale]), [false]);
      await foreground();
      expect(await bg.uploadBackupCandidates(owner), 0);
      expect(queued, hasLength(1));
      expect(log, ['foreground']);
    },
  );

  test('real Drift: after proof, one fresh item and one album, star, review and restore remain separate', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    serverTrash = true;
    expect(await run(V5Action.checkCard), contains('Passed:'));
    // Simulate the user recovering the same disposable card from both trash stores.
    phonePresent = true;
    serverTrash = false;
    uploaded = true;
    allowIndex = true;
    log.clear();
    final user = store.get(StoreKey.currentUser);
    await db.customStatement('INSERT INTO user_entity(id,name,email) VALUES(?,?,?)', [owner, user.name, user.email]);
    await db.customStatement('INSERT INTO local_album_entity(id,name,backup_selection) VALUES(?,?,0)', [
      'source',
      'Test album',
    ]);
    await db.customStatement('INSERT INTO local_asset_entity(id,name,type,created_at) VALUES(?,?,1,?)', [
      local,
      name,
      captured.toIso8601String(),
    ]);
    await db.customStatement('INSERT INTO local_album_asset_entity(asset_id,album_id) VALUES(?,?)', [local, 'source']);
    final created = RemoteAlbum(
      id: 'target',
      name: 'Test album',
      ownerId: owner,
      description: '',
      createdAt: captured,
      updatedAt: captured,
      isActivityEnabled: false,
      order: AlbumAssetOrder.asc,
      assetCount: 1,
      ownerName: 'Fixture',
      isShared: false,
    );
    when(() => item.isFavorite).thenReturn(true);
    when(() => catalog.getAllAlbums(abortTrigger: any(named: 'abortTrigger'))).thenAnswer((_) async => []);
    when(() => albums.createDriftAlbum('Test album', user, assetIds: any(named: 'assetIds'))).thenAnswer((
      invocation,
    ) async {
      expect(invocation.namedArguments[#assetIds], {remote});
      log.add('album');
      return created;
    });
    when(() => sync.syncLocalChecked()).thenAnswer((_) async {});
    when(() => sync.syncRemote()).thenAnswer((_) async {
      if (log.contains('check')) {
        await db.customStatement(
          'INSERT OR IGNORE INTO remote_asset_entity(id,name,type,owner_id,checksum,visibility,is_favorite) VALUES(?,?,1,?,?,0,1)',
          [remote, name, owner, digest],
        );
      }
      if (log.contains('album')) {
        await db.customStatement('INSERT OR IGNORE INTO remote_album_entity(id,name,"order") VALUES(?,?,0)', [
          'target',
          'Test album',
        ]);
        await db.customStatement('INSERT OR IGNORE INTO remote_album_asset_entity(album_id,asset_id) VALUES(?,?)', [
          'target',
          remote,
        ]);
      }
      return true;
    });
    final report = await run(V5Action.latest);
    expect(report, contains('Media: 1 confirmed'));
    expect(report, contains('Albums: 1/1 additions confirmed'));
    expect(report, contains('Favourites: 1 confirmed'));
    expect(log, ['check', 'star', 'album']);
    expect(phoneStar, true);
    expect(phonePresent, true);
    expect((await db.localAssetRepository.getById(local))?.checksum, digest);
    // A server deletion is not a blanket licence to remove photos on sync.
    serverTrash = true;
    await db.customStatement('UPDATE remote_asset_entity SET deleted_at = ? WHERE id = ?', [
      captured.toIso8601String(),
      remote,
    ]);
    expect(await run(V5Action.metadata), contains('1 pending Trash reviews. Phone untouched.'));
    expect(phonePresent, true);
    expect(await run(V5Action.reviewTrash), contains('Phone review: 1 removed'));
    expect(phonePresent, false);
    expect(log, ['check', 'star', 'album', 'phone-delete']);
    verifyZeroInteractions(deletes);
  });

  test('a lost upload reply is resolved by digest and readback, not a second upload or a new card', () async {
    dropReply = true;
    expect(await run(V5Action.createCard), contains('not confirmed'));
    expect(V5SyncService.proof?.remote, isNull);
    expect(V5SyncService.proof?.passed, false);
    expect(log, ['create', 'check', 'upload']);
    expect(await run(V5Action.createCard), contains('verified on server'));
    expect(log, ['create', 'check', 'upload', 'check']);
    expect(V5SyncService.proof?.remote, remote);
    expect(V5SyncService.proof?.passed, false);
    expect(temps.any((file) => file.existsSync()), false);
    verifyZeroInteractions(sync);
    verifyZeroInteractions(media);
    verifyZeroInteractions(deletes);
  });

  test('the pilot stops before creation on metered networks, disabled Trash or a cancelled prompt', () async {
    when(() => network.getCapabilities()).thenAnswer((_) async => [NetworkCapability.cellular]);
    expect(await run(V5Action.createCard), contains('unmetered'));
    when(
      () => network.getCapabilities(),
    ).thenAnswer((_) async => [NetworkCapability.wifi, NetworkCapability.unmetered]);
    when(() => features.trash).thenReturn(false);
    expect(await run(V5Action.createCard), contains('Permanent deletion is blocked'));
    when(() => features.trash).thenReturn(true);
    expect(
      await service.run(V5Action.createCard, confirm: (_, _, _) async => null, progress: (_) {}),
      contains('cancelled'),
    );
    expect(log, isEmpty);
    expect(V5SyncService.proof, isNull);
  });

  test('a native phone-only deletion never trashes the server copy and cannot pass the pilot', () async {
    expect(await run(V5Action.createCard), contains('verified on server'));
    phonePresent = false;
    expect(await run(V5Action.checkCard), contains('absent from active Photos and still live'));
    expect(await run(V5Action.trashCard), contains('Recover just the card'));
    phonePresent = true;
    expect(await run(V5Action.checkCard), contains('still live on the server'));
    expect(serverTrash, false);
    expect(V5SyncService.proof?.passed, false);
    verifyZeroInteractions(deletes);
    verifyZeroInteractions(media);
  });

  test('restoring server Trash during review aborts removal of the disposable phone copy', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    serverTrash = true;
    final message = await service.run(
      V5Action.checkCard,
      progress: (_) {},
      confirm: (_, _, _) async {
        serverTrash = false;
        return true;
      },
    );
    expect(message, contains('remains locked'));
    expect(V5SyncService.proof?.passed, false);
    expect(phonePresent, true);
    verifyZeroInteractions(media);
  });

  test('iOS rejects server purge calls and overlarge trash batches without sending them', () async {
    final trash = _Trash();
    final repo = AssetApiRepository(assets, _Stacks(), trash);
    await expectLater(repo.delete([remote], true), throwsStateError);
    await expectLater(repo.delete(List.generate(v5DeleteLimit + 1, (i) => 'test-$i'), false), throwsStateError);
    await expectLater(repo.emptyTrash(), throwsStateError);
    verifyZeroInteractions(assets);
    verifyZeroInteractions(trash);
  });

  test('a prior or broken proof does not start bulk operations, even on a different account', () async {
    for (final raw in ['', '{', proof.encode()]) {
      await store.put(StoreKey.v5Proof, raw);
      for (final action in [
        V5Action.trial,
        V5Action.closeReview,
        V5Action.latest,
        V5Action.metadata,
        V5Action.reviewTrash,
        V5Action.selectedTrash,
      ]) {
        expect(await run(action), contains('Test deletion first'));
      }
    }
    verifyZeroInteractions(sync);
    verifyZeroInteractions(media);
    verifyZeroInteractions(deletes);
    verifyZeroInteractions(uploads);
  });
  test(
    'a generated disposable pair is soft-trashed first, checked twice and removed locally only after consent',
    () async {
      await store.put(StoreKey.v5Proof, proof.encode());
      expect(await run(V5Action.checkCard), contains('still live'));
      expect(log, isEmpty);
      expect(await run(V5Action.trashCard), contains('confirmed in server Trash'));
      expect(log, ['soft-trash']);
      expect(V5SyncService.proof?.passed, false);
      expect(await run(V5Action.checkCard), contains('Passed:'));
      expect(log, ['soft-trash', 'phone-delete']);
      expect(presenceChecks, 2);
      expect(temps.length, 3);
      expect(temps.any((file) => file.existsSync()), false);
      expect(V5SyncService.proof?.passed, true);
      verifyNever(() => deletes.delete(any(), true));
      verifyZeroInteractions(sync);
    },
  );
  test('web trash with an iOS refusal remains locked; retry checks the same id', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    serverTrash = true;
    acknowledged = false;
    expect(await run(V5Action.checkCard), contains('remains locked'));
    expect(V5SyncService.proof?.passed, false);
    expect(phonePresent, true);
    acknowledged = true;
    expect(await run(V5Action.checkCard), contains('Passed:'));
    verifyZeroInteractions(deletes);
    expect(log, ['phone-delete']);
  });
  test('build 7: missing phone with matching Trash never passes; recover only that card and review anew', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    serverTrash = true;
    phonePresent = false;
    expect(await run(V5Action.verifyOnly), contains('No saved removal receipt'));
    final report = await run(V5Action.checkCard);
    expect(report, contains('Build 7 did not save one'));
    expect(report, contains('Recover only the labelled card'));
    expect(IosBackup.allowed(), false);
    expect(V5SyncService.proof?.pending, isNull);
    verifyZeroInteractions(media);
    verifyZeroInteractions(deletes);
    phonePresent = true;
    staleReads = 1;
    await SettingsRepository.instance.write(.backupEnabled, true);
    expect(await run(V5Action.checkCard), contains('Passed:'));
    expect(IosBackup.allowed(), true);
    expect(IosBackup.enabled(), false);
    expect(presenceChecks, 3);
    expect(log, ['phone-delete']);
    expect(await service.organize(onResume: true), contains('Automatic backup is off'));
    verifyZeroInteractions(sync);
    verifyZeroInteractions(albums);
  });

  test('iOS approval while inactive survives full Store restart; verify-only cannot prompt or delete again', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    serverTrash = true;
    onAcknowledged = () async => binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(await run(V5Action.checkCard), contains('Verify removal only'));
    expect(V5SyncService.proof?.pending?.acknowledged, [local]);
    expect(IosBackup.allowed(), false);
    expect(presenceChecks, 0);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await store.dispose();
    store = await StoreService.init(storeRepository: StoreRepository(db), listenUpdates: false);
    service = V5SyncService(db, client, sync, uploads, deletes, albums, media, network);
    expect(await service.organize(onResume: true), contains('Test deletion first'));
    expect(V5SyncService.proof?.pending?.pairs, [proof.pair]);
    expect(
      await service.run(
        V5Action.verifyOnly,
        confirm: (_, _, _) => throw StateError('Unexpected prompt'),
        progress: (_) {},
      ),
      contains('Passed:'),
    );
    expect(await run(V5Action.verifyOnly), contains('No saved removal receipt'));
    expect(presenceChecks, 2);
    expect(log, ['phone-delete']);
    expect(temps, hasLength(2));
    verifyZeroInteractions(deletes);
    verifyZeroInteractions(sync);
  });

  test('stop at iOS acknowledgement and lost then recovered permission only retry verification', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    serverTrash = true;
    onAcknowledged = () async => V5SyncService.cancelActive();
    expect(await run(V5Action.checkCard), contains('receipt saved'));
    expect(IosBackup.allowed(), isFalse);
    permitted = false;
    expect(await run(V5Action.verifyOnly), contains('Full Photos access'));
    permitted = true;
    readAfter = (n) {
      permitted = false;
      return {local: false};
    };
    expect(await run(V5Action.checkCard), contains('Full Photos access'));
    expect(IosBackup.allowed(), false);
    readAfter = null;
    permitted = true;
    expect(await run(V5Action.verifyOnly), contains('Passed:'));
    expect(log, ['phone-delete']);
    expect(presenceChecks, 3);
  });

  test('null, partial, channel error and unchanging visible target never promote the saved receipt', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    serverTrash = true;
    readAfter = (_) => null;
    expect(await run(V5Action.checkCard), contains('complete presence check'));
    for (final invalid in [
      {},
      {'wrong': false},
      {local: false, 'another': true},
    ]) {
      readAfter = (_) => invalid;
      expect(await run(V5Action.verifyOnly), contains('complete presence check'));
    }
    readAfter = (_) => throw PlatformException(code: 'unavailable');
    expect(await run(V5Action.checkCard), contains('unavailable'));
    final previous = presenceChecks;
    readAfter = (_) => {local: true};
    expect(await run(V5Action.verifyOnly), contains('still shows'));
    expect(presenceChecks - previous, 6);
    expect(V5SyncService.proof?.passed, false);
    expect(V5SyncService.proof?.pending, isNotNull);
    expect(log, ['phone-delete']);
    verifyZeroInteractions(sync);
  });

  test('account switched during acknowledgement never receives the pass or prompts for the other user', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    serverTrash = true;
    final original = store.get(StoreKey.currentUser);
    onAcknowledged = () => store.put(StoreKey.currentUser, original.copyWith(id: 'other'));
    expect(await run(V5Action.checkCard), contains('account changed'));
    expect(V5SyncService.proof, isNull);
    expect(await run(V5Action.verifyOnly), contains('No saved removal receipt'));
    await store.put(StoreKey.currentUser, original);
    await store.put(StoreKey.serverEndpoint, 'other');
    expect(await run(V5Action.verifyOnly), contains('No saved removal receipt'));
    await store.put(StoreKey.serverEndpoint, endpoint);
    expect(V5SyncService.proof?.passed, false);
    expect(await run(V5Action.verifyOnly), contains('Passed:'));
    expect(log, ['phone-delete']);
  });

  test(
    'live post-ack server restore, disabled Trash, edited original, different owner, missing and 404 all hold',
    () async {
      await store.put(StoreKey.v5Proof, proof.encode());
      serverTrash = true;
      onAcknowledged = () async => serverTrash = false;
      expect(await run(V5Action.checkCard), contains('restored or not in Trash'));
      serverTrash = true;
      when(() => features.trash).thenReturn(false);
      expect(await run(V5Action.verifyOnly), contains('Permanent deletion is blocked'));
      when(() => features.trash).thenReturn(true);
      when(() => item.isEdited).thenReturn(true);
      expect(await run(V5Action.verifyOnly), contains('no longer eligible'));
      when(() => item.isEdited).thenReturn(false);
      when(() => item.originalFileName).thenReturn('other.png');
      expect(await run(V5Action.verifyOnly), contains('name changed'));
      when(() => item.originalFileName).thenReturn(name);
      when(() => item.ownerId).thenReturn('other');
      expect(await run(V5Action.verifyOnly), contains('owner not verified'));
      when(() => assets.getAssetInfo(remote, abortTrigger: any(named: 'abortTrigger'))).thenAnswer((_) async => null);
      expect(await run(V5Action.verifyOnly), contains('not verified'));
      when(
        () => assets.getAssetInfo(remote, abortTrigger: any(named: 'abortTrigger')),
      ).thenThrow(api.ApiException(404, 'fixture only'));
      expect(await run(V5Action.verifyOnly), contains('404'));
      expect(V5SyncService.proof?.passed, false);
      expect(V5SyncService.proof?.pending, isNotNull);
      expect(log, ['phone-delete']);
      verifyZeroInteractions(deletes);
    },
  );

  test('401 and limited access stop before any backup or delete', () async {
    await store.put(StoreKey.v5Proof, proof.encode());
    permitted = false;
    expect(await run(V5Action.trashCard), contains('Full Photos access'));
    permitted = true;
    when(
      () => users.getMyUser(abortTrigger: any(named: 'abortTrigger')),
    ).thenThrow(api.ApiException(401, 'fixture only'));
    expect(await run(V5Action.trashCard), contains('Sign in'));
    expect(log, isEmpty);
    verifyZeroInteractions(uploads);
    verifyZeroInteractions(media);
    verifyZeroInteractions(deletes);
  });
  group('two ordinary originals, the production runner, native bridge and Drift index', () {
    const first = 'first';
    const second = 'second';
    const control = 'unrelated';
    const keys = [first, second, control];
    String serverId(String id) => 'remote-$id';
    List<int> data(String id) => utf8.encode('disposable original: $id');
    String hash(String id) => base64Encode(sha1.convert(data(id)).bytes);
    V5Selected selection(String id) => (remote: serverId(id), local: id, checksum: hash(id));
    late Set<String> phone;
    late Set<String> cloud;
    late Set<String> trashed;
    late List<String> members;
    late List<String> prompts;
    late List<String> removals;
    late List<String> uploadsSent;
    late List<String> serverWrites;
    late Map<String, int> reads;
    late bool cancelIOS;
    late bool interrupt;
    late bool unavailable;
    late String? changed;
    late AssetMediaRepository native;

    Future<bool?> consent(String title, String body, String accept) async {
      prompts.add('$title\n$body');
      return true;
    }

    Future<String> action(V5Action action, {List<V5Selected> selected = const [], V5Confirm? decide, V5Pick? pick}) =>
        service.run(action, selection: selected, progress: (_) {}, confirm: decide ?? consent, pick: pick);

    Future<void> stage() async {
      final result = await action(V5Action.trial);
      expect(result, contains('Two active pairs verified'), reason: result);
      expect(uploadsSent, [first, second]);
      expect(prompts.single, contains('first.jpg'));
      expect(prompts.single, contains('second.jpg'));
      expect(prompts.single, isNot(contains('unrelated.jpg')));
      expect((await db.localAssetRepository.getById(first))?.checksum, hash(first));
      expect((await db.localAssetRepository.getById(second))?.checksum, hash(second));
      expect(IosBackup.enabled(), false);
      expect(removals, isEmpty);
      expect(serverWrites, isEmpty);
      prompts.clear();
    }

    setUp(() async {
      await store.put(StoreKey.v5Proof, (await reviewedFixture(proof)).encode());
      phone = {...keys};
      cloud = {control};
      trashed = {};
      members = [first, second];
      prompts = [];
      removals = [];
      uploadsSent = [];
      serverWrites = [];
      reads = {};
      cancelIOS = false;
      interrupt = false;
      unavailable = false;
      changed = null;
      native = AssetMediaRepository(MockNativeSyncApi(), MockStorageRepository());
      service = V5SyncService(db, client, sync, uploads, deletes, albums, native, network);
      final user = store.get(StoreKey.currentUser);
      await db.customStatement('INSERT INTO user_entity(id,name,email) VALUES(?,?,?)', [owner, user.name, user.email]);
      await db.customStatement('INSERT INTO local_album_entity(id,name,backup_selection) VALUES(?,?,0)', [
        'trial',
        'Two stills',
      ]);
      await db.customStatement('INSERT INTO local_album_entity(id,name,backup_selection) VALUES(?,?,1)', [
        'other',
        'Other',
      ]);
      for (final id in keys) {
        await db.customStatement('INSERT INTO local_asset_entity(id,name,type,created_at,checksum) VALUES(?,?,1,?,?)', [
          id,
          '$id.jpg',
          captured.toIso8601String(),
          id == control ? hash(id) : null,
        ]);
        await db.customStatement('INSERT INTO local_album_asset_entity(asset_id,album_id) VALUES(?,?)', [
          id,
          id == control ? 'other' : 'trial',
        ]);
        final entry = _Info();
        when(() => entry.id).thenReturn(serverId(id));
        when(() => entry.ownerId).thenReturn(owner);
        when(() => entry.checksum).thenAnswer((_) => hash(id == changed ? 'edited' : id));
        when(() => entry.originalFileName).thenReturn('$id.jpg');
        when(() => entry.isTrashed).thenAnswer((_) => trashed.contains(id));
        when(() => entry.isOffline).thenReturn(false);
        when(() => entry.isEdited).thenReturn(false);
        when(() => entry.visibility).thenReturn(api.AssetVisibility.timeline);
        when(() => entry.libraryId).thenReturn(const api.Optional.absent());
        when(() => entry.livePhotoVideoId).thenReturn(const api.Optional.absent());
        when(
          () => assets.getAssetInfo(serverId(id), abortTrigger: any(named: 'abortTrigger')),
        ).thenAnswer((_) async => cloud.contains(id) ? entry : null);
      }
      when(() => sync.syncLocalChecked()).thenAnswer((_) async {});
      when(() => sync.syncRemote()).thenAnswer((_) async {
        for (final id in cloud) {
          await db.customStatement(
            'INSERT OR IGNORE INTO remote_asset_entity(id,name,type,owner_id,checksum,visibility) VALUES(?,?,1,?,?,0)',
            [serverId(id), '$id.jpg', owner, hash(id)],
          );
          await db.customStatement('UPDATE remote_asset_entity SET deleted_at = ? WHERE id = ?', [
            trashed.contains(id) ? captured.toIso8601String() : null,
            serverId(id),
          ]);
        }
        return true;
      });
      when(() => assets.checkBulkUpload(any(), abortTrigger: any(named: 'abortTrigger'))).thenAnswer((call) async {
        final part = (call.positionalArguments.single as api.AssetBulkUploadCheckDto).assets.single;
        final id = keys.singleWhere((key) => hash(key) == part.checksum);
        expect(id, isNot(control));
        return api.AssetBulkUploadCheckResponseDto(
          results: [
            if (!cloud.contains(id))
              api.AssetBulkUploadCheckResult(id: part.id, action: api.AssetUploadAction.accept)
            else
              api.AssetBulkUploadCheckResult(
                id: part.id,
                action: api.AssetUploadAction.reject,
                assetId: api.Optional.present(serverId(id)),
                reason: const api.Optional.present(api.AssetRejectReason.duplicate),
                isTrashed: api.Optional.present(trashed.contains(id)),
              ),
          ],
        );
      });
      when(
        () => uploads.uploadFile(
          file: any(named: 'file'),
          originalFileName: any(named: 'originalFileName'),
          fields: any(named: 'fields'),
          cancelToken: any(named: 'cancelToken'),
          logContext: 'v5 foreground',
          retryTransport: false,
        ),
      ).thenAnswer((call) async {
        final id = (call.namedArguments[#fields] as Map)['deviceAssetId'] as String;
        expect(members, contains(id));
        expect(id, isNot(control));
        expect(await (call.namedArguments[#file] as File).readAsBytes(), data(id));
        uploadsSent.add(id);
        cloud.add(id);
        return UploadResult.success(remoteAssetId: serverId(id));
      });
      when(() => deletes.delete(any(), false)).thenAnswer((call) async {
        final requested = call.positionalArguments.first as List<String>;
        for (final key in requested) {
          final id = keys.singleWhere((id) => serverId(id) == key);
          expect(id, isNot(control));
          serverWrites.add(id);
          trashed.add(id);
        }
      });
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'fullAccess':
            return permitted;
          case 'freeBytes':
            return phoneBytes;
          case 'v5TrialMembers':
            expect(call.arguments['album'], 'trial');
            expect(call.arguments['name'], 'Two stills');
            return members;
          case 'v5Inspect':
            final ids = (call.arguments['ids'] as List).cast<String>();
            return {
              for (final id in ids)
                if (phone.contains(id)) id: {'modifiedMs': 11, 'deletable': true, 'favorite': false},
            };
          case 'v5Export':
            final id = call.arguments['id'] as String;
            expect(id, isNot(control));
            expect(phone, contains(id));
            final f = File(
              '${Directory.systemTemp.path}${Platform.pathSeparator}immich-v5-fixture-$pid-${DateTime.now().microsecondsSinceEpoch}',
            );
            temps.add(f);
            await f.create(exclusive: true);
            await f.writeAsBytes(data(id));
            return {
              'path': f.path,
              'name': '$id.jpg',
              'bytes': data(id).length,
              'checksum': hash(id),
              'favorite': false,
              'isVideo': false,
              'createdMs': captured.millisecondsSinceEpoch,
              'modifiedMs': 11,
            };
          case 'v5RemoveReviewed':
            final id = (call.arguments['ids'] as List).single as String;
            expect(call.arguments['modified'], {id: 11});
            expect(id, isNot(control));
            expect(trashed, contains(id));
            expect(permitted, true);
            removals.add(id);
            if (cancelIOS) {
              return <String>[];
            }
            phone.remove(id);
            if (interrupt) {
              V5SyncService.cancelActive();
            }
            return [id];
          case 'v5Presence':
            final id = (call.arguments['ids'] as List).single as String;
            final count = reads.update(id, (v) => v + 1, ifAbsent: () => 1);
            if (unavailable) {
              return null;
            }
            return {id: count == 1 || phone.contains(id)};
          default:
            throw StateError('Unexpected side effect: ${call.method}');
        }
      });
    });

    tearDown(() {
      expect(phone, contains(control));
      expect(removals, isNot(contains(control)));
      expect(serverWrites, isNot(contains(control)));
      expect(temps.any((f) => f.existsSync()), false);
      verifyNever(() => deletes.delete(any(), true));
      verifyZeroInteractions(albums);
    });

    test(
      'two fresh originals: selected Delete then independent web Trash each verify one receipt and leave control alone',
      () async {
        await stage();
        expect(await native.deleteAll([control]), isEmpty);
        expect(await native.removeReviewed([first, second], {first: 11}), isEmpty);
        expect(await action(V5Action.selectedTrash, selected: [selection(first)]), contains('Phone review: 1 removed'));
        expect(serverWrites, [first]);
        expect(prompts, hasLength(2));
        expect(prompts.every((s) => s.contains('first.jpg') && !s.contains('second.jpg')), true);
        expect(removals, [first]);
        expect(reads[first], 3);
        expect(phone, {second, control});
        expect(await db.localAssetRepository.getById(first), isNull);
        prompts.clear();
        trashed.add(second); // independent web operation; never a service server write
        expect(await action(V5Action.reviewTrash), contains('Phone review: 1 removed'));
        expect(prompts.single, contains('second.jpg'));
        expect(removals, [first, second]);
        expect(reads[second], 3);
        expect(serverWrites, [first]);
        expect(uploadsSent, [first, second]);
        expect(phone, {control});
        expect(await action(V5Action.reviewTrash), contains('No eligible phone copies'));
        expect(removals, [first, second]);
      },
    );

    test(
      'server cancel, changed server, mismatched selection and duplicate local pairing all stop before server write',
      () async {
        await stage();
        expect(
          await action(V5Action.selectedTrash, selected: [selection(first)], decide: (_, _, _) async => false),
          contains('No deletion requested'),
        );
        expect(
          await action(
            V5Action.selectedTrash,
            selected: [selection(first)],
            decide: (_, _, _) async {
              changed = first;
              return true;
            },
          ),
          contains('Server selection changed'),
        );
        changed = null;
        expect(
          await action(
            V5Action.selectedTrash,
            selected: [(remote: serverId(first), local: control, checksum: hash(first))],
          ),
          contains('matching phone copies'),
        );
        await db.customStatement('UPDATE local_asset_entity SET checksum = ? WHERE id = ?', [hash(first), second]);
        expect(await action(V5Action.selectedTrash, selected: [selection(first)]), contains('matching phone copies'));
        expect(serverWrites, isEmpty);
        expect(removals, isEmpty);
      },
    );

    test('app Keep persists and no subsequent web review re-prompts for the declined photo', () async {
      await stage();
      final report = await action(
        V5Action.selectedTrash,
        selected: [selection(first)],
        decide: (_, _, button) async => button == 'Trash on server',
      );
      expect(report, contains('Kept on iPhone'));
      expect(await action(V5Action.reviewTrash), contains('No eligible phone copies'));
      expect(phone, contains(first));
      expect(serverWrites, [first]);
      expect(removals, isEmpty);
      expect(prompts, isEmpty);
    });

    test('mixed web discovery never preselects a batch; dismissal and Keep affect only the chosen pair', () async {
      await stage();
      await action(V5Action.reviewTrash); // establish a previously active unrelated pair
      trashed.addAll([control, second]);
      expect(await action(V5Action.reviewTrash), contains('No single photo selected'));
      expect(await action(V5Action.reviewTrash, pick: (labels) async => null), contains('No single photo selected'));
      expect(prompts, isEmpty);
      var picked = 0;
      Future<int?> choose(List<String> labels) async {
        picked++;
        expect(labels, hasLength(2));
        return labels.indexWhere((s) => s.startsWith('second.jpg'));
      }

      expect(await action(V5Action.reviewTrash, pick: choose, decide: (_, _, _) async => null), contains('cancelled'));
      expect(
        await action(V5Action.reviewTrash, pick: choose, decide: (_, _, _) async => false),
        contains('Kept on iPhone'),
      );
      expect(picked, 2);
      trashed.remove(control);
      expect(await action(V5Action.reviewTrash), contains('No eligible phone copies'));
      expect(removals, isEmpty);
      expect(serverWrites, isEmpty);
    });

    test('web approval, missing readback and restart verify only the receipt, not a new candidate', () async {
      await stage();
      trashed.add(second);
      unavailable = true;
      expect(await action(V5Action.reviewTrash), contains('Verify removal only'));
      expect(V5SyncService.proof?.pending?.pairs.single.local, second);
      expect(V5SyncService.proof?.passed, true);
      await db.localAssetRepository.deleteAssets([second]); // simulated local index refresh
      await store.dispose();
      store = await StoreService.init(storeRepository: StoreRepository(db), listenUpdates: false);
      service = V5SyncService(db, client, sync, uploads, deletes, albums, native, network);
      expect(await action(V5Action.selectedTrash, selected: [selection(first)]), contains('Finish the pending review'));
      unavailable = false;
      expect(await action(V5Action.reviewTrash), contains('Phone review: 1 removed'));
      expect(V5SyncService.proof?.pending, isNull);
      expect(prompts, hasLength(1));
      expect(removals, [second]);
      expect(serverWrites, isEmpty);
      expect(phone, {first, control});
    });

    test('a restored web copy can end a pending review without claiming success or removing again', () async {
      await stage();
      trashed.add(second);
      interrupt = true;
      expect(await action(V5Action.reviewTrash), contains('Verify removal only'));
      trashed.remove(second);
      expect(await action(V5Action.verifyOnly), contains('restored or not in Trash'));
      expect(await action(V5Action.closeReview, decide: (_, _, _) async => false), contains('Receipt kept'));
      expect(V5SyncService.proof?.pending, isNotNull);
      expect(await action(V5Action.closeReview), contains('closed without verification'));
      expect(V5SyncService.proof?.pending, isNull);
      expect(await action(V5Action.verifyOnly), contains('No saved removal receipt'));
      expect(removals, [second]);
      expect(serverWrites, isEmpty);
    });

    test('selected iOS cancellation is not Keep or a receipt, and resumed verification cannot call delete', () async {
      await stage();
      cancelIOS = true;
      expect(await action(V5Action.selectedTrash, selected: [selection(first)]), contains('no removal receipt'));
      expect(phone, contains(first));
      expect(V5SyncService.proof?.pending, isNull);
      expect(await action(V5Action.verifyOnly), contains('No saved removal receipt'));
      cancelIOS = false;
      interrupt = true;
      expect(await action(V5Action.reviewTrash), contains('Verify removal only'));
      expect(await action(V5Action.verifyOnly), contains('Phone review: 1 removed'));
      expect(removals, [first, first]); // one refusal, one new review, no replay after acknowledgement
      expect(serverWrites, [first]);
    });

    test(
      'two-photo trial stops on switch, exclusions, extra members or a race and never expands to another album',
      () async {
        await SettingsRepository.instance.write(.backupEnabled, true);
        expect(await action(V5Action.trial), contains('Turn off automatic backup'));
        await SettingsRepository.instance.write(.backupEnabled, false);
        await db.customStatement('UPDATE local_album_entity SET backup_selection=0 WHERE id=?', ['other']);
        expect(await action(V5Action.trial), contains('Select only one regular album'));
        await db.customStatement('UPDATE local_album_entity SET backup_selection=2 WHERE id=?', ['other']);
        await db.customStatement('INSERT INTO local_album_asset_entity(asset_id,album_id) VALUES(?,?)', [
          second,
          'other',
        ]);
        expect(await action(V5Action.trial), contains('Select only one regular album'));
        await db.customStatement('UPDATE local_album_entity SET backup_selection=1 WHERE id=?', ['other']);
        members.add(control);
        expect(await action(V5Action.trial), contains('Select only one regular album'));
        members.removeLast();
        expect(await action(V5Action.trial, decide: (_, _, _) async => false), contains('No trial requested'));
        expect(
          await action(
            V5Action.trial,
            decide: (_, _, _) async {
              members[1] = control;
              return true;
            },
          ),
          contains('Select only one regular album'),
        );
        expect(uploadsSent, isEmpty);
        expect(serverWrites, isEmpty);
        expect(removals, isEmpty);
      },
    );
  });
}
