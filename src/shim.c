/* pguana_shim: the few PostgreSQL pieces that are macros, C varargs, or
 * setjmp frames, written as real C functions so Zig can call them.
 *
 * Compiled into every pguana extension with the target's server headers.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "varatt.h"
#include "executor/spi.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/elog.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/tuplestore.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* --- module magic and the v1 function record --------------------------- */

const Pg_magic_struct *pguana_magic(void) {
    static const Pg_magic_struct magic = PG_MODULE_MAGIC_DATA(.name = NULL);
    return &magic;
}

const Pg_finfo_record *pguana_finfo(void) {
    static const Pg_finfo_record record = { .api_version = 1 };
    return &record;
}

/* --- argument access --------------------------------------------------- */

Datum pguana_arg_value(FunctionCallInfo fcinfo, int i) {
    return fcinfo->args[i].value;
}

bool pguana_arg_isnull(FunctionCallInfo fcinfo, int i) {
    return fcinfo->args[i].isnull;
}

void pguana_set_isnull(FunctionCallInfo fcinfo, bool isnull) {
    fcinfo->isnull = isnull;
}

/* --- text and bytea varlena access ------------------------------------- */

int pguana_text_bytes(Datum d, const char **out) {
    struct varlena *v = pg_detoast_datum_packed((struct varlena *) DatumGetPointer(d));
    *out = VARDATA_ANY(v);
    return VARSIZE_ANY_EXHDR(v);
}

Datum pguana_make_text(const char *data, int len) {
    return PointerGetDatum(cstring_to_text_with_len(data, len));
}

int pguana_bytea_bytes(Datum d, const char **out) {
    bytea *b = DatumGetByteaPP(d);
    *out = VARDATA_ANY(b);
    return VARSIZE_ANY_EXHDR(b);
}

Datum pguana_make_bytea(const char *data, int len) {
    bytea *b = (bytea *) palloc((Size) len + VARHDRSZ);
    SET_VARSIZE(b, (Size) len + VARHDRSZ);
    if (len > 0) {
        memcpy(VARDATA(b), data, (Size) len);
    }
    return PointerGetDatum(b);
}

/* --- the error slot ---------------------------------------------------- */

#define PGUANA_SLOT_LEN 512

typedef struct {
    const char *sqlstate;
    const char *message;
    const char *detail;
    const char *hint;
} PguanaErrorSpec;

static struct {
    int code;
    char sqlstate[6];
    char message[PGUANA_SLOT_LEN];
    char detail[PGUANA_SLOT_LEN];
    char hint[PGUANA_SLOT_LEN];
} pguana_slot;

static void pguana_copy_slot(char *dst, const char *src) {
    if (src == NULL) {
        dst[0] = '\0';
        return;
    }
    strncpy(dst, src, PGUANA_SLOT_LEN - 1);
    dst[PGUANA_SLOT_LEN - 1] = '\0';
}

static void pguana_slot_store(int code, const char *message, const char *detail, const char *hint) {
    pguana_slot.code = code;
    if (code != 0) {
        const char *state = unpack_sql_state(code);
        memcpy(pguana_slot.sqlstate, state, 5);
        pguana_slot.sqlstate[5] = '\0';
    } else {
        pguana_slot.sqlstate[0] = '\0';
    }
    pguana_copy_slot(pguana_slot.message, message);
    pguana_copy_slot(pguana_slot.detail, detail);
    pguana_copy_slot(pguana_slot.hint, hint);
}

/* sqlstate is the five ASCII bytes packed big-endian, the tag of
 * pg.sqlstate.SqlState. */
void pguana_slot_set(uint64_t sqlstate, const char *message, const char *detail, const char *hint) {
    char bytes[5];
    bytes[0] = (char) ((sqlstate >> 32) & 0xff);
    bytes[1] = (char) ((sqlstate >> 24) & 0xff);
    bytes[2] = (char) ((sqlstate >> 16) & 0xff);
    bytes[3] = (char) ((sqlstate >> 8) & 0xff);
    bytes[4] = (char) (sqlstate & 0xff);
    int code = MAKE_SQLSTATE(bytes[0], bytes[1], bytes[2], bytes[3], bytes[4]);
    pguana_slot_store(code, message, detail, hint);
}

void pguana_slot_clear(void) {
    pguana_slot_store(0, NULL, NULL, NULL);
    pguana_slot.sqlstate[0] = '\0';
}

