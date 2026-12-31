-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION bench_driver" to load this file. \quit

CREATE FUNCTION bench_call0(fn regprocedure, n bigint)
RETURNS bigint
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'bench_call0';

CREATE FUNCTION bench_call1_text(fn regprocedure, a text, n bigint)
RETURNS bigint
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'bench_call1_text';

CREATE FUNCTION bench_call2_text(fn regprocedure, a text, b text, n bigint)
RETURNS bigint
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'bench_call2_text';

CREATE FUNCTION bench_spi(n bigint)
RETURNS bigint
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'bench_spi';

CREATE FUNCTION bench_spi_query(sql text, read_only boolean, n bigint)
RETURNS bigint
LANGUAGE C
STRICT
AS 'MODULE_PATHNAME', 'bench_spi_query';
