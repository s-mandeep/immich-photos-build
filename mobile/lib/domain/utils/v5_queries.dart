// Use the same selected / excluded rules for new uploads and album additions.
// Dates in this Drift build are TEXT (offset-aware); sort via SQLite, not a
// lexicographic comparison of local and UTC timestamps. Tombstones count as known.
const _selected = '''
  EXISTS (SELECT 1 FROM local_album_asset_entity laa JOIN local_album_entity a ON a.id = laa.album_id
          WHERE laa.asset_id = l.id AND a.backup_selection = ?2 AND a.is_ios_shared_album = 0)
  AND NOT EXISTS (SELECT 1 FROM local_album_asset_entity laa JOIN local_album_entity a ON a.id = laa.album_id
                  WHERE laa.asset_id = l.id AND a.backup_selection = ?3)
''';

const v5LatestSql =
    '''
SELECT l.id, l.previous_checksum, l.checksum FROM local_asset_entity l
WHERE $_selected
AND julianday(l.created_at) BETWEEN julianday(?4 / 1000.0, 'unixepoch') AND julianday(?5 / 1000.0, 'unixepoch')
AND NOT EXISTS (SELECT 1 FROM remote_asset_entity r WHERE r.owner_id = ?1 AND r.checksum = l.checksum)
AND l.id NOT IN (SELECT value FROM json_each(?6) WHERE type = 'text')
ORDER BY julianday(l.created_at) DESC, l.id ASC LIMIT 21
''';

// The catalog is a map of eligible PhotoKit identifiers -> private owned
// destination id ('' for a proposed new one). The SQL returns deltas, not every
// album member; LIMIT gives a bounded page even for a multi-year camera roll.
const v5AlbumSql =
    '''
WITH catalog AS (SELECT key AS source, value AS target FROM json_each(?4))
SELECT DISTINCT c.source, r.id AS remote_id, l.id AS local_id, l.created_at
FROM catalog c JOIN local_album_asset_entity membership ON membership.album_id = c.source
JOIN local_asset_entity l ON l.id = membership.asset_id
JOIN remote_asset_entity r ON r.checksum = l.checksum AND r.owner_id = ?1
WHERE $_selected
AND r.deleted_at IS NULL AND r.library_id IS NULL AND r.visibility = 0
AND NOT EXISTS (SELECT 1 FROM remote_album_asset_entity a WHERE a.album_id = c.target AND a.asset_id = r.id)
AND NOT EXISTS (SELECT 1 FROM local_asset_entity other WHERE other.checksum = l.checksum AND other.id <> l.id)
AND NOT EXISTS (SELECT 1 FROM remote_asset_entity other WHERE other.owner_id = ?1 AND other.checksum = l.checksum AND other.id <> r.id)
ORDER BY julianday(l.created_at) DESC, c.source, r.id LIMIT 81
''';

const v5PairsSql = '''
SELECT l.id AS local_id, r.id AS remote_id, l.checksum AS checksum,
       l.is_favorite AS local_fav, r.is_favorite AS remote_fav, r.deleted_at IS NOT NULL AS trashed
FROM local_asset_entity l JOIN remote_asset_entity r ON r.checksum = l.checksum AND r.owner_id = ?1
WHERE r.library_id IS NULL AND r.visibility IN (0, 2) AND l.checksum IS NOT NULL
ORDER BY r.deleted_at DESC, l.updated_at DESC, l.id
''';