const char *pguana_slot_sqlstate(void) { return pguana_slot.sqlstate; }
const char *pguana_slot_message(void) { return pguana_slot.message; }
const char *pguana_slot_detail(void) { return pguana_slot.detail; }
const char *pguana_slot_hint(void) { return pguana_slot.hint; }

/* Raise the slot as a PostgreSQL ERROR. Does not return. */
void pguana_raise_slot(void) {
    if (errstart(ERROR, NULL)) {
        errcode(pguana_slot.code);
        errmsg_internal("%s", pguana_slot.message[0] ? pguana_slot.message : "pguana error");
        if (pguana_slot.detail[0]) {
            errdetail_internal("%s", pguana_slot.detail);
        }
        if (pguana_slot.hint[0]) {
            errhint("%s", pguana_slot.hint);
        }
        errfinish(__FILE__, __LINE__, __func__);
    }
    pg_unreachable();
}

/* --- the guard: catch a longjmp and capture its error ------------------ */

typedef int (*pguana_thunk_fn)(void *ctx);

int pguana_try(pguana_thunk_fn thunk, void *ctx) {
    sigjmp_buf *prev_stack = PG_exception_stack;
    ErrorContextCallback *prev_context = error_context_stack;
    MemoryContext prev_mc = CurrentMemoryContext;
    sigjmp_buf local;

    if (sigsetjmp(local, 0) == 0) {
        PG_exception_stack = &local;
        int status = thunk(ctx);
        PG_exception_stack = prev_stack;
        error_context_stack = prev_context;
        CurrentMemoryContext = prev_mc;
        return status;
    }

    PG_exception_stack = prev_stack;
    error_context_stack = prev_context;
    MemoryContextSwitchTo(prev_mc);

    ErrorData *edata = CopyErrorData();
    pguana_slot_store(edata->sqlerrcode, edata->message, edata->detail, edata->hint);
    FlushErrorState();
    FreeErrorData(edata);
    return 1;
}

bool pguana_can_raise(void) {
    return PG_exception_stack != NULL;
}

void pguana_panic(const char *message) {
    if (pguana_can_raise()) {
        pguana_slot_store(
            MAKE_SQLSTATE('X', 'X', '0', '0', '0'),
            message,
            NULL,
            "a Zig panic inside a PostgreSQL backend"
        );
        pguana_raise_slot();
    }
    fprintf(stderr, "pguana: panic outside a PostgreSQL backend: %s\n", message);
    fflush(stderr);
    abort();
}

/* --- arrays ------------------------------------------------------------ */

Oid pguana_array_oid(Oid elmtype) {
    return get_array_type(elmtype);
}

Datum pguana_array_make(const Datum *elems, const bool *nulls, int nelems, Oid elmtype) {
    if (nelems == 0) {
        return PointerGetDatum(construct_empty_array(elmtype));
    }
    int16 typlen;
    bool typbyval;
    char typalign;
    get_typlenbyvalalign(elmtype, &typlen, &typbyval, &typalign);
    int dims[1] = { nelems };
    int lbs[1] = { 1 };
    ArrayType *a = construct_md_array(
        (Datum *) elems,
        (bool *) nulls,
        1,
        dims,
        lbs,
        elmtype,
        typlen,
        typbyval,
        typalign
    );
    return PointerGetDatum(a);
}

/* Split an array into palloc'd element and null arrays. */
void pguana_array_split(Datum datum, Oid elmtype, Datum **elems, bool **nulls, int *nelems) {
    ArrayType *a = DatumGetArrayTypeP(datum);
    int16 typlen;
    bool typbyval;
    char typalign;
    get_typlenbyvalalign(elmtype, &typlen, &typbyval, &typalign);
    deconstruct_array(a, elmtype, typlen, typbyval, typalign, elems, nulls, nelems);
}

/* --- set-returning functions ------------------------------------------ */

/* Materialize mode: the executor's expected tuple descriptor describes the
 * columns for both RETURNS SETOF scalar and RETURNS TABLE. */
void pguana_srf_begin(FunctionCallInfo fcinfo, void **store, void **desc) {
    InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC);
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    *store = rsinfo->setResult;
    *desc = rsinfo->setDesc;
}

int pguana_srf_ncols(void *desc) {
    return ((TupleDesc) desc)->natts;
}

void pguana_srf_put(void *store, void *desc, const Datum *values, const bool *nulls) {
    tuplestore_putvalues((Tuplestorestate *) store, (TupleDesc) desc, values, nulls);
}
