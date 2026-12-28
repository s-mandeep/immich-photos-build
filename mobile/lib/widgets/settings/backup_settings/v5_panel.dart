import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/ios_backup.service.dart';
import 'package:immich_mobile/domain/services/v5_sync.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/providers/backup/backup.provider.dart';
import 'package:immich_mobile/providers/backup/backup_album.provider.dart';
import 'package:immich_mobile/routing/router.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

Future<bool?> v5Confirm(BuildContext context, String title, String body, String accept) async {
  if (!context.mounted) {
    return null;
  }
  final removal = accept == 'Remove from iPhone';
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(child: Text(body)),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: Text(removal ? 'Keep on iPhone' : 'Cancel')),
        TextButton(onPressed: () => Navigator.of(ctx).pop(true), child: Text(accept)),
      ],
    ),
  );
}

Future<int?> v5PickReview(BuildContext context, List<String> labels) => showDialog<int>(
  context: context,
  builder: (ctx) => SimpleDialog(
    title: const Text('Choose one photo to review'),
    children: [
      for (final entry in labels.asMap().entries)
        SimpleDialogOption(onPressed: () => Navigator.of(ctx).pop(entry.key), child: Text(entry.value)),
      SimpleDialogOption(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancel')),
    ],
  ),
);

class V5Panel extends ConsumerStatefulWidget {
  const V5Panel({super.key});
  @override
  ConsumerState<V5Panel> createState() => _V5PanelState();
}

class _V5PanelState extends ConsumerState<V5Panel> with AutomaticKeepAliveClientMixin {
  bool busy = false;
  String status = '';

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    if (busy) {
      V5SyncService.cancelActive();
    }
    super.dispose();
  }

  void showStatus(String value) {
    if (mounted) {
      setState(() => status = value);
    }
  }

  Future<void> run(V5Action action) async {
    if (busy) {
      return;
    }
    setState(() => busy = true);
    final service = ref.read(v5SyncProvider);
    var changedWakeLock = false;
    try {
      if (!await WakelockPlus.enabled) {
        await WakelockPlus.enable();
        changedWakeLock = true;
      }
      if (!mounted) {
        return;
      }
      final message = await service.run(
        action,
        progress: showStatus,
        pick: (labels) => mounted ? v5PickReview(context, labels) : Future.value(),
        confirm: (title, body, accept) => mounted ? v5Confirm(context, title, body, accept) : Future.value(),
      );
      showStatus(message);
      final user = Store.tryGet(StoreKey.currentUser);
      if (mounted && user != null) {
        await ref.read(backupProvider.notifier).getBackupStatus(user.id);
      }
    } catch (error) {
      showStatus('Stopped (${error.runtimeType}). Refresh before retrying.');
    } finally {
      if (mounted) {
        setState(() => busy = false);
      }
      if (changedWakeLock) {
        await WakelockPlus.disable();
      }
    }
  }

  Future<void> resetFixture() async {
    final saved = V5SyncService.proof;
    if (busy || saved == null || saved.passed) {
      return;
    }
    final yes = await v5Confirm(
      context,
      'Forget incomplete test?',
      'This discards the test reference and any pending receipt. It does not delete a picture or unlock sync. A new test card will be needed.',
      'Forget test',
    );
    if (yes != true || busy || V5SyncService.proof?.encode() != saved.encode()) {
      return;
    }
    await Store.delete(StoreKey.v5Proof);
    showStatus('Test reset. A new disposable card is required.');
  }

  Future<void> selectAlbums() async {
    await context.pushRoute(const BackupAlbumSelectionRoute());
    if (mounted) {
      await ref.read(backupAlbumProvider.notifier).getAll();
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    ref.watch(iosProofChangesProvider);
    final proof = V5SyncService.proof;
    final passed = proof?.passed == true;
    final pending = proof?.pending;
    final albums = ref.watch(backupAlbumProvider);
    final selected = albums.where((a) => !a.isIosSharedAlbum && a.backupSelection == BackupSelection.selected);
    final excluded = albums.where((a) => a.backupSelection == BackupSelection.excluded).length;
    final message = status.isEmpty ? V5SyncService.report : status;
    Widget button(String label, V5Action action, {bool enabled = true}) =>
        FilledButton.tonal(onPressed: busy || !enabled ? null : () => run(action), child: Text(label));
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            passed ? 'Deletion test passed' : 'First: prove deletion with a test card',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 6),
          const Text(
            'Keep this screen open for these manual actions. Automatic and background uploads use the separate Enable Backup switch.',
          ),
          if (pending != null) ...[
            const SizedBox(height: 12),
            if (!passed) SelectableText(proof!.name),
            Text(
              'iOS receipt saved for ${pending.pairs.length}. Verification pending. Keep this screen open with full Photos access. This will not delete again.',
            ),
            button('Verify removal only', V5Action.verifyOnly),
            if (passed)
              TextButton(
                onPressed: busy ? null : () => run(V5Action.closeReview),
                child: const Text('Close without verification'),
              ),
            if (!passed) ...[
              const Text('Sync stays locked until verification passes. Do not empty either trash.'),
              TextButton(onPressed: busy ? null : resetFixture, child: const Text('Forget incomplete test')),
            ],
          ] else if (!passed) ...[
            const SizedBox(height: 12),
            if (proof?.remote == null) ...[
              const Text('The app will create and verify one labelled picture, not choose one from your library.'),
              button(proof == null ? 'Create test card' : 'Retry test upload', V5Action.createCard),
            ] else ...[
              SelectableText(proof!.name),
              const Text(
                'Optional phone-only check before server Trash: remove just the labelled card in Photos, tap Check deletion, then recover it in Photos.',
              ),
              const Text(
                'No saved iOS removal receipt. If build 7 already moved this card to Recently Deleted, recover only this labelled card in Apple Photos. Leave the server card in Trash and tap Check deletion. Otherwise trash just the card on the server first. Review only that card in the app and iOS. Never empty either trash.',
              ),
              Wrap(
                spacing: 8,
                children: [
                  button('Trash test on server', V5Action.trashCard),
                  button('Check deletion', V5Action.checkCard),
                ],
              ),
            ],
            if (proof != null)
              TextButton(onPressed: busy ? null : resetFixture, child: const Text('Forget incomplete test')),
            const Text(
              'Uploads, album and Favourites sync, Link library and server-to-phone deletions stay locked until the test passes. You can select albums now.',
            ),
          ] else ...[
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Source albums'),
              subtitle: Text('${selected.length} selected · $excluded excluded · exclusions win'),
              trailing: TextButton(onPressed: busy ? null : selectAlbums, child: const Text('Choose')),
            ),
            const Text(
              'For a small trial, leave Enable Backup off. Select just one regular album with two different recent still photos (not Live or edited). This checks or uploads only those two, without album or favourite sync.',
            ),
            button('Verify two photos', V5Action.trial, enabled: selected.length == 1),
            const SizedBox(height: 8),
            const Text(
              'Sync latest uses your selected albums and date (last 14 days if unset). On unmetered Wi-Fi, each tap checks at most 20 items and uploads up to 96 MiB. Oversized, edited or unavailable originals are held, never fetched from iCloud.',
            ),
            const SizedBox(height: 8),
            const Text(
              'Album additions can include older linked items in your selection. Private targets only, 8 albums / 80 additions per pass. Favourites compare up to 20 changes across linked pairs. Neither sync button deletes photos.',
            ),
            Wrap(
              spacing: 8,
              children: [
                button('Sync latest', V5Action.latest, enabled: selected.isNotEmpty),
                button('Albums & favourites only', V5Action.metadata),
                button('Review server Trash', V5Action.reviewTrash),
              ],
            ),
          ],
          if (busy) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
            const TextButton(onPressed: V5SyncService.cancelActive, child: Text('Stop after current step')),
          ],
          if (message.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 12), child: SelectableText(message)),
        ],
      ),
    );
  }
}
