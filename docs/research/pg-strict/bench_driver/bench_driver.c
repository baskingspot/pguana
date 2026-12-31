/*
 * bench_driver: minimal benchmark helpers for comparing pg_strict
 * implementations without client/network overhead.
 */
#include "postgres.h"

#include <time.h>

#include "executor/spi.h"
#include "fmgr.h"
#include "utils/builtins.h"
#include "utils/memutils.h"

PG_MODULE_MAGIC;

PG_FUNCTION_INFO_V1(bench_call0);
PG_FUNCTION_INFO_V1(bench_call1_text);
PG_FUNCTION_INFO_V1(bench_call2_text);
PG_FUNCTION_INFO_V1(bench_spi);
PG_FUNCTION_INFO_V1(bench_spi_query);

static int64
elapsed_ns(const struct timespec *start, const struct timespec *end)
{
	int64		secs = (int64) (end->tv_sec - start->tv_sec);
	int64		nsecs = (int64) (end->tv_nsec - start->tv_nsec);

	return secs * INT64CONST(1000000000) + nsecs;
}

Datum
bench_call0(PG_FUNCTION_ARGS)
{
	Oid			fn_oid = PG_GETARG_OID(0);
	int64		n = PG_GETARG_INT64(1);
	FmgrInfo	flinfo;
	LOCAL_FCINFO(call_fcinfo, 0);
	volatile Datum sink = (Datum) 0;
	volatile bool nullsink = false;
	struct timespec start;
	struct timespec end;
	MemoryContext scratch;
	MemoryContext oldctx;
	int64		i;

	fmgr_info(fn_oid, &flinfo);
	InitFunctionCallInfoData(*call_fcinfo, &flinfo, 0, InvalidOid, NULL, NULL);

	scratch = AllocSetContextCreate(CurrentMemoryContext,
									"bench_driver scratch",
									ALLOCSET_DEFAULT_SIZES);
	oldctx = MemoryContextSwitchTo(scratch);

	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &start);
	for (i = 0; i < n; i++)
	{
		Datum		result = FunctionCallInvoke(call_fcinfo);

		sink = (Datum) (sink ^ result);
		nullsink = nullsink || call_fcinfo->isnull;
		call_fcinfo->isnull = false;
		if ((i & 255) == 255)
			MemoryContextReset(scratch);
	}
	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &end);

	MemoryContextSwitchTo(oldctx);
	MemoryContextDelete(scratch);

	(void) sink;
	(void) nullsink;

	PG_RETURN_INT64(elapsed_ns(&start, &end));
}

Datum
bench_call1_text(PG_FUNCTION_ARGS)
{
	Oid			fn_oid = PG_GETARG_OID(0);
	text	   *a = PG_GETARG_TEXT_PP(1);
	Datum		a_datum = PointerGetDatum(a);
	int64		n = PG_GETARG_INT64(2);
	FmgrInfo	flinfo;
	LOCAL_FCINFO(call_fcinfo, 1);
	volatile Datum sink = (Datum) 0;
	volatile bool nullsink = false;
	struct timespec start;
	struct timespec end;
	MemoryContext scratch;
	MemoryContext oldctx;
	int64		i;

	fmgr_info(fn_oid, &flinfo);
	InitFunctionCallInfoData(*call_fcinfo, &flinfo, 1, InvalidOid, NULL, NULL);
	call_fcinfo->args[0].value = a_datum;
	call_fcinfo->args[0].isnull = false;

	scratch = AllocSetContextCreate(CurrentMemoryContext,
									"bench_driver scratch",
									ALLOCSET_DEFAULT_SIZES);
	oldctx = MemoryContextSwitchTo(scratch);

	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &start);
	for (i = 0; i < n; i++)
	{
		Datum		result = FunctionCallInvoke(call_fcinfo);

		sink = (Datum) (sink ^ result);
		nullsink = nullsink || call_fcinfo->isnull;
		call_fcinfo->isnull = false;
		if ((i & 63) == 63)
			MemoryContextReset(scratch);
	}
	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &end);

	MemoryContextSwitchTo(oldctx);
	MemoryContextDelete(scratch);

	(void) sink;
	(void) nullsink;

	PG_RETURN_INT64(elapsed_ns(&start, &end));
}

