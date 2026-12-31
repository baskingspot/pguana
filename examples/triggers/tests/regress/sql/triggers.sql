INSERT INTO test (id, title, description, payload)
VALUES (1, 'Fox', 'a fox', '{"kind":"fox"}')
RETURNING id, title, description;

INSERT INTO test (id, title, description, payload)
VALUES (2, 'Goat', 'a goat', '{"kind":"goat"}')
RETURNING id, title;

UPDATE test SET title = 'Elk' WHERE id = 2
RETURNING id, title;

UPDATE test SET description = 'a changed goat' WHERE id = 2
RETURNING id, title, description;

INSERT INTO test (id, title, description) VALUES (3, 'Keep', 'stay')
RETURNING id, title;

DELETE FROM test WHERE id = 3
RETURNING id, title;

INSERT INTO test (id, title, description) VALUES (4, 'Drop', 'go')
RETURNING id, title;

DELETE FROM test WHERE id = 4
RETURNING id, title;

SELECT id, title, description, payload FROM test ORDER BY id;
