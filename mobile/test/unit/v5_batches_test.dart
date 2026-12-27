import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/utils/library_album_planner.dart';
import 'package:immich_mobile/domain/utils/v5_guard.dart';
import 'package:immich_mobile/domain/utils/v5_queries.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  group('v5 bounds', () {
    test('the first item cannot exceed the budget, even counting both Live Photo resources', () {
      final b = V5Budget(1000 * v5MiB);
      expect(b.reserve(v5BatchBytes + 1), false);
      expect(b.reserve(v5BatchBytes, 1), false);
      expect(b.reserve(0), false);
      expect(b.reserve(12 * v5MiB, 84 * v5MiB), true);
      expect(b.takeAttempt(), false);
      expect(b.bytesLeft, 0);
    });
    test('no more than 20 attempts, including errors and deferrals', () {
      final b = V5Budget(4 * v5MiB);
      for (var n = 0; n < 20; n++) {
        expect(b.takeAttempt(), true);
      }
      expect(b.takeAttempt(), false);
      expect(b.full, true);
    });
    test('missing free space, constrained phone and server guard all fail closed', () {
      int limit(int? phone, int used, int free) =>
          v5ByteLimit(freePhone: phone, usedServer: used * v5MiB, freeServer: free * v5MiB);
      expect(limit(null, 1, 3000), 0);
      expect(limit(501 * v5MiB, 1, 3000), 0);
      expect(limit(4000 * v5MiB, 8600, 1400), 0);
      expect(limit(4000 * v5MiB, 8500, 1500), 36 * v5MiB);
      expect(limit(4000 * v5MiB, 8000, 2000), v5BatchBytes);
      expect(limit(552 * v5MiB, 1000, 2000), 10 * v5MiB);
    });
    test('default day overlaps the last upload and an explicit cutoff wins', () {
      expect(v5Cutoff(DateTime(2026, 12, 27, 22), 0), DateTime(2026, 12, 13));
      expect(v5Cutoff(DateTime(2026, 12, 27), DateTime(2026, 12, 20).millisecondsSinceEpoch), DateTime(2026, 12, 20));
    });
    test('private destinations only, hold case collisions, skipped smart and shared targets', () {
      final phone = [
        const PhoneAlbumMeta(id: 'w', name: 'Work'),
        const PhoneAlbumMeta(id: 'a', name: 'New album'),
        const PhoneAlbumMeta(id: 'x', name: 'SHARED'),
        const PhoneAlbumMeta(id: 'y', name: 'Case'),
        const PhoneAlbumMeta(id: 'r', name: 'Recents', kind: 'smart', smart: 'recents'),
        const PhoneAlbumMeta(id: 'd', name: 'one'),
        const PhoneAlbumMeta(id: 'e', name: 'ONE'),
      ];
      final targets = v5AlbumTargets(phone, [
        (id: 'a', name: 'work', privateOwned: true),
        (id: 'b', name: 'shared', privateOwned: false),
        (id: 'c', name: 'case', privateOwned: true),
        (id: 'd', name: 'Case', privateOwned: true),
      ]);
      expect(targets, {'w': 'a', 'a': ''});
    });
  });

  group('production SQL on disposable SQLite tables', () {
    late Database db;
    final date = DateTime.utc(2026, 12, 13);
    setUp(() {
      db = sqlite3.openInMemory();
      db.execute('''
        CREATE TABLE local_asset_entity(id TEXT PRIMARY KEY, checksum TEXT, previous_checksum TEXT, created_at TEXT, updated_at TEXT, is_favorite INTEGER DEFAULT 0);
        CREATE TABLE remote_asset_entity(id TEXT PRIMARY KEY, checksum TEXT, owner_id TEXT, deleted_at TEXT, library_id TEXT, visibility INTEGER, is_favorite INTEGER DEFAULT 0);
        CREATE TABLE local_album_asset_entity(asset_id TEXT,album_id TEXT);
        CREATE TABLE local_album_entity(id TEXT PRIMARY KEY,backup_selection INTEGER,is_ios_shared_album INTEGER);
        CREATE TABLE remote_album_asset_entity(asset_id TEXT, album_id TEXT);
        INSERT INTO local_album_entity VALUES('roll',0,0),('held',2,0),('trip',1,0),('cloud',0,1);
      ''');
    });
    tearDown(() {
      db.close();
    });
    void add(String id, String? hash, {String album = 'roll', int offset = 0}) {
      db.execute('INSERT INTO local_asset_entity(id,checksum,created_at) VALUES(?,?,?)', [
        id,
        hash,
        date.add(Duration(seconds: offset)).toIso8601String(),
      ]);
      db.execute('INSERT INTO local_album_asset_entity VALUES(?,?)', [id, album]);
    }

    List<String> page([List<String> waiting = const []]) => db
        .select(v5LatestSql, [
          'me',
          0,
          2,
          date.millisecondsSinceEpoch,
          date.add(const Duration(days: 1)).millisecondsSinceEpoch,
          jsonEncode(waiting),
        ])
        .map((r) => r['id'] as String)
        .toList();
    List<String> members() => db
        .select(v5AlbumSql, [
          'me',
          0,
          2,
          jsonEncode({'trip': 'target'}),
        ])
        .map((r) => r['remote_id'] as String)
        .toList();
    test('include boundary, exclude outdated/future, unselected, backed up, in trash, shared-only and retry', () {
      add('edge', null);
      add('old', null, offset: -1);
      add('future', null, offset: 86401);
      add('cloud', null, album: 'cloud');
      add('unsel', null, album: 'trip');
      add('done', 'a');
      add('trash', 'b');
      add('foreign', 'c', offset: 1);
      add('excluded', null);
      add('bad', null, offset: 2);
      db.execute("INSERT INTO local_album_asset_entity VALUES('excluded','held'),('edge','trip')");
      db.execute(
        "INSERT INTO remote_asset_entity(id,checksum,owner_id,deleted_at) VALUES('r1','a','me',NULL), ('r2','b','me','today'), ('r3','c','other',NULL)",
      );
      expect(page(), ['bad', 'foreign', 'edge']);
      expect(page(['bad']), ['foreign', 'edge']);
    });
    test('newest-first deterministic page + one continuation sentinel, no unbounded fetch', () {
      for (var i = 0; i < 100; i++) {
        add('asset$i', null, offset: i);
      }
      expect(page().length, 21);
      expect(page().first, 'asset99');
      expect(page().last, 'asset79');
    });
    test('older linked photos can join a new album, no hidden, duplicate, trashed or foreign copies', () {
      for (final key in ['one', 'two', 'three', 'four', 'five', 'six']) {
        add(key, key, offset: -1);
        db.execute("INSERT INTO local_album_asset_entity VALUES(?,'trip')", [key]);
      }
      add('twin', 'five');
      db.execute('''INSERT INTO remote_asset_entity(id,checksum,owner_id,deleted_at,library_id,visibility) VALUES
        ('a','one','me',NULL,NULL,0), ('b','two','me',NULL,NULL,1),('c','three','me','now',NULL,0),
        ('d','four','them',NULL,NULL,0),('e','five','me',NULL,NULL,0),('f','six','me',NULL,NULL,0);
        INSERT INTO remote_album_asset_entity VALUES('f','target');''');
      expect(members(), ['a']);
      db.execute("INSERT INTO remote_album_asset_entity VALUES('a','target')");
      expect(members(), isEmpty);
      final rows = db.select(v5PairsSql, ['me']);
      expect(rows.where((r) => r['trashed'] == 1).length, 1);
      expect(rows.map((r) => r['remote_id']), isNot(contains('b')));
    });
  });
}
