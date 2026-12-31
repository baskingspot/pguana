/*
 * pg_strict: C implementation of the spa5k/pg_strict 1.1.0 SQL surface.
 *
 * Blocks UPDATE and DELETE statements that lack a WHERE clause.  The behavior
 * is controlled by two enum GUCs, pg_strict.require_where_on_update and
 * pg_strict.require_where_on_delete, each of which can be off, warn, or on.
 *
 * The extension installs a post_parse_analyze_hook so statements issued
 * through any path (including SPI) are checked in the backend.
 */
#include "postgres.h"

#include <string.h>

#include "executor/spi.h"
#include "fmgr.h"
#include "funcapi.h"
#include "nodes/parsenodes.h"
#include "parser/analyze.h"
#include "tcop/tcopprot.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/tuplestore.h"

PG_MODULE_MAGIC;

#define PG_STRICT_VERSION "1.1.0"

typedef enum PgStrictOperation
{
	PG_STRICT_OP_UPDATE = 0,
	PG_STRICT_OP_DELETE
} PgStrictOperation;

typedef enum PgStrictMode
{
	PG_STRICT_MODE_OFF = 0,
	PG_STRICT_MODE_WARN,
	PG_STRICT_MODE_ON
} PgStrictMode;

static const struct config_enum_entry pg_strict_mode_options[] = {
	{"off", PG_STRICT_MODE_OFF, false},
	{"warn", PG_STRICT_MODE_WARN, false},
	{"on", PG_STRICT_MODE_ON, false},
	{NULL, 0, false}
};

static int	pg_strict_update_mode = PG_STRICT_MODE_OFF;
static int	pg_strict_delete_mode = PG_STRICT_MODE_OFF;
static bool pg_strict_gucs_defined = false;

static post_parse_analyze_hook_type prev_post_parse_analyze_hook = NULL;
static bool pg_strict_hook_installed = false;

void		_PG_init(void);
void		_PG_fini(void);

PG_FUNCTION_INFO_V1(pg_strict_version);
PG_FUNCTION_INFO_V1(pg_strict_check_where_clause);
PG_FUNCTION_INFO_V1(pg_strict_validate_update);
PG_FUNCTION_INFO_V1(pg_strict_validate_delete);
PG_FUNCTION_INFO_V1(pg_strict_config);
PG_FUNCTION_INFO_V1(pg_strict_set_update_mode);
PG_FUNCTION_INFO_V1(pg_strict_set_delete_mode);
PG_FUNCTION_INFO_V1(pg_strict_enable_update);
PG_FUNCTION_INFO_V1(pg_strict_enable_delete);
PG_FUNCTION_INFO_V1(pg_strict_disable_update);
PG_FUNCTION_INFO_V1(pg_strict_disable_delete);
PG_FUNCTION_INFO_V1(pg_strict_warn_update);
PG_FUNCTION_INFO_V1(pg_strict_warn_delete);

static const char *
operation_name(PgStrictOperation operation)
{
	return operation == PG_STRICT_OP_UPDATE ? "UPDATE" : "DELETE";
}

static const char *
mode_name(int mode)
{
	switch (mode)
	{
		case PG_STRICT_MODE_WARN:
			return "warn";
		case PG_STRICT_MODE_ON:
			return "on";
		case PG_STRICT_MODE_OFF:
		default:
			return "off";
	}
}

static bool
is_ascii_space(char ch)
{
	return ch == ' ' || ch == '\t' || ch == '\n' ||
		ch == '\r' || ch == '\f' || ch == '\v';
}

/*
 * Trim ASCII whitespace and ASCII-lowercase a string.  Returns a palloc'd copy.
 */
static char *
normalize_token(const char *input)
{
	const char *start = input;
	const char *end;
	char	   *result;
	char	   *p;
	size_t		len;

	while (*start != '\0' && is_ascii_space(*start))
		start++;

	end = start + strlen(start);
	while (end > start && is_ascii_space(end[-1]))
		end--;

	len = (size_t) (end - start);
	result = (char *) palloc(len + 1);
	memcpy(result, start, len);
	result[len] = '\0';

	for (p = result; *p != '\0'; p++)
	{
		if (*p >= 'A' && *p <= 'Z')
			*p = (char) (*p - 'A' + 'a');
	}

	return result;
}

