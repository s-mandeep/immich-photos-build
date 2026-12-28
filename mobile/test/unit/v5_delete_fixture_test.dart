import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/utils/v5_guard.dart';

import '../fixtures/v5_review.dart';

/// Isolated disposable stores. No PhotoKit, credentials, network, or actual library.
class Fixture {
  static const owner = 'test-owner';
  static const endpoint = 'https://test.invalid/api';
  static const name = 'IMMICH-V5-TEST-01234567-0000-4000-8000-000000000000.png';
  static final hash = base64Encode(List<int>.generate(20, (i) => i));
  static final other = base64Encode(List<int>.filled(20, 55));
  static final V5Pair pair = (local: 'test-local', remote: 'test-remote', checksum: hash);
  V5Proof? saved;
  V5Proof? verified;
  List<String>? reply;
  int reads = 0;
  void Function()? onReceipt;
  Map<String, bool>? Function(int)? probe;
  bool current = true;
  bool full = true;
  bool trashed = true;
  bool eligible = true;
  bool editable = true;
  bool missing = false;
  bool allowIOS = true;
  bool fakeReceipt = false;
  int modified = 7;
  int prompts = 0;
  int calls = 0;
  String ownerId = owner;
  String serverHash = hash;
  String phoneHash = hash;
  bool? consent = true;
  final local = {pair.local, 'untouched-control'};
  void Function()? changeWhilePrompting;
  V5Remote? remote(String id) =>
      missing ? null : (owner: ownerId, id: id, checksum: serverHash, trashed: trashed, eligible: eligible);
  V5Proof get uploaded => V5Proof.fixture(
    owner: owner,
    endpoint: endpoint,
    local: pair.local,
    name: name,
    checksum: hash,
  ).uploaded((owner: owner, id: pair.remote, checksum: hash, trashed: false, eligible: true));
  Future<V5Removal> run([List<V5Pair>? batch]) async {
    final result = await checkedPhoneRemoval(
      proof: saved ?? uploaded,
      refreshAuthority: () async {},
      pairs: batch ?? [pair],
      current: () => current,
      fullAccess: () async => full,
      readServer: (id) async => remote(id),
      readPhone: (id) async =>
          local.contains(id) ? (id: id, checksum: phoneHash, modifiedMs: modified, deletable: editable) : null,
      confirm: () async {
        prompts++;
        changeWhilePrompting?.call();
        return consent;
      },
      remove: (ids, versions) async {
        expect(versions, {pair.local: modified});
        calls++;
        expect(ids, [pair.local]);
        if (!allowIOS) {
          return [];
        }
        if (!fakeReceipt) {
          local.removeAll(ids);
        }
        onReceipt?.call();
        return reply ?? ids;
      },
      savePending: (p) async => saved = V5Proof.read(p.encode(), owner, endpoint),
      presence: (ids) async {
        reads++;
        return probe == null ? {for (final id in ids) id: local.contains(id)} : probe!(reads);
      },
      wait: (_) async {},
    );
    verified = result.verified;
    if (verified != null) {
      saved = null;
    }
    return result.status;
  }
}

