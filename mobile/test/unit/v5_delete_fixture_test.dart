import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/utils/v5_guard.dart';

/// Isolated disposable stores. No PhotoKit, credentials, network, or actual library.
class Fixture {
  static const owner = 'test-owner';
  static const endpoint = 'https://test.invalid/api';
  static const name = 'IMMICH-V5-TEST-01234567-0000-4000-8000-000000000000.png';
  static final hash = base64Encode(List<int>.generate(20, (i) => i));
  static final other = base64Encode(List<int>.filled(20, 55));
  static final V5Pair pair = (local: 'test-local', remote: 'test-remote', checksum: hash);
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
  Future<V5Removal> run([List<V5Pair>? batch]) => checkedPhoneRemoval(
    owner: owner,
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
    remove: (ids) async {
      calls++;
      expect(ids, [pair.local]);
      if (!allowIOS) {
        return [];
      }
      if (!fakeReceipt) {
        local.removeAll(ids);
      }
      return ids;
    },
    existing: (ids) async => local.intersection(ids.toSet()),
  );
}

void main() {
  test('a disposable server trash removes exactly the acknowledged test card, not the control', () async {
    final f = Fixture();
    final p = f.uploaded;
    final outcome = await f.run();
    expect(outcome, V5Removal.removed);
    expect(f.local, {'untouched-control'});
    expect(f.calls, 1);
    expect(f.prompts, 1);
    expect(p.finish(outcome, f.remote(Fixture.pair.remote)).passed, isTrue);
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
      final status = await f.run();
      expect(f.uploaded.finish(status, f.remote(Fixture.pair.remote)).passed, isFalse);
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
    final p = f.uploaded;
    final outcome = await f.run();
    expect(p.finish(outcome, f.remote('other')).passed, isFalse);
    expect(p.finish(outcome, null).passed, isFalse);
    final text = p.finish(outcome, f.remote(Fixture.pair.remote)).encode();
    expect(V5Proof.read(text, Fixture.owner, Fixture.endpoint)?.passed, true);
    expect(V5Proof.read(text, 'other', Fixture.endpoint), isNull);
    expect(V5Proof.read(text, Fixture.owner, 'other'), isNull);
    expect(V5Proof.read(text.substring(0, 40), Fixture.owner, Fixture.endpoint), isNull);
    expect(V5Proof.read(text.replaceAll(Fixture.name, 'real.jpg'), Fixture.owner, Fixture.endpoint), isNull);
  });
}
