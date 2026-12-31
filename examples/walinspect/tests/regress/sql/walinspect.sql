SELECT wal_current_lsn() IS NOT NULL AS has_current;
INSERT INTO wal_items (note) VALUES ('one'), ('two');
SELECT count(*) > 0 AS saw_heap
FROM wal_records('0/01000000'::pg_lsn, wal_current_lsn())
WHERE rmgr = 'Heap';
SELECT count(*) > 0 AS saw_descriptions
FROM wal_records('0/01000000'::pg_lsn, wal_current_lsn())
WHERE length(description) > 0;
