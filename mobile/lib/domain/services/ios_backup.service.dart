import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/utils/v5_guard.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/providers/api.provider.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/utils/fork_native.dart';
import 'package:openapi/api.dart' as api;

/// The UI, pooled isolates and the iOS background engine must all enforce the
/// same account-bound gate. Never infer a pass from a saved Backup preference.
class IosBackup {
  static bool privateAlbum(api.AlbumResponseDto a, String owner) =>
      !a.shared &&
      !a.hasSharedLink &&
      a.albumUsers.length == 1 &&
      a.albumUsers.single.role == api.AlbumUserRole.owner &&
      a.albumUsers.single.user.id == owner;

  static V5Proof? get proof {
    try {
      return V5Proof.read(
        Store.tryGet(StoreKey.v5Proof),
        Store.tryGet(StoreKey.currentUser)?.id ?? '',
        Store.tryGet(StoreKey.serverEndpoint) ?? '',
      );
    } on UnsupportedError {
      return null; // the worker has not initialized its store, or already disposed it
    }
  }

  static bool allowed({String? owner, String? endpoint}) {
    final p = proof;
    return p != null &&
        p.passed &&
        (owner == null || p.owner == owner) &&
        (endpoint == null || p.endpoint == endpoint) &&
        !Store.get(StoreKey.readonlyModeEnabled, false);
  }

  static bool enabled([String? owner]) => allowed(owner: owner) && SettingsRepository.instance.appConfig.backup.enabled;

  static Future<void> report(String? message) async {
    final p = proof;
    if (p?.passed != true) {
      return;
    }
    final value = message == null ? '' : jsonEncode({'proof': p!.remote, 'message': message});
    await Store.put(StoreKey.backupSpaceHold, value);
  }

  static String reportFor(String? raw) {
    if (raw == null || raw.isEmpty || !allowed()) {
      return '';
    }
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      return data['proof'] == proof?.remote ? data['message'] as String : '';
    } catch (_) {
      return '';
    }
  }
}

final iosProofChangesProvider = StreamProvider.autoDispose((ref) => Store.watch(StoreKey.v5Proof));
final iosSpaceHoldProvider = StreamProvider.autoDispose((ref) => Store.watch(StoreKey.backupSpaceHold));

/// Read the two devices independently. Even a failed server call must not
/// erase the phone reading. No request body or connection details reach UI.
Future<UploadSpace> readUploadSpace(api.ServerApi server, {Future<void>? abortTrigger}) async {
  final phone = ForkNative.freeBytes();
  int? free;
  int? used;
  String? error;
  try {
    final storage = await server.getStorage(abortTrigger: abortTrigger).timeout(const Duration(seconds: 20));
    if (storage == null) {
      error = 'Server storage unknown: empty response';
    } else {
      free = storage.diskAvailableRaw;
      used = storage.diskUseRaw;
    }
  } on TimeoutException {
    error = 'Server storage unknown: request timed out';
  } on api.ApiException catch (e) {
    error = 'Server storage unknown: HTTP ${e.code}';
  } catch (_) {
    error = 'Server storage unknown: request failed or response unreadable';
  }
  return UploadSpace(freePhone: await phone, freeServer: free, usedServer: used, storageError: error);
}

final iosUploadGuardProvider = Provider((ref) => IosUploadGuard(ref.watch(apiServiceProvider)));

/// Missing files may be in the middle of a URLSession hand-off. Do not count
/// their outstanding bytes as zero or submit another copy under the same ID.
Future<({Set<String> ids, int bytes})> iosPending(UploadRepository uploads) async {
  final ids = <String>{};
  var bytes = 0;
  try {
    for (final group in [kBackupGroup, kBackupLivePhotoGroup]) {
      for (final task in await uploads.getActiveTasks(group)) {
        ids.add(task.taskId);
        final size = task is UploadTask ? await File(await task.filePath()).length() : 0;
        if (size <= 0) {
          return (ids: ids, bytes: -1);
        }
        bytes += size;
      }
    }
    return (ids: ids, bytes: bytes);
  } catch (_) {
    return (ids: ids, bytes: -1);
  }
}

/// Pin a run to the proof seen at entry. Recheck it before every write, not
/// just when a screen or worker starts. A background callback from an older
/// app or a different account cannot acquire a new permit.
class IosUploadGuard {
  final ApiService apiService;
  const IosUploadGuard(this.apiService);

  bool current(String? proofId, {required bool automatic}) =>
      proofId != null &&
      IosBackup.allowed(endpoint: apiService.apiClient.basePath) &&
      IosBackup.proof?.remote == proofId &&
      (!automatic || IosBackup.enabled());

  Future<String?> check(String? proofId, {required int bytes, required bool automatic, int queued = 0}) async {
    if (!current(proofId, automatic: automatic)) {
      return 'Upload locked. Check the deletion test, backup switch and signed-in account.';
    }
    final space = await readUploadSpace(apiService.serverInfoApi);
    if (!current(proofId, automatic: automatic)) {
      return 'Backup stopped or account changed.';
    }
    var reason = space.hold(bytes: bytes, queued: queued);
    if (reason == null) {
      try {
        const channel = MethodChannel('immich.fork/mirror');
        if (await channel.invokeMethod<bool>('fullAccess') != true) {
          reason = 'Full Photos access is required.';
        }
      } catch (_) {
        reason = 'Could not verify Photos access.';
      }
    }
    if (reason == null) {
      try {
        final account = await apiService.usersApi.getMyUser().timeout(const Duration(seconds: 15));
        if (account == null || account.id != IosBackup.proof?.owner) {
          reason = 'Server account changed. Sign in again.';
        }
      } catch (_) {
        reason = 'Could not verify the current server account.';
      }
    }
    // Background engines do not subscribe to Store updates. Also consult the
    // persisted account and switch so a logout or Stop in the UI wins here.
    if (reason == null && automatic) {
      await SettingsRepository.instance.refresh();
      final owner = await Store.watch(StoreKey.currentUser).first;
      final endpoint = await Store.watch(StoreKey.serverEndpoint).first;
      final saved = await Store.watch(StoreKey.v5Proof).first;
      final fresh = V5Proof.read(saved, owner?.id ?? '', endpoint ?? '');
      if (fresh?.passed != true ||
          fresh?.remote != proofId ||
          (await Store.watch(StoreKey.readonlyModeEnabled).first) == true) {
        return 'Backup stopped or account changed.';
      }
    }
    if (current(proofId, automatic: automatic)) {
      await IosBackup.report(reason);
    }
    return current(proofId, automatic: automatic) ? reason : 'Backup stopped or account changed.';
  }
}
