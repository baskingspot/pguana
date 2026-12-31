SELECT hooks_loaded();
INSERT INTO hooks_items (title) VALUES ('a'), ('b');
DELETE FROM hooks_items WHERE title = 'a';
SELECT count(*) FROM hooks_items;
DELETE FROM hooks_items;