/*
 * Convert a query text datum to a C string.  Returns NULL when the text
 * contains an embedded NUL, which cannot be passed to the parser.
 */
static char *
query_text_to_cstring(text *query_text)
{
	const char *data = VARDATA_ANY(query_text);
	int			len = VARSIZE_ANY_EXHDR(query_text);

	if (memchr(data, '\0', (size_t) len) != NULL)
		return NULL;

	return text_to_cstring(query_text);
}

static bool
ascii_eql_ignore_case(const char *data, size_t len, const char *lower_lit, size_t lit_len)
{
	size_t		i;

	if (len != lit_len)
		return false;

	for (i = 0; i < len; i++)
	{
		unsigned char ch = (unsigned char) data[i];

		if (ch >= 'A' && ch <= 'Z')
			ch = (unsigned char) (ch - 'A' + 'a');
		if (ch != (unsigned char) lower_lit[i])
			return false;
	}

	return true;
}

static bool
parse_operation_text(text *stmt_type_text, PgStrictOperation *operation)
{
	const char *start = VARDATA_ANY(stmt_type_text);
	const char *end = start + VARSIZE_ANY_EXHDR(stmt_type_text);
	size_t		len;

	while (start < end && is_ascii_space(*start))
		start++;
	while (end > start && is_ascii_space(end[-1]))
		end--;

	len = (size_t) (end - start);
	if (ascii_eql_ignore_case(start, len, "update", 6))
	{
		*operation = PG_STRICT_OP_UPDATE;
		return true;
	}
	if (ascii_eql_ignore_case(start, len, "delete", 6))
	{
		*operation = PG_STRICT_OP_DELETE;
		return true;
	}

	return false;
}

/*
 * Parse the query with pg_parse_query, catching any parse error.
 */
static bool
parse_query_safely(const char *query, List **raw_list)
{
	volatile bool parsed = false;
	List	   *result = NIL;
	MemoryContext oldcontext = CurrentMemoryContext;

	PG_TRY();
	{
		result = pg_parse_query(query);
		parsed = true;
	}
	PG_CATCH();
	{
		MemoryContextSwitchTo(oldcontext);
		FlushErrorState();
		parsed = false;
	}
	PG_END_TRY();

	*raw_list = parsed ? result : NIL;
	return parsed;
}

/*
 * Analyze a query for the given statement type.
 *
 * Returns false if parsing failed (or the text could not be represented as a
 * C string).  On success, *has_where is true only if at least one statement
 * matches the requested operation and every matching statement has a WHERE
 * clause.
 */
static bool
analyze_query(const char *query, PgStrictOperation operation, bool *has_where)
{
	List	   *raw_list = NIL;
	ListCell   *lc;
	bool		saw_operation = false;
	bool		all_have_where = true;

	*has_where = false;

	if (!parse_query_safely(query, &raw_list))
		return false;

	foreach(lc, raw_list)
	{
		RawStmt    *raw_stmt = lfirst_node(RawStmt, lc);
		Node	   *stmt;

		if (raw_stmt == NULL)
			continue;
		stmt = raw_stmt->stmt;
		if (stmt == NULL)
			continue;

		if (operation == PG_STRICT_OP_UPDATE && IsA(stmt, UpdateStmt))
		{
			UpdateStmt *update_stmt = (UpdateStmt *) stmt;

			saw_operation = true;
			if (update_stmt->whereClause == NULL)
				all_have_where = false;
		}
		else if (operation == PG_STRICT_OP_DELETE && IsA(stmt, DeleteStmt))
		{
			DeleteStmt *delete_stmt = (DeleteStmt *) stmt;

			saw_operation = true;
			if (delete_stmt->whereClause == NULL)
				all_have_where = false;
		}
	}

	*has_where = saw_operation && all_have_where;
	return true;
}

