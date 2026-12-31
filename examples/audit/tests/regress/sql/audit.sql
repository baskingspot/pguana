INSERT INTO items (id, name, qty)
VALUES (1, 'Widget', 3)
RETURNING id, name, qty;

UPDATE items SET qty = 5 WHERE id = 1
RETURNING id, name, qty;

INSERT INTO items (id, name, qty)
VALUES (2, 'Gadget', 1)
RETURNING id, name, qty;

DELETE FROM items WHERE id = 2
RETURNING id, name, qty;

SELECT * FROM audit_changes_for('public.items');

SELECT count(*) AS logged FROM audit.log;

SELECT audit_clear();

SELECT * FROM audit_changes_for('public.items');

SELECT count(*) AS remaining FROM audit.log;
