-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION pg_strict" to load this file. \quit

CREATE FUNCTION pg_strict_version()
RETURNS text
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_version';

CREATE FUNCTION pg_strict_check_where_clause(query text, stmt_type text)
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_check_where_clause';

CREATE FUNCTION pg_strict_validate_update(query text)
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_validate_update';

CREATE FUNCTION pg_strict_validate_delete(query text)
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_validate_delete';

CREATE FUNCTION pg_strict_config()
RETURNS TABLE (setting text, current_value text, description text)
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_config';

CREATE FUNCTION pg_strict_set_update_mode(mode text)
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_set_update_mode';

CREATE FUNCTION pg_strict_set_delete_mode(mode text)
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_set_delete_mode';

CREATE FUNCTION pg_strict_enable_update()
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_enable_update';

CREATE FUNCTION pg_strict_enable_delete()
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_enable_delete';

CREATE FUNCTION pg_strict_disable_update()
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_disable_update';

CREATE FUNCTION pg_strict_disable_delete()
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_disable_delete';

CREATE FUNCTION pg_strict_warn_update()
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_warn_update';

CREATE FUNCTION pg_strict_warn_delete()
RETURNS bool
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'pg_strict_warn_delete';