static void
validate_query_text(text *query_text, PgStrictOperation operation)
{
	char	   *query = query_text_to_cstring(query_text);
	bool		has_where = false;
	bool		parsed;

	if (query == NULL)
		parsed = false;
	else
		parsed = analyze_query(query, operation, &has_where);

	if (!parsed)
		ereport(ERROR,
				(errcode(ERRCODE_RAISE_EXCEPTION),
				 errmsg("Failed to parse %s query.", operation_name(operation))));

	if (!has_where)
		ereport(ERROR,
				(errcode(ERRCODE_RAISE_EXCEPTION),
				 errmsg("%s statement without WHERE clause detected. This operation would affect all rows in the table.",
						operation_name(operation))));
}

/*
 * Set a mode GUC via SPI, mirroring the upstream behavior of running
 * SET pg_strict.require_where_on_* = '<mode>'.
 */
static bool
set_guc_mode(const char *guc_name, const char *mode)
{
	char	   *normalized = normalize_token(mode);
	char	   *sql;
	int			spi_rc;

	if (strcmp(normalized, "off") != 0 &&
		strcmp(normalized, "warn") != 0 &&
		strcmp(normalized, "on") != 0)
	{
		ereport(WARNING,
				(errmsg("Invalid mode '%s'. Use 'off', 'warn', or 'on'.", mode)));
		return false;
	}

	sql = psprintf("SET %s = '%s'", guc_name, normalized);

	if (SPI_connect() != SPI_OK_CONNECT)
		return false;
	spi_rc = SPI_execute(sql, false, 0);
	SPI_finish();

	return spi_rc == SPI_OK_UTILITY;
}

static void
pg_strict_check_query(Query *query)
{
	PgStrictOperation operation;
	int			mode;
	bool		has_where;
	char	   *message;

	if (pg_strict_update_mode == PG_STRICT_MODE_OFF &&
		pg_strict_delete_mode == PG_STRICT_MODE_OFF)
		return;

	if (query == NULL)
		return;

	if (query->commandType == CMD_UPDATE)
		operation = PG_STRICT_OP_UPDATE;
	else if (query->commandType == CMD_DELETE)
		operation = PG_STRICT_OP_DELETE;
	else
		return;

	has_where = (query->jointree != NULL &&
				 query->jointree->quals != NULL);
	if (has_where)
		return;

	mode = (operation == PG_STRICT_OP_UPDATE) ?
		pg_strict_update_mode : pg_strict_delete_mode;
	if (mode == PG_STRICT_MODE_OFF)
		return;

	message = psprintf("pg_strict: %s statement without WHERE clause detected. This operation would affect all rows in the table.",
					   operation_name(operation));

	if (mode == PG_STRICT_MODE_ON)
		ereport(ERROR,
				(errcode(ERRCODE_RAISE_EXCEPTION),
				 errmsg("%s", message)));
	else
		ereport(WARNING,
				(errmsg("%s", message)));
}

static void
pg_strict_post_parse_analyze(ParseState *pstate, Query *query,
							 JumbleState *jstate)
{
	if (prev_post_parse_analyze_hook != NULL)
		prev_post_parse_analyze_hook(pstate, query, jstate);

	pg_strict_check_query(query);
}

void
_PG_init(void)
{
	if (!pg_strict_gucs_defined)
	{
		DefineCustomEnumVariable("pg_strict.require_where_on_update",
								 "Mode for requiring WHERE clause on UPDATE statements.",
								 "Controls how pg_strict handles UPDATE statements without WHERE clauses.",
								 &pg_strict_update_mode,
								 PG_STRICT_MODE_OFF,
								 pg_strict_mode_options,
								 PGC_USERSET,
								 0,
								 NULL,
								 NULL,
								 NULL);

		DefineCustomEnumVariable("pg_strict.require_where_on_delete",
								 "Mode for requiring WHERE clause on DELETE statements.",
								 "Controls how pg_strict handles DELETE statements without WHERE clauses.",
								 &pg_strict_delete_mode,
								 PG_STRICT_MODE_OFF,
								 pg_strict_mode_options,
								 PGC_USERSET,
								 0,
								 NULL,
								 NULL,
								 NULL);

		MarkGUCPrefixReserved("pg_strict");
		pg_strict_gucs_defined = true;
	}

	if (!pg_strict_hook_installed)
	{
		prev_post_parse_analyze_hook = post_parse_analyze_hook;
		post_parse_analyze_hook = pg_strict_post_parse_analyze;
		pg_strict_hook_installed = true;
	}
}

