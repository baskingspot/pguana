SELECT executor_reset();
CREATE SCHEMA executor_demo;
CREATE TABLE executor_demo.items (id integer, label text);
CREATE TABLE executor_demo.left_items (id integer);
CREATE TABLE executor_demo.right_items (id integer);
SELECT executor_reset();
INSERT INTO executor_demo.items VALUES (1, 'a');
SELECT count(*) FROM executor_demo.items;
UPDATE executor_demo.items SET label = 'b';
DELETE FROM executor_demo.items;
SELECT e.relation::regclass::text AS relation,
       e.operation,
       e.check_as_user IS NULL AS checks_current_user,
       e.inherits,
       e.ereport_on_violation
FROM executor_events() AS e
WHERE e.relation = 'executor_demo.items'::regclass::oid
ORDER BY e.operation;
SELECT executor_reset();
SELECT count(*) FROM executor_demo.left_items AS l
JOIN executor_demo.right_items AS r ON l.id = r.id;
SELECT r.kind,
       CASE WHEN r.relation IS NULL THEN NULL ELSE r.relation::regclass::text END AS relation,
       r.permission_index
FROM executor_ranges() AS r
WHERE r.kind IN ('relation', 'join')
  AND (r.relation IS NULL OR r.relation IN (
      'executor_demo.left_items'::regclass::oid,
      'executor_demo.right_items'::regclass::oid))
ORDER BY r.kind, relation;
CREATE ROLE executor_demo_reader;
GRANT USAGE ON SCHEMA executor_demo TO executor_demo_reader;
SET ROLE executor_demo_reader;
SELECT id FROM executor_demo.items;
