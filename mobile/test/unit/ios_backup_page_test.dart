import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/config/app_config.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/background_worker.service.dart';
import 'package:immich_mobile/domain/services/ios_backup.service.dart';
import 'package:immich_mobile/domain/services/local_album.service.dart';
import 'package:immich_mobile/domain/utils/background_sync.dart';
import 'package:immich_mobile/domain/utils/v5_guard.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/local_album.repository.dart';
import 'package:immich_mobile/pages/backup/backup.page.dart';
import 'package:immich_mobile/presentation/widgets/backup/backup_toggle_button.widget.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/backup/backup.provider.dart';
import 'package:immich_mobile/providers/backup/backup_album.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/utils/upload_speed_calculator.dart';
import 'package:immich_mobile/widgets/settings/backup_settings/backup_settings.dart';
import 'package:immich_mobile/widgets/settings/backup_settings/v5_panel.dart';
import 'package:mocktail/mocktail.dart';

import '../fixtures/v5_review.dart';
import 'presentation/presentation_context.dart';

class _Foreground extends Mock implements ForegroundUploadService {}

class _Background extends Mock implements BackgroundUploadService {}

class _Albums extends Mock implements LocalAlbumService {}

class _Sync extends Mock implements BackgroundSyncManager {}

class _Worker extends Mock implements BackgroundWorkerFgService {}