void main() {
  test('one stale read and a flicker each require two fresh negatives, not a second removal', () async {
    for (final stale in [1, 2]) {
      final f = Fixture()..probe = (read) => {Fixture.pair.local: read == stale};
      expect(await f.run(), V5Removal.removed);
      expect(f.reads, stale + 2);
      expect(f.calls, 1);
      expect(f.prompts, 1);
      expect(f.verified?.passed, true);
    }
  });

  test('still visible is bounded, persists a non-pass, and restart only verifies', () async {
    final f = Fixture()..fakeReceipt = true;
    expect(await f.run(), V5Removal.held);
    expect(f.reads, 6);
    expect(f.saved?.passed, false);
    expect(f.saved?.pending?.acknowledged, [Fixture.pair.local]);
    final again = Fixture()..saved = V5Proof.read(f.saved!.encode(), Fixture.owner, Fixture.endpoint);
    expect(await again.run(), V5Removal.held);
    again.local.remove(Fixture.pair.local);
    expect(await again.run(), V5Removal.removed);
    expect(again.calls, 0);
    expect(again.prompts, 0);
    expect(again.verified?.pending, isNull);
  });

  test('loss of access, cancellation and changed server after acknowledgement cannot promote', () async {
    for (final change in <void Function(Fixture)>[
      (f) => f.full = false,
      (f) => f.current = false,
      (f) => f.trashed = false,
      (f) => f.eligible = false,
      (f) => f.missing = true,
      (f) => f.serverHash = Fixture.other,
      (f) => f.ownerId = 'other',
    ]) {
      final f = Fixture();
      f.onReceipt = () => change(f);
      expect(await f.run(), V5Removal.held);
      expect(f.saved?.passed, false);
      expect(f.verified, isNull);
      expect(await f.run(), V5Removal.held);
      expect(f.calls, 1);
      expect(f.prompts, 1);
    }
  });

  test('post-read permission loss and empty, null, unknown or mixed presence maps never mean absence', () async {
    for (final value in <Map<String, bool>?>[
      null,
      {},
      {'other': false},
      {Fixture.pair.local: false, 'other': false},
    ]) {
      final f = Fixture()..probe = (_) => value;
      expect(await f.run(), V5Removal.held);
      expect(f.reads, 1);
      expect(f.saved?.pending, isNotNull);
    }
    final f = Fixture();
    f.probe = (read) {
      f.full = read < 2;
      return {Fixture.pair.local: false};
    };
    expect(await f.run(), V5Removal.held);
    f.full = true;
    f.probe = null;
    expect(await f.run(), V5Removal.removed);
    expect(f.calls, 1);
  });

  test('a partial, duplicate, wrong, missing or null acknowledgement is not saved for a batch', () async {
    final card = await reviewedFixture(Fixture().uploaded);
    final pairs = [Fixture.pair, (local: 'second', remote: 'second-remote', checksum: Fixture.other)];
    for (final ack in <List<String>?>[
      null,
      [],
      ['second'],
      ['second', 'second'],
      ['other', 'second'],
      [Fixture.pair.local, 'second'],
    ]) {
      var removes = 0;
      V5Proof? pending;
      final result = await checkedPhoneRemoval(
        proof: card,
        pairs: pairs,
        current: () => true,
        fullAccess: () async => true,
        refreshAuthority: () async {},
        confirm: () async => true,
        readPhone: (id) async =>
            (id: id, checksum: pairs.singleWhere((p) => p.local == id).checksum, modifiedMs: 1, deletable: true),
        readServer: (id) async => (
          id: id,
          checksum: pairs.singleWhere((p) => p.remote == id).checksum,
          owner: Fixture.owner,
          trashed: true,
          eligible: true,
        ),
        remove: (ids, versions) async {
          removes++;
          return ack;
        },
        savePending: (p) async => pending = p,
        presence: (ids) async => {ids.first: false}, // incomplete even if the acknowledgement was exact
        wait: (_) async {},
      );
      expect(removes, 1);
      expect(result.verified, isNull);
      expect(pending != null, ack?.firstOrNull == Fixture.pair.local);
    }
  });

  test('pending data is scoped to the original proof and the exact acknowledged pair', () async {
    final saved = (await reviewedFixture(Fixture().uploaded, pending: true)).encode();
    V5Proof? read(String text) => V5Proof.read(text, Fixture.owner, Fixture.endpoint);
    expect(read(saved)?.passed, false);
    expect(V5Proof.read(saved, 'someone else', Fixture.endpoint), isNull);
    expect(V5Proof.read(saved, Fixture.owner, 'another server'), isNull);
    for (final change in <void Function(Map)>[
      (x) => x.remove('receipt'),
      (x) => x['removed'] = true,
      (x) => x['v'] = 5,
      (x) => x['remote'] = 'different',
      (x) => x['receipt']['pairs'][0][0] = 'different',
      (x) => x['receipt']['pairs'][0][1] = 'different',
      (x) => x['receipt']['pairs'][0][2] = Fixture.other,
      (x) => x['receipt']['acknowledged'] = [],
      (x) => x['receipt']['modified'] = {},
    ]) {
      final data = jsonDecode(saved) as Map;
      change(data);
      expect(read(jsonEncode(data)), isNull);
    }
  });

  test('a disposable server trash removes exactly the acknowledged test card, not the control', () async {
    final f = Fixture();
    final outcome = await f.run();
    expect(outcome, V5Removal.removed);
    expect(f.local, {'untouched-control'});
    expect(f.calls, 1);
    expect(f.prompts, 1);
    expect(f.verified?.passed, isTrue);
    expect(await f.run(), V5Removal.held);
    expect(f.calls, 1);
  });
  test(
    'missing row, live server copy, another owner, metadata-only mismatch, edited, limited are not deletes',
    () async {
      for (final f in [
        Fixture()..missing = true,
        Fixture()..trashed = false,
        Fixture()..ownerId = 'other',
        Fixture()..phoneHash = Fixture.other,
        Fixture()..serverHash = Fixture.other,
        Fixture()..editable = false,
        Fixture()..current = false,
        Fixture()..full = false,
        Fixture()..eligible = false,
      ]) {
        expect(await f.run(), V5Removal.held);
        expect(f.calls, 0);
        expect(f.prompts, 0);
      }
    },
  );
  test('restore, account/permission change or edit during prompt is rechecked before PhotoKit', () async {
    for (final change in <void Function(Fixture)>[
      (f) => f.trashed = false,
      (f) => f.modified++,
      (f) => f.full = false,
      (f) => f.current = false,
      (f) => f.phoneHash = Fixture.other,
      (f) => f.ownerId = 'other',
    ]) {
      final f = Fixture();
      f.changeWhilePrompting = () => change(f);
      expect(await f.run(), V5Removal.held);
      expect(f.prompts, 1);
      expect(f.calls, 0);
    }
  });
  test('keep, dismiss, iOS cancellation and false receipt never unlock real sync', () async {
    for (final f in [
      Fixture()..consent = false,
      Fixture()..consent = null,
      Fixture()..allowIOS = false,
      Fixture()..fakeReceipt = true,
    ]) {
      expect(await f.run(), isNot(V5Removal.removed));
      expect(f.verified, isNull);
      expect(f.local, contains(Fixture.pair.local));
    }
  });
  test('duplicate identity or oversized batch holds completely without prompting', () async {
    final f = Fixture();
    expect(await f.run([Fixture.pair, Fixture.pair]), V5Removal.held);
    expect(
      await f.run(List.generate(6, (i) => (local: 'l$i', remote: 'r$i', checksum: base64Encode(List.filled(20, i))))),
      V5Removal.held,
    );
    expect(f.prompts, 0);
    expect(f.calls, 0);
  });
  test('proof is scoped to user & endpoint, requires readback of exact trashed id, corruption fails closed', () async {
    final f = Fixture();
    expect(await f.run(), V5Removal.removed);
    final text = f.verified!.encode();
    expect(V5Proof.read(text, Fixture.owner, Fixture.endpoint)?.passed, true);
    expect(V5Proof.read(text, 'other', Fixture.endpoint), isNull);
    expect(V5Proof.read(text, Fixture.owner, 'other'), isNull);
    expect(V5Proof.read(text.substring(0, 40), Fixture.owner, Fixture.endpoint), isNull);
    expect(V5Proof.read(text.replaceAll(Fixture.name, 'real.jpg'), Fixture.owner, Fixture.endpoint), isNull);
  });
}
