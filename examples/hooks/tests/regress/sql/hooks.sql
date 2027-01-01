SELECT hooks_loaded();
INSERT INTO hooks_items (title) VALUES ('a'), ('b');
DELETE FROM hooks_items WHERE title = 'a';
SELECT count(*) FROM hooks_items;
VACUUM hooks_items;
CREATE TABLE hooks_aux (i int);
ANALYZE hooks_items, hooks_aux;
CREATE INDEX CONCURRENTLY hooks_aux_idx ON hooks_aux (i);
CREATE PROCEDURE hooks_commit() LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO hooks_aux VALUES (1);
    COMMIT;
    RAISE EXCEPTION 'after commit' USING ERRCODE = 'Z0101';
END
$$;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
CALL hooks_commit();
\set ON_ERROR_STOP on
\set VERBOSITY default
\pset format unaligned
SELECT i FROM hooks_aux;
DELETE FROM hooks_items;