void
_PG_fini(void)
{
	if (pg_strict_hook_installed &&
		post_parse_analyze_hook == pg_strict_post_parse_analyze)
		post_parse_analyze_hook = prev_post_parse_analyze_hook;
	pg_strict_hook_installed = false;
}

Datum
pg_strict_version(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(PG_STRICT_VERSION));
}

Datum
pg_strict_check_where_clause(PG_FUNCTION_ARGS)
{
	text	   *query_text = PG_GETARG_TEXT_PP(0);
	text	   *stmt_type_text = PG_GETARG_TEXT_PP(1);
	char	   *query;
	PgStrictOperation operation;
	bool		has_where = false;

	if (!parse_operation_text(stmt_type_text, &operation))
		PG_RETURN_BOOL(false);

	query = query_text_to_cstring(query_text);
	if (query == NULL)
		PG_RETURN_BOOL(false);

	if (!analyze_query(query, operation, &has_where))
		PG_RETURN_BOOL(false);

	PG_RETURN_BOOL(has_where);
}

Datum
pg_strict_validate_update(PG_FUNCTION_ARGS)
{
	validate_query_text(PG_GETARG_TEXT_PP(0), PG_STRICT_OP_UPDATE);
	PG_RETURN_BOOL(true);
}

Datum
pg_strict_validate_delete(PG_FUNCTION_ARGS)
{
	validate_query_text(PG_GETARG_TEXT_PP(0), PG_STRICT_OP_DELETE);
	PG_RETURN_BOOL(true);
}

Datum
pg_strict_config(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo;
	Tuplestorestate *tupstore;
	TupleDesc	tupdesc;
	Datum		values[3];
	bool		nulls[3] = {false, false, false};

	InitMaterializedSRF(fcinfo, 0);

	rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	tupstore = rsinfo->setResult;
	tupdesc = rsinfo->setDesc;

	values[0] = CStringGetTextDatum("require_where_on_update");
	values[1] = CStringGetTextDatum(mode_name(pg_strict_update_mode));
	values[2] = CStringGetTextDatum("Require WHERE clause on UPDATE statements");
	tuplestore_putvalues(tupstore, tupdesc, values, nulls);

	values[0] = CStringGetTextDatum("require_where_on_delete");
	values[1] = CStringGetTextDatum(mode_name(pg_strict_delete_mode));
	values[2] = CStringGetTextDatum("Require WHERE clause on DELETE statements");
	tuplestore_putvalues(tupstore, tupdesc, values, nulls);

	return (Datum) 0;
}

Datum
pg_strict_set_update_mode(PG_FUNCTION_ARGS)
{
	char	   *mode = text_to_cstring(PG_GETARG_TEXT_PP(0));

	PG_RETURN_BOOL(set_guc_mode("pg_strict.require_where_on_update", mode));
}

Datum
pg_strict_set_delete_mode(PG_FUNCTION_ARGS)
{
	char	   *mode = text_to_cstring(PG_GETARG_TEXT_PP(0));

	PG_RETURN_BOOL(set_guc_mode("pg_strict.require_where_on_delete", mode));
}

Datum
pg_strict_enable_update(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(set_guc_mode("pg_strict.require_where_on_update", "on"));
}

Datum
pg_strict_enable_delete(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(set_guc_mode("pg_strict.require_where_on_delete", "on"));
}

Datum
pg_strict_disable_update(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(set_guc_mode("pg_strict.require_where_on_update", "off"));
}

Datum
pg_strict_disable_delete(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(set_guc_mode("pg_strict.require_where_on_delete", "off"));
}

Datum
pg_strict_warn_update(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(set_guc_mode("pg_strict.require_where_on_update", "warn"));
}

Datum
pg_strict_warn_delete(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(set_guc_mode("pg_strict.require_where_on_delete", "warn"));
}
