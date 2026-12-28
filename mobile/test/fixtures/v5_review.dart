import 'package:immich_mobile/domain/utils/v5_guard.dart';

/// Set up the real proof state machine, never an artificial pass flag.
Future<V5Proof> reviewedFixture(V5Proof card, {bool pending = false}) async {
  V5Proof? saved;
  final result = await checkedPhoneRemoval(
    proof: card,
    pairs: [card.pair],
    current: () => true,
    fullAccess: () async => true,
    refreshAuthority: () async {},
    readPhone: (id) async => (id: id, checksum: card.checksum, modifiedMs: 1, deletable: true),
    readServer: (id) async => (id: id, owner: card.owner, checksum: card.checksum, eligible: true, trashed: true),
    confirm: () async => true,
    remove: (ids, modified) async => ids,
    savePending: (p) async => saved = p,
    presence: (ids) async => {for (final id in ids) id: false},
    wait: (_) async {},
  );
  return pending ? saved! : result.verified!;
}
