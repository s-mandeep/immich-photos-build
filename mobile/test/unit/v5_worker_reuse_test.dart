import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/models/user.model.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a reused worker sees the new store owner and endpoint after dispose/reinitialize', () async {
    final first = Drift(NativeDatabase.memory());
    await StoreService.init(storeRepository: StoreRepository(first), listenUpdates: false);
    await Store.put(StoreKey.serverEndpoint, 'https://first.invalid/api');
    expect(Store.get(StoreKey.serverEndpoint), 'https://first.invalid/api');
    await Store.dispose();
    await first.close();
    final second = Drift(NativeDatabase.memory());
    final current = await StoreService.init(storeRepository: StoreRepository(second), listenUpdates: false);
    try {
      await current.put(StoreKey.serverEndpoint, 'https://second.invalid/api');
      await current.put(
        StoreKey.currentUser,
        UserDto(id: 'new-fixture', email: 'test@test.invalid', name: 'Fixture', profileChangedAt: DateTime.utc(2026)),
      );
      expect(current.tryGet(StoreKey.currentUser)?.id, 'new-fixture');
      expect(Store.tryGet(StoreKey.currentUser)?.id, 'new-fixture');
      expect(Store.tryGet(StoreKey.serverEndpoint), 'https://second.invalid/api');
      expect(identical(Store, current), isTrue);
    } finally {
      await current.dispose();
      await second.close();
    }
  });

  test('a new worker database cannot inherit the disposed database backup setting', () async {
    final first = Drift(NativeDatabase.memory());
    final settings = await SettingsRepository.ensureInitialized(first);
    await settings.write(SettingsKey.backupEnabled, true);
    expect(settings.appConfig.backup.enabled, isTrue);
    await first.close();
    final second = Drift(NativeDatabase.memory());
    try {
      final fresh = await SettingsRepository.ensureInitialized(second);
      expect(fresh.appConfig.backup.enabled, isFalse);
      expect(identical(settings, fresh), isFalse);
    } finally {
      await second.close();
    }
  });
}
