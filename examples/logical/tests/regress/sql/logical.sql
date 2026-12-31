SELECT pg_create_logical_replication_slot('logical_regress_slot', 'logical') IS NOT NULL AS created;
INSERT INTO logical_items (note) VALUES ('one'), ('two');
UPDATE logical_items SET note = 'uno' WHERE note = 'one';
DELETE FROM logical_items WHERE note = 'two';
SELECT pg_logical_emit_message(true, 'logical', 'hello') IS NOT NULL AS sent;
TRUNCATE logical_items;
SELECT data
FROM pg_logical_slot_get_changes('logical_regress_slot', NULL, NULL, 'include-xids', '0')
ORDER BY lsn;
SELECT pg_drop_replication_slot('logical_regress_slot') IS NOT NULL AS dropped;