void main() {
  late PresentationContext fixture;
  late _Foreground foreground;
  late _Background background;
  late _Albums albums;
  late _Sync sync;
  late _Worker worker;
  late List<Override> overrides;
  late String passed;
  late V5Proof uploaded;

  setUpAll(() {
    registerFallbackValue(Completer<void>());
    registerFallbackValue(const UploadCallbacks());
  });

  setUp(() async {
    fixture = await PresentationContext.create();
    final user = fixture.currentUser;
    await Store.put(StoreKey.currentUser, user);
    await Store.delete(StoreKey.v5Proof);
    final checksum = base64Encode(List.filled(20, 7));
    final remote = (owner: user.id, id: 'card', checksum: checksum, trashed: false, eligible: true);
    uploaded = V5Proof.fixture(
      owner: user.id,
      endpoint: PresentationContext.serverEndpoint,
      local: 'local-card',
      name: 'IMMICH-V5-TEST-00000000-0000-4000-8000-000000000005.png',
      checksum: checksum,
    ).uploaded(remote);
    passed = (await reviewedFixture(uploaded)).encode();
    foreground = _Foreground();
    background = _Background();
    albums = _Albums();
    sync = _Sync();
    worker = _Worker();
    when(() => sync.syncRemote()).thenAnswer((_) async => true);
    when(() => sync.hashAssets()).thenAnswer((_) async {});
    when(() => worker.enable()).thenAnswer((_) async {});
    when(() => worker.disable()).thenAnswer((_) async {});
    when(() => background.cancel()).thenAnswer((_) async => 0);
    when(() => foreground.getBackupCounts(user.id)).thenAnswer((_) async => (total: 37, remainder: 11, processing: 0));
    when(
      () => foreground.uploadCandidates(user.id, any(), callbacks: any(named: 'callbacks')),
    ).thenAnswer((_) async {});
    when(() => albums.getAll(sortBy: {SortLocalAlbumsBy.assetCount})).thenAnswer(
      (_) async => [
        LocalAlbum(id: 'a', name: 'Selected', updatedAt: DateTime.utc(2026), backupSelection: BackupSelection.selected),
      ],
    );
    overrides = [
      appConfigProvider.overrideWithValue(defaultConfig),
      iosProofChangesProvider.overrideWith((_) => Stream.value(Store.tryGet(StoreKey.v5Proof))),
      iosSpaceHoldProvider.overrideWith((_) => Stream.value(null)),
      backupProvider.overrideWith((_) => BackupNotifier(foreground, background, UploadSpeedManager())),
      backupAlbumProvider.overrideWith((_) => BackupAlbumNotifier(albums)),
      backgroundSyncProvider.overrideWithValue(sync),
      backgroundWorkerFgServiceProvider.overrideWithValue(worker),
    ];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler(
      'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
      (_) async => const StandardMessageCodec().encodeMessage([null]),
    );
    messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => null);
  });

  tearDown(() async {
    await fixture.dispose();
  });

  Future<void> show(WidgetTester tester, Widget page) async {
    await tester.binding.setSurfaceSize(const Size(430, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpTestWidget(fixture, page, overrides: overrides);
  }

  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);
  testWidgets('legacy unpassed card offers recovery, never a shortcut to passed', (tester) async {
    await tester.runAsync(() => Store.put(StoreKey.v5Proof, uploaded.encode()));
    await show(tester, const BackupPage());
    expect(find.text(uploaded.name), findsOneWidget);
    expect(find.textContaining('No saved iOS removal receipt'), findsOneWidget);
    expect(find.textContaining('recover only this labelled card'), findsOneWidget);
    expect(find.text('Check deletion'), findsOneWidget);
    expect(find.text('Forget incomplete test'), findsOneWidget);
    expect(find.text('Verify removal only'), findsNothing);
    expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
    verifyZeroInteractions(worker);
  }, variant: ios);

  testWidgets('pending card only offers non-destructive verification, with counters and switch locked', (tester) async {
    await tester.runAsync(
      () async => Store.put(StoreKey.v5Proof, (await reviewedFixture(uploaded, pending: true)).encode()),
    );
    await show(tester, const BackupPage());
    expect(find.text('Verify removal only'), findsOneWidget);
    expect(find.textContaining('This will not delete again'), findsOneWidget);
    expect(find.text('37'), findsOneWidget);
    for (final text in [
      'Check deletion',
      'Trash test on server',
      'Verify two photos',
      'Review server Trash',
      'Sync latest',
    ]) {
      expect(find.text(text), findsNothing);
    }
    expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
    verifyZeroInteractions(worker);
  }, variant: ios);

  testWidgets('mixed discoveries require one deliberate choice and Cancel selects none', (tester) async {
    await show(tester, const BackupPage());
    final context = tester.element(find.byType(V5Panel));
    final dismissed = v5PickReview(context, ['one.jpg', 'other.jpg']);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await dismissed, isNull);
    final selection = v5PickReview(context, ['one.jpg', 'other.jpg']);
    await tester.pumpAndSettle();
    await tester.tap(find.text('other.jpg'));
    await tester.pumpAndSettle();
    expect(await selection, 1);
    final keep = v5Confirm(context, 'Remove one?', 'other.jpg', 'Remove from iPhone');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Keep on iPhone'));
    await tester.pumpAndSettle();
    expect(await keep, false);
  }, variant: ios);

  testWidgets('iOS Backup keeps selection, all three counts, details and locked switch before proof', (tester) async {
    await show(tester, const BackupPage());
    for (final label in [
      'Backup Albums',
      'Total',
      '37',
      'Backed up',
      '26',
      'Remainder',
      '11',
      'Enable Backup',
      'View Details',
      'Upload Details',
      'Free Up Space',
      'Create test card',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.byType(V5Panel), findsOneWidget);
    expect(find.byType(BackupToggleButton), findsOneWidget);
    expect(tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Select')).onPressed, isNotNull);
    expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
    expect(find.textContaining('server-to-phone deletions are locked'), findsOneWidget);
    verifyNever(() => foreground.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')));
    verifyZeroInteractions(worker);
  }, variant: ios);

  testWidgets('iOS Backup with no selection still exposes zero counts and a disabled switch', (tester) async {
    when(() => albums.getAll(sortBy: {SortLocalAlbumsBy.assetCount})).thenAnswer((_) async => []);
    when(() => foreground.getBackupCounts(any())).thenAnswer((_) async => (total: 0, remainder: 0, processing: 0));
    await show(tester, const BackupPage());
    expect(find.text('0'), findsNWidgets(3));
    expect(find.text('Select'), findsOneWidget);
    expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
  }, variant: ios);

  testWidgets('a passed test unlocks Backup; switching on starts preparation and schedules iOS, off cancels both', (
    tester,
  ) async {
    await tester.runAsync(() => Store.put(StoreKey.v5Proof, passed));
    await show(tester, const BackupPage());
    expect(find.text('Deletion test passed'), findsOneWidget);
    for (final text in ['Verify two photos', 'Review server Trash', 'Sync latest', 'Albums & favourites only']) {
      expect(find.text(text), findsOneWidget);
    }
    expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNotNull);
    expect(IosBackup.enabled(), isFalse);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(IosBackup.enabled(), isTrue);
    verify(() => worker.enable()).called(1);
    verify(() => sync.hashAssets()).called(1);
    final calls = verify(
      () => foreground.uploadCandidates(fixture.currentUser.id, any(), callbacks: captureAny(named: 'callbacks')),
    );
    calls.called(1);
    final callbacks = calls.captured.single as UploadCallbacks;
    callbacks.onProgress!('fixture', 'sample.jpg', 25, 100);
    await tester.pump();
    expect(find.text('sample.jpg'), findsOneWidget);
    expect(find.text('25%'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.25);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(IosBackup.enabled(), isFalse);
    expect(find.text('sample.jpg'), findsNothing);
    verify(() => worker.disable()).called(1);
    verify(() => background.cancel()).called(1);
  }, variant: ios);

  testWidgets('iOS Backup settings keep date, network, album sync, mirror, report and proof; linking is locked', (
    tester,
  ) async {
    await show(tester, const BackupSettings());
    for (final label in [
      'Only this year',
      'Clear',
      'Last 14 days',
      'Back up photos from',
      'iPhone mirror',
      'Share report',
      'Allow reviewed server removals',
      'Sync favourites both ways',
      'Create test card',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.textContaining('Album sync is locked'), findsOneWidget);
    expect(find.text('Photos'), findsWidgets);
    expect(find.text('Videos'), findsWidgets);
    expect(tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Link library')).onPressed, isNull);
  }, variant: ios);
}