Datum
bench_call2_text(PG_FUNCTION_ARGS)
{
	Oid			fn_oid = PG_GETARG_OID(0);
	text	   *a = PG_GETARG_TEXT_PP(1);
	text	   *b = PG_GETARG_TEXT_PP(2);
	Datum		a_datum = PointerGetDatum(a);
	Datum		b_datum = PointerGetDatum(b);
	int64		n = PG_GETARG_INT64(3);
	FmgrInfo	flinfo;
	LOCAL_FCINFO(call_fcinfo, 2);
	volatile Datum sink = (Datum) 0;
	volatile bool nullsink = false;
	struct timespec start;
	struct timespec end;
	MemoryContext scratch;
	MemoryContext oldctx;
	int64		i;

	fmgr_info(fn_oid, &flinfo);
	InitFunctionCallInfoData(*call_fcinfo, &flinfo, 2, InvalidOid, NULL, NULL);
	call_fcinfo->args[0].value = a_datum;
	call_fcinfo->args[0].isnull = false;
	call_fcinfo->args[1].value = b_datum;
	call_fcinfo->args[1].isnull = false;

	scratch = AllocSetContextCreate(CurrentMemoryContext,
									"bench_driver scratch",
									ALLOCSET_DEFAULT_SIZES);
	oldctx = MemoryContextSwitchTo(scratch);

	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &start);
	for (i = 0; i < n; i++)
	{
		Datum		result = FunctionCallInvoke(call_fcinfo);

		sink = (Datum) (sink ^ result);
		nullsink = nullsink || call_fcinfo->isnull;
		call_fcinfo->isnull = false;
		if ((i & 63) == 63)
			MemoryContextReset(scratch);
	}
	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &end);

	MemoryContextSwitchTo(oldctx);
	MemoryContextDelete(scratch);

	(void) sink;
	(void) nullsink;

	PG_RETURN_INT64(elapsed_ns(&start, &end));
}

Datum
bench_spi(PG_FUNCTION_ARGS)
{
	int64		n = PG_GETARG_INT64(0);
	struct timespec start;
	struct timespec end;
	int			rc;
	int64		i;

	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &start);

	rc = SPI_connect();
	if (rc != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed: %d", rc);

	for (i = 0; i < n; i++)
	{
		rc = SPI_execute("SELECT 1", true, 0);
		if (rc != SPI_OK_SELECT)
			elog(ERROR, "SPI_execute failed: %d", rc);
	}

	rc = SPI_finish();
	if (rc != SPI_OK_FINISH)
		elog(ERROR, "SPI_finish failed: %d", rc);

	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &end);

	PG_RETURN_INT64(elapsed_ns(&start, &end));
}

Datum
bench_spi_query(PG_FUNCTION_ARGS)
{
	char	   *sql = text_to_cstring(PG_GETARG_TEXT_PP(0));
	bool		read_only = PG_GETARG_BOOL(1);
	int64		n = PG_GETARG_INT64(2);
	struct timespec start;
	struct timespec end;
	int			rc;
	int64		i;

	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &start);

	rc = SPI_connect();
	if (rc != SPI_OK_CONNECT)
		elog(ERROR, "SPI_connect failed: %d", rc);

	for (i = 0; i < n; i++)
	{
		rc = SPI_execute(sql, read_only, 0);
		if (rc <= 0)
			elog(ERROR, "SPI_execute failed: %d", rc);
		if (SPI_tuptable != NULL)
			SPI_freetuptable(SPI_tuptable);
	}

	rc = SPI_finish();
	if (rc != SPI_OK_FINISH)
		elog(ERROR, "SPI_finish failed: %d", rc);

	clock_gettime(CLOCK_THREAD_CPUTIME_ID, &end);

	PG_RETURN_INT64(elapsed_ns(&start, &end));
}
